;;; ogent-tool-execution.el --- Bridge gptel tools to ogent policy -*- lexical-binding: t; -*-

;;; Commentary:
;; Give gptel automatic and confirmed calls the same execution owner.

;;; Code:

(require 'cl-lib)
(require 'json)
(require 'ogent-tool-approval)
(require 'ogent-ui-approval)
(require 'ogent-ledger)
(require 'ogent-tool-contract)
(require 'ogent-gptel)
(declare-function ogent-tool-spec-get "ogent-models")
(declare-function ogent-ui--execute-tool "ogent-ui-toolcalls"
                  (name args &optional structured))
(declare-function ogent-ui--tool-result-status "ogent-ui-toolcalls" (result))
(declare-function ogent-ui--is-edit-tool-p "ogent-ui-toolcalls")
(declare-function ogent-ui--show-diff-for-tool "ogent-ui-toolcalls")
(declare-function ogent-tools--resolve-path "ogent-tools")
(defvar ogent-tools-result-format 'text)
(defvar ogent-tool-registry)
(defvar ogent-tool-execution-start-function nil
  "Function to notify with the tool name and effects after approval.")

(define-error 'ogent-tool-ledger-write-failed "Tool completion ledger write failed")

(defun ogent-tool-execution-ledger-context ()
  "Capture the enabled state and absolute destination for one tool call.
Ledger configuration changes apply to future calls.  Preserve the caller's
ambient context by binding captured settings only while recording events."
  (list :enabled ogent-ledger-enabled
        :file (and ogent-ledger-enabled (copy-sequence (ogent-ledger--file)))))

(defun ogent-tool-execution-record-start (call effects context)
  "Record CALL with EFFECTS using the captured ledger CONTEXT."
  (let ((ogent-ledger-enabled (plist-get context :enabled))
        (ogent-ledger-file (plist-get context :file)))
    (ogent-ledger-record-tool-start call effects)
    ;; A timeout can interrupt a mutation before a result is delivered.
    (when ogent-tool-execution-start-function
      (funcall ogent-tool-execution-start-function (plist-get call :name) effects))))

(defun ogent-tool-execution-record-finish (call data failure duration effects &optional context)
  "Record terminal CALL with DATA, FAILURE, DURATION and EFFECTS.
Use captured ledger CONTEXT when supplied.  Return the storage error on
failure, preserving terminal result delivery."
  (let ((ogent-ledger-enabled (if context (plist-get context :enabled) ogent-ledger-enabled))
        (ogent-ledger-file (if context (plist-get context :file) ogent-ledger-file)))
    (condition-case err
        (progn
          (ogent-ledger-record-tool-finish call data failure duration effects)
          nil)
      (error err))))

(defun ogent-tool-execution-ledger-warning (err)
  "Return a visible ledger completion warning for ERR."
  (format "Tool has already completed, but its ledger completion could not be recorded: %s. Inspect retained result data and configure ogent-ledger-file as a writable file for future calls. Do not rerun the tool merely to repair the ledger"
          (error-message-string err)))

(defun ogent-tool-execution-result (name status &optional data code message)
  "Return a versioned result for NAME with STATUS and DATA.
Include a typed error with CODE and MESSAGE when supplied."
  (list :contract_version "1" :tool (format "%s" name) :status status
        :data (or data :json-null)
        :error (if code (list :code code :message message
                              :recovery
                              (pcase code
				("unknown_tool" "Call ogent-agent-capabilities to inspect available names and aliases")
				("invalid_arguments" (format "Call (ogent-agent-describe %S) for the declared arguments" (format "%s" name)))
				((or "denied" "approval_required") "Use the normal user approval/review flow; do not retry with relaxed policy")
				("snapshot_changed" "Restart the original read/search call from its first page")
				((or "command_failed" "timeout" "cancelled") "Inspect retained stdout/stderr and exit_code before deciding whether to retry")
                                ("ledger_write_failed" "The tool has already completed; inspect retained data and configure ogent-ledger-file as a writable file for future calls. Do not rerun the tool merely to repair the ledger")
                                ("unsupported_result" "The tool has already completed; inspect retained data and its result contract. Do not rerun the tool merely to rebuild its result")
				(_ "Inspect the error message and tool contract before retrying")))
                 :json-null)
        :next []))

(defun ogent-tool-execution-json (data)
  "Serialize result DATA, returning a typed error for unsupported values.
Preserve callback delivery even when an extension returns non-JSON objects
or raw filename bytes that cannot be represented as Unicode."
  (ogent-tool-contract--json-text
   (condition-case nil
       (concat (json-serialize data :null-object :json-null :false-object :json-false) "\n")
     (error
      (concat (json-serialize
               (ogent-tool-execution-result
                "serialization" "error" nil "unsupported_output"
                "Result cannot be represented as JSON; use Unicode filenames and JSON-compatible tool values")
               :null-object :json-null :false-object :json-false) "\n")))))

(defun ogent-tool-execution-process-error (data)
  "Return the stable failure code for process DATA, or nil on success."
  (cond ((eq (plist-get data :timed_out) t) "timeout")
        ((eq (plist-get data :cancelled) t) "cancelled")
        ((and (integerp (plist-get data :exit_code))
              (/= (plist-get data :exit_code) 0)) "command_failed")))

(defun ogent-tool-execution--success (spec args data)
  "Return a structured terminal result for SPEC, ARGS and DATA."
  (let* ((name (plist-get spec :name))
         (structured (plist-get spec :result-function))
         (code (and structured (ogent-tool-execution-process-error data)))
         (result (ogent-tool-execution-result
                  name (if code "error" "ok")
                  (if structured data (list :value data)) code
                  (when code "Inspect stdout, stderr and exit_code; correct the command or increase its timeout before retrying"))))
    (when (and structured (eq (plist-get data :has_more) t))
      (let ((next-args (copy-sequence args)))
        (setq next-args (plist-put next-args :offset (plist-get data :next_offset)))
        (when (memq name '(read-file glob grep))
          (setq next-args
                (plist-put next-args (if (eq name 'read-file) :file_path :path)
                           (or (plist-get data :path)
                               (ogent-tools--resolve-path (or (plist-get args :path) "."))))))
        (when (eq name 'read-file)
          (setq next-args (plist-put next-args :column (plist-get data :next_column))))
        (let ((print-length nil) (print-level nil))
          (setq result
                (plist-put result :next
                           (vector (list :tool (symbol-name name) :args next-args
                                         :snapshot (plist-get data :snapshot)
                                         :call (prin1-to-string
                                                (list 'ogent-agent-call (symbol-name name)
                                                      (list 'quote next-args))))))))))
    result))

(defun ogent-tool-execution--schema (spec)
  "Return SPEC's named structured argument schema."
  (plist-put (copy-sequence spec) :args
             (append (plist-get spec :args) (plist-get spec :result-args))))

(defun ogent-tool-execution-copy-data (value)
  "Copy mutable strings, lists, vectors and object tables in contract VALUE."
  (cond ((functionp value) value)
        ((stringp value) (copy-sequence value))
        ((hash-table-p value)
         (let ((copy (copy-hash-table value)))
           (clrhash copy)
           (maphash (lambda (key item)
                      (puthash (if (memq (hash-table-test value) '(eq eql)) key
                                 (ogent-tool-execution-copy-data key))
                               (ogent-tool-execution-copy-data item) copy))
                    value)
           copy))
        ;; Walk lists iteratively; recursion on the tail limits their length.
        ((consp value)
         (let (items)
           (while (consp value)
             (push (ogent-tool-execution-copy-data (pop value)) items))
           (nconc (nreverse items)
                  (and value (ogent-tool-execution-copy-data value)))))
        ((vectorp value) (vconcat (mapcar #'ogent-tool-execution-copy-data value)))
        (t value)))

(defun ogent-tool-execution-snapshot-equal-p (left right)
  "Compare contract snapshots LEFT and RIGHT, including object table values."
  (cond ((eq left right) t)
        ((and (hash-table-p left) (hash-table-p right))
         (and (eq (hash-table-test left) (hash-table-test right))
              (= (hash-table-count left) (hash-table-count right))
              (let ((missing (make-symbol "missing")) (same t))
                (maphash (lambda (key value)
                           (unless (ogent-tool-execution-snapshot-equal-p
                                    value (gethash key right missing))
                             (setq same nil)))
                         left)
                same)))
        ((and (consp left) (consp right))
         (while (and (consp left) (consp right)
                     (ogent-tool-execution-snapshot-equal-p (car left) (car right)))
           (setq left (cdr left)
                 right (cdr right)))
         (and (not (and (consp left) (consp right)))
              (ogent-tool-execution-snapshot-equal-p left right)))
        ((and (vectorp left) (vectorp right) (= (length left) (length right)))
         (cl-loop for index below (length left)
                  always (ogent-tool-execution-snapshot-equal-p (aref left index) (aref right index))))
        (t (equal left right))))

(defun ogent-tool-execution-snapshot (spec)
  "Copy registry SPEC metadata while preserving callable closure identity."
  (cl-loop for (key value) on spec by #'cddr
           append (list key (if (memq key '(:function :async-function :result-function :result-async-function))
                                value
                              (ogent-tool-execution-copy-data value)))))

(defun ogent-tool-execution--failure (name code err)
  "Return a typed failure for NAME from ERR, defaulting to CODE."
  (ogent-tool-execution-result
   name "error" nil
   (pcase (car-safe err)
     ('ogent-tool-process-search-timeout "timeout")
     ((or 'ogent-tool-process-search-cancelled 'ogent-tool-request-cancelled)
      "cancelled")
     ('ogent-tool-process-start-failed "process_start_failed")
     ('ogent-tool-process-unavailable "dependency_missing")
     ('ogent-tool-process-output-error "unsupported_output")
     ('ogent-tool-results-output-error "unsupported_output")
     ('ogent-tool-process-search-failed "search_failed")
     (_ code))
   (if (consp err) (error-message-string err) (format "%s" err))))

(defun ogent-tool-execution--terminal-result (spec args data failure)
  "Return SPEC's terminal result from ARGS, DATA and FAILURE.
Retain completed DATA if constructing an extension result fails."
  (condition-case err
      (if failure
          (let ((result (ogent-tool-execution--failure
                         (plist-get spec :name) "execution_failed" failure)))
            (if data
                (plist-put result :data
                           (if (plist-get spec :result-function) data (list :value data)))
              result))
        (ogent-tool-execution--success spec args data))
    (error
     (ogent-tool-execution-result
      (plist-get spec :name) "error"
      (if (plist-get spec :result-function) data (list :value data))
      "unsupported_result"
      (format "Tool has already completed, but its result could not be interpreted: %s"
              (error-message-string err))))))

(defun ogent-tool-execution--ledger-failure (result err)
  "Return retained RESULT with a typed ledger failure from ERR."
  (let* ((failure (ogent-tool-execution-result
                   (plist-get result :tool) "error" (plist-get result :data)
                   "ledger_write_failed" (ogent-tool-execution-ledger-warning err)))
         (tool-error (plist-get result :error)))
    (unless (eq tool-error :json-null)
      (plist-put (plist-get failure :error) :tool_error tool-error))
    (plist-put failure :next (plist-get result :next))))

(defun ogent-tool-execution--start (spec args values callback)
  "Start asynchronous SPEC with ARGS, VALUES and terminal CALLBACK.
Attempt one ledger terminal even if the tool completes twice or fails after
completion.  Deliver retained results even when completion recording fails.
Adapt native callback-last tools to the result contract."
  (let* ((name (plist-get spec :name))
         (call (list :name (symbol-name name) :args args))
         (effects (plist-get spec :effects))
         (function (or (plist-get spec :result-async-function) (plist-get spec :function)))
         (ledger-context (ogent-tool-execution-ledger-context))
         ;; Keep the implementation that accepts this context across reloads.
         (finish (symbol-function 'ogent-tool-execution-record-finish))
         (started (float-time)) finished
         (complete (lambda (data &optional failure)
                     (unless finished
                       (setq finished t)
                       (let* ((result (ogent-tool-execution--terminal-result spec args data failure))
                              (ledger-error
                               (funcall
                                finish call data
                                (unless (eq (plist-get result :error) :json-null)
                                  (plist-get (plist-get result :error) :message))
                                (- (float-time) started) effects ledger-context)))
                         (funcall callback (if ledger-error
                                               (ogent-tool-execution--ledger-failure result ledger-error)
                                             result)))))))
    (ogent-tool-execution-record-start call effects ledger-context)
    (condition-case err
        (progn
          (ogent-ui-approval-check-active)
          (let ((process (apply function (append values (list complete)))))
            (and (processp process) process)))
      (error (funcall complete nil err) nil))))

(defun ogent-tool-execution--not-run (result)
  "Mark the executor's RESULT as produced without invoking the tool."
  ;; Keep provenance off the wire and outside tool-controlled data.
  (plist-put result :status (propertize (plist-get result :status) 'ogent-replay-safe t)))

(defun ogent-tool-execution-call (name args &optional callback prompt legacy)
  "Dispatch NAME with ARGS, optional CALLBACK, PROMPT and LEGACY flags.
Validate before approval.  Ask for approval only when PROMPT is non-nil.
Return a typed result.  Preserve the existing edit review and ledger
owners.  Use text results for synchronous LEGACY history entries.
When CALLBACK is non-nil, call it once with the terminal result and return
the process for asynchronous tools.  Other tools can complete immediately."
  (when (and callback (not (functionp callback)))
    (user-error "Provide a function callback accepting one terminal result"))
  (let ((phase "unknown_tool") spec canonical schema deferred delivered)
    (cl-labels ((deliver (result)
                  (unless delivered
                    (setq delivered t)
                    (funcall callback result))))
      (let ((result
             (condition-case err
		 (progn
		   (setq spec (ogent-tool-execution-snapshot (ogent-tool-spec-get name)))
		   (unless spec
		     (user-error "%s" (ogent-tool-contract-name-hint
				       name (mapcar (lambda (item) (plist-get item :name))
						    ogent-tool-registry))))
		   (setq name (plist-get spec :name)
			 phase "invalid_arguments"
                         schema (if legacy spec (ogent-tool-execution--schema spec)))
		   (let ((values (ogent-tool-execution-copy-data
				  (ogent-tool-contract-values schema args))))
		     (setq canonical
			   (cl-loop for argument in (plist-get schema :args)
				    for value in values
				    unless (and (plist-get argument :optional) (null value))
				    append (list (intern (concat ":" (plist-get argument :name))) value))))
		   (when (and (plist-get spec :async) (not callback))
		     (setq phase "async_required")
		     (user-error "This tool requires ogent-agent-call-async with a terminal callback"))
		   (pcase (ogent-tool-approval-check name canonical (not prompt))
		     ('required
                      (ogent-tool-execution--not-run
                       (ogent-tool-execution-result
                        name "approval_required" nil "approval_required"
                        "This call needs user approval under the current effects policy; use the normal tool review flow or an existing explicit allow rule")))
                     ('denied
                      (ogent-tool-execution--not-run
                       (ogent-tool-execution-result
                        name "denied" nil "denied" "Current approval policy denies this tool; ask the user to review the decision")))
                     ('approved
		      (setq phase "unavailable")
		      (unless (ogent-tool-execution-snapshot-equal-p spec (ogent-tool-spec-get name))
			(user-error "Registry entry changed before execution; rediscover the tool and retry"))
		      (require 'ogent-ui-toolcalls)
                      (ogent-ui-approval-check-active)
                      (setq phase "execution_failed")
		      (cond
		       ((ogent-ui--is-edit-tool-p (symbol-name name))
                        (ogent-ui--show-diff-for-tool (symbol-name name) canonical)
                        (ogent-tool-execution--not-run
                         (ogent-tool-execution-result name "proposed" (list :review_required t))))
                       (legacy
                        (let ((text (ogent-ui--execute-tool name canonical)))
                          (if (eq (ogent-ui--tool-result-status text) 'error)
                              (ogent-tool-execution-result name "error" nil phase text)
                            (ogent-tool-execution-result name "ok" (list :value text)))))
		       ((and callback (or (plist-get spec :result-async-function)
					  (plist-get spec :async)))
			(setq deferred t)
			(ogent-tool-execution--start
			 spec canonical (ogent-tool-contract-values schema canonical) #'deliver))
		       (t
			(let ((data (ogent-ui--execute-tool name canonical t)))
			  (ogent-tool-execution--success spec canonical data)))))
                     (_ (signal 'ogent-tool-request-cancelled nil))))
               (error
                (setq deferred nil)
                (if (eq (car err) 'ogent-tool-ledger-write-failed)
                    (ogent-tool-execution--ledger-failure
                     (ogent-tool-execution--terminal-result spec canonical (nth 1 err) (nth 2 err))
                     (nth 3 err))
                  (let ((failure (ogent-tool-execution--failure name phase err)))
                    (if (member phase '("unknown_tool" "invalid_arguments" "unavailable"))
                        (ogent-tool-execution--not-run failure)
                      failure)))))))
        (if (and callback (not deferred)) (progn (deliver result) nil) result)))))

(defun ogent-tool-execution--json-call (spec values)
  "Execute snapshot SPEC with gptel VALUES and return versioned JSON."
  (let* ((name (plist-get spec :name))
         (async (plist-get spec :async))
         (callback (and async (pop values))) delivered)
    (when (and async (not (functionp callback)))
      (user-error "Async tool %s requires a callback first" name))
    (cl-labels ((serialize (result)
                  (let ((json (ogent-tool-execution-json result)))
                    (if (get-text-property 0 'ogent-replay-safe (plist-get result :status))
                        (propertize json 'ogent-replay-safe t)
                      json)))
                (deliver (result)
                  (unless delivered
                    (setq delivered t)
                    (funcall callback (serialize result)))))
      (let (args refusal)
        (condition-case err
            (let* ((schema (ogent-tool-execution--schema spec))
                   (validated (ogent-tool-contract-validate-values schema values)))
              (setq args (cl-loop for arg in (plist-get schema :args)
                                  for value in validated
                                  unless (and (plist-get arg :optional) (null value))
                                  append (list (intern (concat ":" (plist-get arg :name))) value)))
              (unless (ogent-tool-execution-snapshot-equal-p spec (ogent-tool-spec-get name))
                (setq refusal (ogent-tool-execution-result
                               name "error" nil "unavailable" "Tool registry entry changed; rediscover before retrying"))))
          (error (setq refusal (ogent-tool-execution--failure name "invalid_arguments" err))))
        (cond
         (refusal
          (setq refusal (ogent-tool-execution--not-run refusal))
          (if async (deliver refusal) (serialize refusal)))
         (async (ogent-tool-execution-call name args #'deliver t))
         (t (serialize (ogent-tool-execution-call name args nil t))))))))

(defun ogent-tool-execution--model-text (result)
  "Return tool RESULT in a form that gptel can serialize for the model."
  (if (stringp result)
      (ogent-gptel-safe-text (substring-no-properties result))
    result))

(defun ogent-tool-execution--refusal-text (text)
  "Mark TEXT as a local refusal after conversion for the model."
  (propertize (ogent-tool-execution--model-text text) 'ogent-replay-safe t))

(defun ogent-tool-execution-wrapper (spec &optional result-format)
  "Return a gptel function enforcing policy and ledger recording for SPEC.
Adapt gptel's callback-first convention to ogent's callback-last async specs.
Reject stale tool objects after registry removal or schema replacement.
Capture RESULT-FORMAT, defaulting to `ogent-tools-result-format'."
  ;; Preserve the function's closure environment when copying metadata.
  (let ((name (plist-get spec :name))
        (format (or result-format ogent-tools-result-format))
        (snapshot (ogent-tool-execution-snapshot spec)))
    (lambda (&rest values)
      (if (eq format 'json)
          (ogent-tool-execution--json-call snapshot values)
	(let* ((async (plist-get snapshot :async))
               (callback (and async (pop values)))
               args invoked
               (result
		(condition-case err
                    (progn
                      (when (and async (not (functionp callback)))
			(user-error "Async tool %s requires a callback first; pass the result callback before arguments" name))
                      (setq values (ogent-tool-execution-copy-data
                                    (ogent-tool-contract-validate-values snapshot values))
                            args (cl-loop for arg in (plist-get snapshot :args)
                                          for value in values
                                          unless (and (plist-get arg :optional) (null value))
                                          append (list (intern (concat ":" (plist-get arg :name)))
                                                       value)))
                      (cond
		       ((not (ogent-tool-execution-snapshot-equal-p snapshot (ogent-tool-spec-get name)))
                        (ogent-tool-execution--refusal-text
                         "Tool unavailable: its registry entry changed or was removed"))
		       ((not (eq (ogent-tool-approval-check name args) 'approved))
                        (ogent-tool-execution--refusal-text
                         "Tool execution denied by user"))
		       ((not (ogent-tool-execution-snapshot-equal-p snapshot (ogent-tool-spec-get name)))
                        (ogent-tool-execution--refusal-text
                         "Tool unavailable: its registry entry changed during approval"))
		       (t
                        (require 'ogent-ui-toolcalls)
                        (ogent-ui-approval-check-active)
                        (cond
			 ((ogent-ui--is-edit-tool-p (symbol-name name))
			  (ogent-ui--show-diff-for-tool (symbol-name name) args)
                          (ogent-tool-execution--refusal-text
                           "Edit proposed for user review"))
			 (async
                          (setq invoked t)
                          (ogent-tool-execution--async snapshot args values callback)
			  :async)
                         (t
                          (setq invoked t)
                          (ogent-tool-execution--model-text (ogent-ui--execute-tool name args)))))))
                  (error
                   (let ((message (concat "Tool error: " (error-message-string err))))
                     (if invoked
                         (ogent-tool-execution--model-text message)
                       (ogent-tool-execution--refusal-text message)))))))
          (when (and async (not (functionp callback)))
            (user-error "Async tool %s requires a callback first; pass the result callback before arguments" name))
          (if async
              (unless (eq result :async)
                (funcall callback result))
            result))))))

(defun ogent-tool-execution--async (spec args values callback)
  "Execute async SPEC with ARGS, positional VALUES and gptel CALLBACK."
  (let* ((call (list :name (symbol-name (plist-get spec :name)) :args args))
         (effects (plist-get spec :effects))
         (ledger-context (ogent-tool-execution-ledger-context))
         (finish (symbol-function 'ogent-tool-execution-record-finish))
         (started (float-time))
         (finished nil)
         (complete (lambda (result &optional failure)
                     (unless finished
                       (setq finished t)
                       (let ((terminal (or result (concat "Tool error: " failure)))
                             (ledger-error
                              (funcall finish call result failure
                                       (- (float-time) started) effects ledger-context)))
                         (funcall callback
                                  (ogent-tool-execution--model-text
                                   (if ledger-error
                                       (format "%s\n[Ledger warning: %s]" terminal
                                               (ogent-tool-execution-ledger-warning ledger-error))
                                     terminal))))))))
    (ogent-tool-execution-record-start call effects ledger-context)
    (condition-case err
        (progn
          (ogent-ui-approval-check-active)
          (apply (plist-get spec :function) (append values (list complete))))
      (error (funcall complete nil (error-message-string err))))))

(provide 'ogent-tool-execution)
;;; ogent-tool-execution.el ends here
