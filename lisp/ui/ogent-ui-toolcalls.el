;;; ogent-ui-toolcalls.el --- Tool execution, drawers, and inline diffs -*- lexical-binding: t; -*-

;;; Commentary:
;; The tool-call subsystem for ogent UI: synchronous/async tool execution
;; with ledger wrapping, Org `:TOOL:' drawer rendering (including the
;; streaming drawer state machine), and inline/unified diff previews with
;; accept/reject for edit-tool proposals.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'org-fold-core)
(require 'ogent-ui-core)
(require 'ogent-ui-format)
(require 'ogent-tool-approval)
(require 'ogent-tool-effects)
(require 'ogent-ledger)
(require 'ogent-edit-format)
(require 'ogent-tools)
(require 'ogent-tool-contract)
(require 'ogent-tool-execution)
(declare-function ogent-tool-execution-process-error "ogent-tool-execution")

;; Specials read/let-bound by the tool subsystem.
(defvar ogent-tool-registry)
(defvar ogent-zen-mode)
(defvar ogent-zen-tool-calls-inline)
(defvar ogent-tools-project-root)
(defvar ogent-tool-request-active-function)
(defvar ogent-tool-execution-start-function)

;; Zen out-of-band tool recording (decoupled: declare + fboundp, never required).
(declare-function ogent-zen--tool-record-active-p "ogent-zen-tools" ())
(declare-function ogent-zen-record-tool-call
                  "ogent-zen-tools" (name args result &optional status context))
(declare-function ogent-zen-tool-record-append "ogent-zen-tools" (record chunk))
(declare-function ogent-zen-tool-record-finish
                  "ogent-zen-tools" (record status &optional detail))
(declare-function org-fold-region "org-fold" (from to flag &optional spec))

;; Inline-edit display (loaded lazily by the edit subsystem).
(declare-function inline-diff-preview "inline-diff" (replacements apply-function))

;; Tool execution helpers from sibling subsystems.
(declare-function ogent-tool-spec-get "ogent-models" (name))
(declare-function ogent-debug-log-tool-call "ogent-debug")
(declare-function ogent-tools--resolve-path "ogent-tools")
(declare-function gptel-tool-name "ext:gptel-request" t t)
(declare-function gptel-tool-function "ext:gptel-request" t t)
(declare-function gptel-tool-async "ext:gptel-request" t t)
(declare-function gptel-tool-args "ext:gptel-request" t t)

(defun ogent-ui--tool-request-guard (request)
  "Return a predicate tied to the active generation of REQUEST."
  (let ((id (ogent-ui-request-id request)))
    (lambda ()
      (and (or (null id) (eq request (gethash id ogent-ui--request-table)))
           (buffer-live-p (ogent-ui-request-buffer request))
           (not (ogent-ui-request-closed request))
           (memq (ogent-ui-request-status request) '(nil wait type tool))))))

(defun ogent-ui--tool-entry-name (entry)
  "Return the tool name from a gptel triple or provider plist ENTRY."
  (let* ((tool (car-safe entry))
         (name (if (keywordp tool)
                   (plist-get entry :name)
                 (or (and (fboundp 'gptel-tool-name)
                          (ignore-errors (gptel-tool-name tool)))
                     (and (consp tool) (plist-get tool :name))
                     tool))))
    (or (ogent-tool--name-string name) "unknown")))

(defun ogent-ui--tool-entry-args (entry)
  "Return the arguments from a gptel triple or provider plist ENTRY."
  (if (keywordp (car-safe entry))
      (or (plist-get entry :args) (plist-get entry :input)
          (plist-get entry :arguments))
    (cadr entry)))

(defun ogent-ui--tool-entry-result (entry)
  "Return the result from a gptel triple or provider plist ENTRY."
  (if (keywordp (car-safe entry)) (plist-get entry :result) (nth 2 entry)))

(defun ogent-ui--nonblank-tool-id (id)
  "Return ID unless it is a blank string."
  (unless (and (stringp id) (string-blank-p id)) id))

(defun ogent-ui--tool-call-id (call)
  "Return the first nonblank provider identifier in CALL."
  (cl-some (lambda (key) (ogent-ui--nonblank-tool-id (plist-get call key)))
           '(:id :call-id :tool-call-id :call_id :tool_call_id)))

(defun ogent-ui--begin-tool-round (state pending &optional number)
  "Start a round in STATE for provider list PENDING or explicit NUMBER."
  (unless (and (or (consp pending) number)
               (or (not pending) (eq pending (ogent-ui-tool-state-uses state)))
               (or (not number) (equal number (ogent-ui-tool-state-provider-round state))))
    (cl-incf (ogent-ui-tool-state-round state))
    (setf (ogent-ui-tool-state-uses state) pending
          (ogent-ui-tool-state-provider-round state) number
          (ogent-ui-tool-state-result-batch state) nil)
    ;; IDs, positions and continuations are unique only within a round.
    (clrhash (ogent-ui-tool-state-calls state))
    (clrhash (ogent-ui-tool-state-callbacks state))
    (clrhash (ogent-ui-tool-state-results state))))

(defun ogent-ui--track-tool-round (state info &optional entries results)
  "Track the provider round in STATE for INFO and optional ENTRIES.
With RESULTS, also recognize a batch without a prior announcement."
  (let* ((uses (plist-get info :tool-use))
         (number (or (plist-get info :tool-round) (plist-get info :round)))
         (batch (or (plist-get info :tool-result) entries))
         (last (ogent-ui-tool-state-result-batch state))
         (callbacks (ogent-ui-tool-state-callbacks state)))
    (cond
     ;; gptel mutates the provider list in place until the round ends.
     ((or (consp uses) number)
      (ogent-ui--begin-tool-round state uses number))
     ;; Some providers announce tool use with only a boolean.
     ((null entries)
      (when (or last (zerop (ogent-ui-tool-state-round state)))
        (ogent-ui--begin-tool-round state uses)))
     (results
      ;; A metadata-free echo of a confirmed result can lack the ID.
      ;; For automatic tools the result list itself identifies the batch.
      (when (or (zerop (ogent-ui-tool-state-round state))
                (and last (not (eq last batch))
                     (or (plist-get info :tool-result)
                         (zerop (hash-table-count callbacks)))))
        (ogent-ui--begin-tool-round state nil)))
     ((or (zerop (ogent-ui-tool-state-round state))
          (and last (cl-some (lambda (entry)
                               (not (gethash (nth 2 entry) callbacks)))
                             entries)))
      (ogent-ui--begin-tool-round state nil)))
    (when results
      (setf (ogent-ui-tool-state-result-batch state) batch))))

(defun ogent-ui--matching-tool-call (entry pending)
  "Match gptel ENTRY to one of the PENDING provider entries."
  (let* ((name (ogent-ui--tool-entry-name entry))
         (args (ogent-ui--tool-entry-args entry))
         (candidates
          (cl-remove-if-not (lambda (call)
                              (or (not (plist-get call :name))
                                  (equal name (ogent-ui--tool-entry-name call))))
                            pending)))
    ;; gptel passes the original argument plist through to the triple.
    ;; Prefer its identity when different calls have identical arguments.
    (or (and args (cl-find args candidates :key #'ogent-ui--tool-entry-args :test #'eq))
        (cl-find-if (lambda (call)
                      (or (not (or (plist-member call :args)
                                   (plist-member call :arguments)
                                   (plist-member call :input)))
                          (equal args (ogent-ui--tool-entry-args call))))
                    candidates))))

(defun ogent-ui--new-tool-entries (state entries info &optional results)
  "Claim new ENTRIES for STATE using provider metadata in INFO.
With RESULTS, consume result deliveries independently of pending tools."
  (when entries (ogent-ui--track-tool-round state info entries results))
  (let* ((uses (ogent-ui-tool-state-uses state))
         (remaining (and (consp uses) (reverse uses)))
         (number (ogent-ui-tool-state-provider-round state))
         (calls (ogent-ui-tool-state-calls state))
         (callbacks (ogent-ui-tool-state-callbacks state))
         (seen (ogent-ui-tool-state-results state))
         (index 0) fresh)
    (dolist (entry entries)
      (let* ((provider-call (ogent-ui--matching-tool-call entry remaining))
             (plist (keywordp (car entry)))
             (extra (unless plist (nthcdr 3 entry)))
             (id (or (and plist (ogent-ui--tool-call-id entry))
                     (if (keywordp (car extra))
                         (ogent-ui--tool-call-id extra)
                       (ogent-ui--nonblank-tool-id (car extra)))
                     (ogent-ui--tool-call-id provider-call)
                     (and (not (cdr entries))
                          (or (ogent-ui--nonblank-tool-id (plist-get info :tool-call-id))
                              (ogent-ui--nonblank-tool-id (plist-get info :call-id))))))
             (callback (if plist entry (nth 2 entry)))
             (position (and (or results number)
                            (list index (ogent-ui--tool-entry-name entry)
                                  (ogent-ui--tool-entry-args entry))))
             ;; Match a provider slot even when parallel tools share an ID.
             (slot (and id provider-call (cl-position provider-call uses :test #'eq)))
             (key (cond
                   (slot (cons id slot))
                   (results (or id position))
                   (number (or id position))
                   (plist id))))
        (when provider-call (setq remaining (delq provider-call remaining)))
        (cl-incf index)
        (cond
         (results
          (unless (gethash key seen)
            ;; A redelivery may omit the original provider metadata.
            (puthash position t seen)
            (puthash key t seen)
            (push entry fresh)))
         ;; A bare ID cannot identify a continuation across batches.
         ((not (if key (gethash key calls) (gethash callback callbacks)))
          (when key (puthash key t calls))
          (puthash callback t callbacks)
          (push entry fresh)))))
    (nreverse fresh)))

(defun ogent-ui--note-tool-effect (state name effects)
  "Record NAME in STATE unless EFFECTS establish a local read-only call."
  (let ((normalized (ogent-tool-effects-normalize effects)))
    (unless (and normalized
                 (cl-every (lambda (effect)
                             (and (eq (plist-get effect :kind) 'read)
                                  (not (memq (plist-get effect :target)
                                             '(external network)))
                                  (not (eq (plist-get effect :scope) 'external))))
                           normalized))
      (cl-pushnew name (ogent-ui-tool-state-unsafe-tools state) :test #'equal))))

(defun ogent-ui--note-tool-result (state name result)
  "Record effects for NAME in STATE when gptel supplies a terminal RESULT."
  ;; Some tools run outside the ogent executor.  A missing effects
  ;; declaration is insufficient evidence that replay would be safe.
  (unless (and (stringp result)
               (> (length result) 0)
               (get-text-property 0 'ogent-replay-safe result))
    (ogent-ui--note-tool-effect state name (ogent-ui--tool-ledger-effects name))))

(defun ogent-ui--deliver-tool-result (callback name result)
  "Deliver RESULT for NAME once and warn if CALLBACK fails."
  (condition-case err
      (funcall callback result)
    (error
     (display-warning 'ogent
                      (format "Tool %s result callback failed: %s"
                              name (error-message-string err))
                      :error))))

(defun ogent-ui--complete-pending-tools (pending &optional state info)
  "Execute new PENDING tools using request STATE and provider INFO.
Only the original continuation may advance gptel for a given call."
  (let* ((active (bound-and-true-p ogent-tool-request-active-function))
         (state (or state (make-ogent-ui-tool-state)))
         (pending (ogent-ui--new-tool-entries state pending info)))
    (while (and pending (or (not active) (funcall active)))
      (let* ((call (pop pending))
             (tool (car call))
             (args (cadr call))
             (callback (nth 2 call))
             (finished nil)
             (complete (lambda (result)
                         (unless finished
                           (setq finished t)
                           (when (or (not active) (funcall active))
                             (let ((name (ogent-ui--tool-entry-name call)))
                               (ogent-ui--note-tool-result state name result)
                               (ogent-ui--deliver-tool-result callback name result)))))))
        (unless (functionp callback) (error "Missing gptel tool result callback"))
        (condition-case err
            (let ((values (mapcar
                           (lambda (arg)
                             (plist-get args (intern (concat ":" (plist-get arg :name)))))
                           (gptel-tool-args tool))))
              (if (gptel-tool-async tool)
                  (apply (gptel-tool-function tool) complete values)
                (funcall complete (apply (gptel-tool-function tool) values))))
          (error (funcall complete (concat "Tool error: " (error-message-string err)))))))))

(defun ogent-ui--async-tool-p (tool-name)
  "Return non-nil if TOOL-NAME supports async streaming execution.
Checks the tool spec for an :async-function property."
  (and ogent-stream-tool-output
       (when-let* ((tool-symbol (ogent-tool--name-symbol tool-name))
                   (spec (and (fboundp 'ogent-tool-spec-get)
                              (ogent-tool-spec-get tool-symbol))))
         (plist-get spec :async-function))))

(defun ogent-ui--make-streaming-callback (drawer callback-style)
  "Create a callback function for DRAWER based on CALLBACK-STYLE.
CALLBACK-STYLE is :stream (bash-style) or :match (grep-style)."
  (pcase callback-style
    ;; Stream style: (stdout chunk), (stderr chunk), (done exit-code), (error msg)
    (:stream
     (lambda (type data)
       (pcase type
         ((or 'stdout 'chunk)
          (ogent-ui--streaming-drawer-append drawer data))
         ('stderr
          (ogent-ui--streaming-drawer-append drawer (propertize data 'face 'error)))
         ('done
          (ogent-ui--streaming-drawer-finalize
           drawer
           (if (= data 0) 'success 'error)
           data)
          (ogent-ui--streaming-drawer-cleanup drawer))
         ('error
          (ogent-ui--streaming-drawer-append
           drawer (format "\n[Error: %s]" data))
          (ogent-ui--streaming-drawer-finalize drawer 'error)
          (ogent-ui--streaming-drawer-cleanup drawer)))))
    ;; Match style: (match line), (done count), (error msg)
    (:match
     (let ((line-count 0))
       (lambda (type data)
         (pcase type
           ('match
            (cl-incf line-count)
            (ogent-ui--streaming-drawer-append drawer (concat data "\n")))
           ('done
            (ogent-ui--streaming-drawer-finalize
             drawer 'success
             (format "%d matches" data))
            (ogent-ui--streaming-drawer-cleanup drawer))
           ('error
            (ogent-ui--streaming-drawer-append
             drawer (format "\n[Error: %s]" data))
            (ogent-ui--streaming-drawer-finalize drawer 'error)
            (ogent-ui--streaming-drawer-cleanup drawer))))))
    ;; Default: treat as stream style
    (_
     (ogent-ui--make-streaming-callback drawer :stream))))

(defun ogent-ui--execute-tool-async (tool-name tool-args)
  "Execute TOOL-NAME with TOOL-ARGS asynchronously with streaming output.
Returns the streaming drawer struct.  Output is streamed to the drawer.
Uses the :async-function and :async-callback-style from the tool spec."
  (let* ((drawer (ogent-ui--insert-streaming-drawer tool-name tool-args))
         (spec (and (fboundp 'ogent-tool-spec-get)
                    (when-let* ((tool-symbol (ogent-tool--name-symbol tool-name)))
                      (ogent-tool-spec-get tool-symbol))))
         (async-func (plist-get spec :async-function))
         (callback-style (or (plist-get spec :async-callback-style) :stream))
         (arg-values (ogent-ui--extract-tool-args spec tool-args))
         (base-callback (ogent-ui--make-streaming-callback drawer callback-style)))
    (if (and async-func (fboundp async-func))
        ;; Call the async function with args + a ledger-wrapped callback.
        (let* ((tool-call (ogent-ui--tool-ledger-call tool-name tool-args))
               (effects (plist-get spec :effects))
               (ledger-context (ogent-tool-execution-ledger-context))
               (finish (symbol-function 'ogent-tool-execution-record-finish))
               (start (current-time))
               finished
               (callback
                (lambda (type data)
                  (unless finished
                    (when (memq type '(done error))
                      (setq finished t)
                      (when-let* ((err (funcall
                                        finish tool-call (and (eq type 'done) data)
                                        (and (eq type 'error) (format "%s" data))
                                        (float-time (time-subtract (current-time) start))
                                        effects ledger-context)))
                        (ogent-ui--streaming-drawer-append
                         drawer (format "\n[Ledger warning: %s]"
                                        (ogent-tool-execution-ledger-warning err)))))
                    (funcall base-callback type data)))))
          (ogent-tool-execution-record-start tool-call effects ledger-context)
          (condition-case err
              (progn
                (ogent-ui-approval-check-active)
                (apply async-func (append arg-values (list callback))))
            ((error quit)
             (funcall callback 'error (error-message-string err))
             (signal (car err) (cdr err)))))
      ;; Fallback: no async function found. ogent-ui--execute-tool records
      ;; its own ledger events.
      (let ((result (ogent-ui--execute-tool tool-name tool-args)))
        (ogent-ui--streaming-drawer-append drawer result)
        (ogent-ui--streaming-drawer-finalize
         drawer (if (eq (ogent-ui--tool-result-status result) 'error) 'error 'success))
        (ogent-ui--streaming-drawer-cleanup drawer)))
    drawer))

(defun ogent-ui--handle-tool-calls (request tool-calls info)
  "Handle TOOL-CALLS from gptel response INFO for REQUEST.
Each tool call is checked for approval, then executed if approved.
Edit tools (write-file, edit-file) show a diff preview for accept/reject.
Results are displayed in the buffer."
  (let* ((buffer (ogent-ui-request-buffer request))
         (state (ogent-ui-request-tool-state request))
         (tool-calls (ogent-ui--new-tool-entries state tool-calls info))
         (ogent-tool-execution-start-function
          (apply-partially #'ogent-ui--note-tool-effect state))
         (workspace-root (plist-get (ogent-ui-request-context request)
                                    :workspace-root)))
    (with-current-buffer buffer
      (let ((ogent-tool-request-active-function (ogent-ui--tool-request-guard request))
            (ogent-tools-project-root workspace-root)
            (default-directory (or workspace-root default-directory)))
        (save-excursion
          (goto-char (or (ogent-ui-request-response-pos request) (point-max)))
          (while (and tool-calls (funcall ogent-tool-request-active-function))
            (let* ((tool-call (pop tool-calls))
                   (raw-tool-name (plist-get tool-call :name))
                   (tool-name (ogent-tool--name-string raw-tool-name))
                   ;; gptel normalizes to :args, but check
                   ;; :input/:arguments as fallback.
                   (tool-args (or (plist-get tool-call :args)
                                  (plist-get tool-call :input)
                                  (plist-get tool-call :arguments))))
              (if (not tool-name)
                  (ogent-ui--insert-tool-block
                   "unknown" tool-args "[Malformed tool call: missing name]")
                (let ((approval
                       (condition-case err
                           (progn
                             (when-let* ((spec (ogent-tool-spec-get
                                                (ogent-tool--name-symbol tool-name))))
                               (ogent-tool-contract-values spec tool-args))
                             (prog1 (ogent-tool-approval-check tool-name tool-args)
                               (ogent-ui-approval-check-active)))
                         (ogent-tool-request-cancelled 'cancelled)
                         (error (list 'invalid (error-message-string err))))))
                  (pcase approval
                    ('cancelled (setq tool-calls nil))
                    (`(invalid ,detail)
                     (ogent-ui--insert-tool-block tool-name tool-args
                                                  (concat "Tool error: " detail)))
                    (`approved
                     (cond
                      ;; Edit tools: show diff preview.
                      ((ogent-ui--is-edit-tool-p tool-name)
                       (condition-case err
                           (ogent-ui--show-diff-for-tool tool-name tool-args)
                         (error
                          (ogent-ui--insert-tool-block
                           tool-name tool-args
                           (format "[Diff preview error: %s]"
                                   (error-message-string err))))))
                      ;; Async-capable tools: stream output incrementally.
                      ((ogent-ui--async-tool-p tool-name)
                       (ogent-ui--execute-tool-async tool-name tool-args))
                      ;; All other tools: execute synchronously.
                      (t
                       (let ((result (ogent-ui--execute-tool tool-name
                                                             tool-args)))
                         (ogent-ui--insert-tool-block tool-name tool-args
                                                      result)))))
                    (`denied
                     (ogent-ui--insert-tool-block
                      tool-name tool-args
                      "[Tool execution denied by user]"))))))))))))

(defun ogent-ui--tool-ledger-effects (name)
  "Return the declared :effects for tool NAME, or nil."
  (when-let* ((tool-symbol (ogent-tool--name-symbol name))
              (spec (and (fboundp 'ogent-tool-spec-get)
                         (ogent-tool-spec-get tool-symbol))))
    (plist-get spec :effects)))

(defun ogent-ui--tool-ledger-call (name args)
  "Build a ledger tool-call plist for NAME with ARGS."
  (list :name (ogent-tool--name-string name) :args args))

(defun ogent-ui--execute-tool (name args &optional structured)
  "Execute tool NAME with ARGS and return its result.
Looks up tool in `ogent-tool-registry' and calls its function.
When STRUCTURED is non-nil, use its declared result function and extra
result arguments, and re-signal failures after recording them.
Records start/finish to the proof ledger (a no-op unless
`ogent-ledger-enabled') and, when `ogent-debug' is loaded, appends to
the inspectable tool-call history that powers `ogent-debug-replay-tool'."
  (if-let* ((tool-symbol (ogent-tool--name-symbol name))
            (spec (and (fboundp 'ogent-tool-spec-get)
                       (ogent-tool-spec-get tool-symbol)))
            (func (or (and structured (plist-get spec :result-function))
                      (plist-get spec :function))))
      (let* ((tool-call (ogent-ui--tool-ledger-call name args))
             ;; History entries key on a symbol name and carry an id.
             (history-call (list :id (format "tool-%d" (abs (random)))
                                 :name tool-symbol :args args
                                 :structured (and structured t)))
             (effects (plist-get spec :effects))
             (ledger-context (ogent-tool-execution-ledger-context))
             (start (current-time)) result execution-error)
        (ogent-tool-execution-record-start tool-call effects ledger-context)
        (condition-case err
            (let* ((schema (if structured
                               (plist-put (copy-sequence spec) :args
                                          (append (plist-get spec :args)
                                                  (plist-get spec :result-args)))
                             spec))
                   (arg-values (ogent-ui--extract-tool-args schema args)))
              (ogent-ui-approval-check-active)
              (setq result (apply func arg-values)))
          (error (setq execution-error err)))
        (let* ((duration (float-time (time-subtract (current-time) start)))
               (failure (if execution-error
                            (error-message-string execution-error)
                          (and structured (plist-get spec :result-function)
                               (ogent-tool-execution-process-error result))))
               (ledger-error (ogent-tool-execution-record-finish
                              tool-call result failure duration effects ledger-context)))
          (when (fboundp 'ogent-debug-log-tool-call)
            (ogent-debug-log-tool-call
             (plist-put history-call :error failure) result duration))
          (cond
           (ledger-error
            (if structured
                (signal 'ogent-tool-ledger-write-failed
                        (list result execution-error ledger-error))
              (format "%s\n[Ledger warning: %s]"
                      (if execution-error (concat "Tool error: " failure) result)
                      (ogent-tool-execution-ledger-warning ledger-error))))
           (execution-error
            (if structured (signal (car execution-error) (cdr execution-error))
              (concat "Tool error: " failure)))
           (t result))))
    (propertize
     (ogent-tool-contract-name-hint
      name (mapcar (lambda (spec) (plist-get spec :name)) ogent-tool-registry))
     'ogent-replay-safe t)))

(defun ogent-ui--extract-tool-args (spec args)
  "Return validated argument values from ARGS in SPEC order."
  (ogent-tool-contract-values spec args))

(defvar ogent-ui--tool-seq 0
  "Sequence number for generating unique tool IDs.")

(defconst ogent-tool-status-icons
  '((pending . "○")
    (running . "◐")
    (success . "✓")
    (error . "✗"))
  "Status icons for tool calls.")

(defun ogent-ui--tool-context-summary (name args)
  "Generate a brief one-line context summary for tool NAME with ARGS."
  (when (bound-and-true-p ogent-ui-debug-stream-completion)
    (message "[ogent-debug] tool-context-summary: name=%S args=%S args-type=%s"
             name args (type-of args)))
  (let* ((name-str (if (stringp name) name (symbol-name name)))
         (summary
          (pcase name-str
            ((or "read-file" "Read")
             (or (plist-get args :file_path)
                 (plist-get args :path)
                 "file"))
            ((or "bash" "Bash")
             (or (plist-get args :command) ""))
            ((or "glob" "Glob")
             (or (plist-get args :pattern) "pattern"))
            ((or "grep" "Grep")
             (or (plist-get args :pattern) "search"))
            ((or "edit" "Edit" "write" "Write")
             (or (plist-get args :file_path) "file"))
            (_ (let ((first-val (car-safe (cdr-safe args))))
                 (if (stringp first-val) first-val "")))))
         ;; Malformed calls may carry any JSON value.  The summary shares
         ;; a line with the status icon, so it must stay on that line.
         (line (replace-regexp-in-string "[\n\r]+" " " (format "%s" summary))))
    (pcase name-str
      ((or "read-file" "Read" "glob" "Glob" "grep" "Grep"
           "edit" "Edit" "write" "Write")
       line)
      ((or "bash" "Bash")
       (truncate-string-to-width line 30 nil nil "..."))
      (_ (truncate-string-to-width line 25 nil nil "...")))))

(defun ogent-ui--tool-status-icon (status)
  "Return the icon string for STATUS with appropriate face."
  (let ((icon (alist-get status ogent-tool-status-icons "?")))
    (pcase status
      ('success (propertize icon 'face 'success))
      ('error (propertize icon 'face 'error))
      ('running (propertize icon 'face 'warning))
      (_ icon))))

(defun ogent-ui--fold-tool-drawer-region (start end)
  "Fold the Org tool drawer spanning START to END.
Zen buffers hide the entire drawer, including the `:TOOL:' line, because
the run-card headline already carries the usable summary.  Plain Org
buffers keep the normal drawer header visible."
  (when (derived-mode-p 'org-mode)
    (let ((start (if (markerp start) (marker-position start) start))
          (end (if (markerp end) (marker-position end) end)))
      (condition-case nil
          (if (and (bound-and-true-p ogent-zen-mode)
                   (fboundp 'org-fold-region))
              (org-fold-region start end t 'drawer)
            (save-excursion
              (goto-char start)
              (when (fboundp 'org-hide-drawer-toggle)
                (org-hide-drawer-toggle t))))
        (error nil)))))

(defun ogent-ui--tool-result-status (result)
  "Return `error' when RESULT is a tool error or denial string, else `done'."
  (if (and (stringp result)
           (or (string-match-p
                (rx bol "Exit code:" (* blank) (opt (any "+-")) (* "0")
                    (in "1-9") (* digit) (* (any " \t\n\r")) eos)
                result)
               (string-match-p
                (rx (or (seq bos (or "Tool error:" "Unknown tool:" "Tool unavailable:"
                                     "Tool execution denied"))
                        (seq "[" (* nonl) "error") "denied]"))
                result)))
      'error 'done))

(defun ogent-ui--insert-tool-drawer (name args result &optional status)
  "Insert a tool drawer with NAME, ARGS, RESULT, and STATUS.
Uses Org drawer format for collapsible display with summary line."
  (let* ((tool-id (format "tool-%d" (cl-incf ogent-ui--tool-seq)))
         (status (or status (if (eq (ogent-ui--tool-result-status result) 'error)
                                'error 'success)))
         (context (ogent-ui--tool-context-summary name args))
         (icon (ogent-ui--tool-status-icon status))
         (name-str (if (stringp name) name (symbol-name name)))
         (drawer-start (point))
         drawer-end)
    ;; Insert drawer - summary on first line inside drawer
    (insert ":TOOL:\n")
    (insert (format "▶ %s: %s %s\n" name-str context icon))
    ;; Args block
    (insert "#+begin_src elisp :args\n")
    (insert (ogent-ui--escape-drawer-text (pp-to-string args)))
    (unless (bolp) (insert "\n"))
    (insert "#+end_src\n")
    ;; Result block
    (insert "#+begin_src text :result\n")
    (insert (ogent-ui--escape-drawer-text
             (if (stringp result) result (pp-to-string result))))
    (unless (bolp) (insert "\n"))
    (insert "#+end_src\n")
    (insert ":END:\n")
    (setq drawer-end (point))
    ;; Add text properties for tool metadata
    (add-text-properties drawer-start drawer-end
                         (list 'ogent-tool-id tool-id
                               'ogent-tool-name (intern name-str)
                               'ogent-tool-status status
                               'ogent-tool-args args
                               'ogent-tool-result result))
    (ogent-ui--fold-tool-drawer-region drawer-start drawer-end)
    tool-id))

(defun ogent-ui--insert-tool-block (name args result)
  "Insert a tool block with NAME, ARGS, and RESULT.
In Zen buffers (unless `ogent-zen-tool-calls-inline'), record the call
out of band instead of inserting a drawer so the notebook stays small."
  (or (and (fboundp 'ogent-zen--tool-record-active-p)
           (ogent-zen--tool-record-active-p)
           (ogent-zen-record-tool-call
            name args result
            (ogent-ui--tool-result-status result)
            (ogent-ui--tool-context-summary name args))
           t)
      (ogent-ui--insert-tool-drawer name args result)))

(cl-defstruct ogent-streaming-drawer
  "State for a streaming tool drawer."
  id
  buffer
  drawer-start     ; marker at :TOOL:
  result-start     ; marker at start of result content
  result-end       ; marker at end of result content (before #+end_src)
  status-marker    ; marker at status icon position
  name
  args
  char-count       ; total chars streamed
  record)          ; non-nil => virtual recorder; no buffer drawer

(defun ogent-ui--insert-streaming-drawer (name args)
  "Insert a streaming tool drawer for NAME with ARGS.
In Zen buffers (unless `ogent-zen-tool-calls-inline'), record the call
out of band and return a virtual drawer instead of inserting buffer text.
Returns an `ogent-streaming-drawer' struct for updating the drawer."
  (if-let* (((fboundp 'ogent-zen--tool-record-active-p))
            ((ogent-zen--tool-record-active-p))
            (record (ogent-zen-record-tool-call
                     name args "" 'running
                     (ogent-ui--tool-context-summary name args))))
      (make-ogent-streaming-drawer
       :id (format "tool-%d" (cl-incf ogent-ui--tool-seq))
       :buffer (current-buffer)
       :name (if (stringp name) name (symbol-name name))
       :args args :char-count 0 :record record)
    (ogent-ui--insert-streaming-drawer-inline name args)))

(defun ogent-ui--insert-streaming-drawer-inline (name args)
  "Insert a streaming tool drawer for NAME with ARGS as buffer text.
Returns an `ogent-streaming-drawer' struct for updating the drawer."
  (let* ((tool-id (format "tool-%d" (cl-incf ogent-ui--tool-seq)))
         (context (ogent-ui--tool-context-summary name args))
         (icon (ogent-ui--tool-status-icon 'running))
         (name-str (if (stringp name) name (symbol-name name)))
         (drawer-start (point-marker))
         result-start result-end status-marker)
    ;; Insert drawer header
    (insert ":TOOL:\n")
    (insert (format "▶ %s: %s " name-str context))
    (setq status-marker (point-marker))
    (insert (format "%s\n" icon))
    ;; Args block
    (insert "#+begin_src elisp :args\n")
    (insert (ogent-ui--escape-drawer-text (pp-to-string args)))
    (unless (bolp) (insert "\n"))
    (insert "#+end_src\n")
    ;; Result block - a placeholder between markers.  The newline after
    ;; RESULT-END keeps `#+end_src' on its own line while output streams.
    (insert "#+begin_src text :result\n")
    (setq result-start (point-marker))
    (insert "(running...)")
    (setq result-end (point-marker))
    (insert "\n#+end_src\n:END:\n")
    (set-marker-insertion-type result-end t)
    (ogent-ui--fold-tool-drawer-region (marker-position drawer-start)
                                       (point))
    ;; Add text properties (will update when finalized)
    (add-text-properties (marker-position drawer-start) (point)
                         (list 'ogent-tool-id tool-id
                               'ogent-tool-name (intern name-str)
                               'ogent-tool-status 'running
                               'ogent-tool-args args))
    (make-ogent-streaming-drawer
     :id tool-id
     :buffer (current-buffer)
     :drawer-start drawer-start
     :result-start result-start
     :result-end result-end
     :status-marker status-marker
     :name name-str
     :args args
     :char-count 0)))

(defun ogent-ui--streaming-drawer-insert (drawer text)
  "Insert TEXT at the end of DRAWER's result, escaping completed lines.
The line TEXT leaves unfinished stays as is until more output arrives or
`ogent-ui--streaming-drawer-finalize' closes it."
  (let ((result-start (ogent-streaming-drawer-result-start drawer))
        (result-end (ogent-streaming-drawer-result-end drawer)))
    (when (= 0 (ogent-streaming-drawer-char-count drawer))
      (delete-region result-start result-end))
    (cl-incf (ogent-streaming-drawer-char-count drawer) (length text))
    (goto-char result-end)
    ;; After every change to a folded drawer, Org searches all of it for a
    ;; line that would end it early.  Escaping leaves no such line, and the
    ;; searches would take quadratic time.
    (org-fold-core-ignore-fragility-checks
      (let ((line-start (line-beginning-position)))
        (insert text)
        (ogent-ui--streaming-drawer-escape
         line-start (line-beginning-position))))))

(defun ogent-ui--streaming-drawer-escape (start end)
  "Escape the raw drawer text between START and END."
  (when (< start end)
    (let* ((raw (buffer-substring start end))
           (escaped (ogent-ui--escape-drawer-text raw)))
      (unless (string= raw escaped)
        (save-excursion
          (goto-char start)
          (delete-region start end)
          (insert escaped))))))

(defun ogent-ui--streaming-drawer-append (drawer chunk)
  "Append CHUNK to streaming DRAWER's result section.
Returns nil if drawer buffer is dead."
  (if-let* ((record (ogent-streaming-drawer-record drawer)))
      (let ((text (if (stringp chunk) chunk (format "%s" chunk))))
        (ogent-zen-tool-record-append record text)
        (setf (ogent-streaming-drawer-char-count drawer)
              (+ (ogent-streaming-drawer-char-count drawer) (length text)))
        t)
    (let ((buf (ogent-streaming-drawer-buffer drawer)))
      (when (buffer-live-p buf)
        (with-current-buffer buf
          (org-with-wide-buffer
           (let ((inhibit-read-only t))
             (ogent-ui--streaming-drawer-insert drawer chunk))))
        t))))

(defun ogent-ui--streaming-drawer-finalize (drawer status &optional exit-code)
  "Finalize streaming DRAWER with STATUS and optional EXIT-CODE.
STATUS is `success', `error', or other status symbol."
  (if-let* ((record (ogent-streaming-drawer-record drawer)))
      (progn
        (when exit-code
          (ogent-zen-tool-record-append
           record (format "\nExit code: %s" exit-code)))
        (ogent-zen-tool-record-finish
         record (if (eq status 'success) 'done status)))
    (let ((buf (ogent-streaming-drawer-buffer drawer)))
      (when (buffer-live-p buf)
        (with-current-buffer buf
          (org-with-wide-buffer
           (let ((inhibit-read-only t)
                 (drawer-start (ogent-streaming-drawer-drawer-start drawer))
                 (status-marker (ogent-streaming-drawer-status-marker drawer))
                 (result-end (ogent-streaming-drawer-result-end drawer)))
             ;; Update status icon
             (goto-char status-marker)
             (when (looking-at ".")
               (delete-char 1)
               (insert (ogent-ui--tool-status-icon status)))
             ;; Drop the placeholder when there was no output, and add the
             ;; exit code line if provided.
             (ogent-ui--streaming-drawer-insert
              drawer
              (cond ((not exit-code) "")
                    ((= 0 (ogent-streaming-drawer-char-count drawer))
                     (format "Exit code: %s" exit-code))
                    (t (format "\nExit code: %s" exit-code))))
             (goto-char result-end)
             (if (bolp)
                 (delete-char 1)      ; the output ended its own last line
               (ogent-ui--streaming-drawer-escape
                (line-beginning-position) (point)))
             (goto-char result-end)
             (when (re-search-forward "^:END:$" nil t)
               (add-text-properties
                drawer-start (point)
                (list 'ogent-tool-id (ogent-streaming-drawer-id drawer)
                      'ogent-tool-name
                      (intern (ogent-streaming-drawer-name drawer))
                      'ogent-tool-status status
                      'ogent-tool-args (ogent-streaming-drawer-args drawer)))
               (ogent-ui--fold-tool-drawer-region drawer-start (point))))))))))

(defun ogent-ui--streaming-drawer-cleanup (drawer)
  "Clean up markers from DRAWER."
  (unless (ogent-streaming-drawer-record drawer)
    (set-marker (ogent-streaming-drawer-drawer-start drawer) nil)
    (set-marker (ogent-streaming-drawer-result-start drawer) nil)
    (set-marker (ogent-streaming-drawer-result-end drawer) nil)
    (set-marker (ogent-streaming-drawer-status-marker drawer) nil)))

(defun ogent-tool-at-point ()
  "Return tool info plist if point is within a tool drawer, nil otherwise.
The plist contains :id, :name, :status, :args, and :result."
  (when-let* ((tool-id (get-text-property (point) 'ogent-tool-id)))
    (list :id tool-id
          :name (get-text-property (point) 'ogent-tool-name)
          :status (get-text-property (point) 'ogent-tool-status)
          :args (get-text-property (point) 'ogent-tool-args)
          :result (get-text-property (point) 'ogent-tool-result))))

(defun ogent-tool-rerun ()
  "Re-execute the tool at point with its current arguments.
Propose file edits for review after the drawer, keeping its prior result."
  (interactive)
  (let ((tool-info (ogent-tool-at-point)))
    (unless tool-info
      (user-error "No tool at point"))
    (let* ((name (ogent-tool--name-string (plist-get tool-info :name)))
           (args (ogent-tool--parse-args-at-point))
           (args (or args (plist-get tool-info :args))))
      (if (ogent-ui--is-edit-tool-p name)
          (save-excursion
            (beginning-of-line)
            (unless (and (re-search-forward "^:END:$" nil t)
                         (equal (get-text-property (match-beginning 0) 'ogent-tool-id)
                                (plist-get tool-info :id)))
              (user-error "Cannot locate the end of this tool drawer"))
            (forward-line 1)
            (atomic-change-group
              (unless (bolp) (insert "\n"))
              (let ((result (ogent-tool-execution-call name args nil t)))
                (unless (equal (plist-get result :status) "proposed")
                  (user-error "%s" (plist-get (plist-get result :error) :message))))))
        (message "Re-running %s..." name)
        (let* ((result (ogent-tool-execution-call name args nil t t))
               (failure (plist-get result :error)))
          ;; Only replace a previous run when the new call actually ran.
          (cond
           ((equal (plist-get result :status) "ok")
            (ogent-tool--replace-result-at-point
             (plist-get (plist-get result :data) :value) args 'success))
           ((equal (plist-get failure :code) "execution_failed")
            (ogent-tool--replace-result-at-point
             (plist-get failure :message) args 'error))
           (t (user-error "%s" (plist-get failure :message))))
          (message "Re-ran %s" name))))))

(defun ogent-tool--parse-args-at-point ()
  "Parse the argument block in the current tool drawer.
Return the parsed plist, or nil if parsing fails."
  (save-excursion
    ;; Include this drawer when point is on its opening line.
    (end-of-line)
    (when (re-search-backward "^:TOOL:$" nil t)
      ;; Find args block
      (when (re-search-forward "^#\\+begin_src.*:args" nil t)
        (forward-line 1)
        (let ((args-start (point)))
          (when (re-search-forward "^#\\+end_src" nil t)
            (forward-line 0)
            (condition-case nil
                (read (ogent-ui--unescape-drawer-text
                       (buffer-substring-no-properties args-start (point))))
              (error nil))))))))

(defun ogent-tool--replace-result-at-point (new-result args status)
  "Show NEW-RESULT for ARGS and STATUS in the current tool drawer."
  (save-excursion
    (end-of-line)
    (when (re-search-backward "^:TOOL:$" nil t)
      (let ((drawer-start (point))
            (id (get-text-property (point) 'ogent-tool-id))
            (name (get-text-property (point) 'ogent-tool-name)))
        ;; The status icon ends the header.
        (forward-line 1)
        (goto-char (line-end-position))
        (when (looking-back "[○◐✓✗]" (1- (point)))
          (replace-match (ogent-ui--tool-status-icon status)))
        ;; Find and replace result block content
        (when (re-search-forward "^#\\+begin_src.*:result" nil t)
          (forward-line 1)
          (let ((result-start (point)))
            (when (re-search-forward "^#\\+end_src" nil t)
              (forward-line 0)
              (delete-region result-start (point))
              (goto-char result-start)
              (insert (ogent-ui--escape-drawer-text
                       (if (stringp new-result)
                           new-result
                         (pp-to-string new-result))))
              (unless (bolp)
                (insert "\n")))))
        ;; The new text belongs to the tool call as well.
        (when (re-search-forward "^:END:\n?" nil t)
          (add-text-properties drawer-start (point)
                               (list 'ogent-tool-id id
                                     'ogent-tool-name name
                                     'ogent-tool-status status
                                     'ogent-tool-args args
                                     'ogent-tool-result new-result)))))))

(defcustom ogent-ui-edit-preview-style 'diff-block
  "How to display edit tool previews.
When set to `diff-block', show unified diffs in the companion buffer.
When set to `inline-diff', display inline diff previews in the source buffer."
  :type '(choice (const :tag "Unified diff block" diff-block)
                 (const :tag "Inline diff preview" inline-diff))
  :group 'ogent)

(defun ogent-ui--inline-diff-available-p ()
  "Return non-nil if inline diff preview is available."
  (and (require 'inline-diff nil 'noerror)
       (fboundp 'inline-diff-preview)))

(defun ogent-ui--tool-edit-occurrences (buffer old-string)
  "Return list of (START . END) occurrences of OLD-STRING in BUFFER."
  (when (string-empty-p old-string)
    (error "Old string is empty; cannot build inline diff edits"))
  (let (positions)
    (with-current-buffer buffer
      (let ((case-fold-search nil))
        (save-excursion
          (goto-char (point-min))
          (while (search-forward old-string nil t)
            (push (cons (match-beginning 0) (match-end 0)) positions)))))
    (nreverse positions)))

(defun ogent-ui--tool-edits-for-inline-diff (tool-name tool-args buffer)
  "Return list of `ogent-edit' structs for TOOL-NAME/TOOL-ARGS in BUFFER."
  (require 'ogent-edit-format)
  (when-let* ((spec (or (ogent-tool-spec-get (ogent-tool--name-symbol tool-name))
                        (seq-find (lambda (entry)
                                    (equal tool-name (symbol-name (plist-get entry :name))))
                                  ogent-tools-default-registry))))
    (let ((values (ogent-tool-contract-values spec tool-args)))
      (setq tool-args
            (cl-loop for arg in (plist-get spec :args) for value in values
                     append (list (intern (concat ":" (plist-get arg :name))) value)))))
  (let ((file-path (or (plist-get tool-args :file-path)
                       (plist-get tool-args :file_path))))
    (pcase tool-name
      ("write-file"
       (let ((content (plist-get tool-args :content)))
         (unless content
           (error "No content in tool args"))
         (with-current-buffer buffer
           (list (make-ogent-edit
                  :id (ogent-edit--generate-id)
                  :old-text (buffer-substring-no-properties (point-min) (point-max))
                  :new-text content
                  :source-buffer buffer
                  :source-file file-path
                  :start-pos (point-min)
                  :end-pos (point-max)
                  :status 'pending
                  :timestamp (current-time))))))
      ("edit-file"
       (let* ((old-string (or (plist-get tool-args :old-string)
                              (plist-get tool-args :old_string)))
              (new-string (or (plist-get tool-args :new-string)
                              (plist-get tool-args :new_string)))
              (replace-all (or (plist-get tool-args :replace-all)
                               (plist-get tool-args :replace_all)))
              (replace-all (ogent-tools--edit-validate
                            old-string new-string replace-all))
              (positions (ogent-ui--tool-edit-occurrences buffer old-string)))
         (unless old-string
           (error "No old-string in tool args"))
         (unless new-string
           (error "No new-string in tool args"))
         (unless positions
           (error "Old string not found in buffer for %s" file-path))
         (ogent-tools--edit-check-count
          (ogent-tools--edit-count
           old-string
           (with-current-buffer buffer
             (save-restriction (widen) (buffer-string)))
           replace-all)
          replace-all file-path)
         (let* ((targets (if replace-all positions (list (car positions)))))
           (with-current-buffer buffer
             (mapcar (lambda (pos)
                       (let ((old-text (buffer-substring-no-properties (car pos) (cdr pos))))
                         (make-ogent-edit
                          :id (ogent-edit--generate-id)
                          :old-text old-text
                          :new-text new-string
                          :source-buffer buffer
                          :source-file file-path
                          :start-pos (car pos)
                          :end-pos (cdr pos)
                          :status 'pending
                          :timestamp (current-time))))
                     targets)))))
      (_ (error "Unknown edit tool: %s" tool-name)))))

(defvar ogent-ui--pending-diffs (make-hash-table :test 'equal)
  "Hash table mapping diff-id to pending diff info plists.
Each entry contains: :id, :file-path, :diff-text, :tool-name,
:file-state, :tool-args, :buffer, :marker, :status.")

(defvar ogent-ui--diff-seq 0
  "Sequence number for generating unique diff IDs.")

(defface ogent-diff-header
  '((t :inherit diff-header))
  "Face for diff block headers."
  :group 'ogent-mode)

(defface ogent-diff-added
  '((t :inherit diff-added))
  "Face for added lines in diff blocks."
  :group 'ogent-mode)

(defface ogent-diff-removed
  '((t :inherit diff-removed))
  "Face for removed lines in diff blocks."
  :group 'ogent-mode)

(defface ogent-diff-pending
  '((((class color) (background light)) :foreground "DarkOrange")
    (((class color) (background dark)) :foreground "Orange"))
  "Face for pending diff status."
  :group 'ogent-mode)

(defface ogent-diff-applied
  '((((class color) (background light)) :foreground "DarkGreen")
    (((class color) (background dark)) :foreground "LightGreen"))
  "Face for applied diff status."
  :group 'ogent-mode)

(defface ogent-diff-rejected
  '((((class color) (background light)) :foreground "DarkRed")
    (((class color) (background dark)) :foreground "IndianRed"))
  "Face for rejected diff status."
  :group 'ogent-mode)

(defun ogent-ui--next-diff-id ()
  "Generate a unique diff ID."
  (cl-incf ogent-ui--diff-seq)
  (format "ogent-diff-%d" ogent-ui--diff-seq))

(defun ogent-ui--generate-diff (file-path new-content &optional old-string new-string replace-all)
  "Generate a unified diff for a file change.
If OLD-STRING and NEW-STRING are provided, it's an edit operation.
Otherwise, compare FILE-PATH to NEW-CONTENT.  REPLACE-ALL permits repeated
edit matches; otherwise OLD-STRING must occur exactly once."
  (when old-string
    (setq replace-all (ogent-tools--edit-validate old-string new-string replace-all)))
  (let* ((case-fold-search nil)
         (file-exists (file-exists-p file-path))
         (old-content (if old-string
                          ;; For edit: get current file content
                          (with-temp-buffer
                            (when file-exists
                              (insert-file-contents file-path))
                            (buffer-string))
                        ;; For write: compare against existing
                        (if file-exists
                            (with-temp-buffer
                              (insert-file-contents file-path)
                              (buffer-string))
                          "")))
         (computed-new (if old-string
                           ;; For edit: apply the replacement
                           (progn
                             (ogent-tools--edit-check-count
                              (ogent-tools--edit-count
                               old-string old-content replace-all)
                              replace-all file-path)
                             (replace-regexp-in-string
                              (regexp-quote old-string) new-string old-content t t))
                         ;; For write: use new-content directly
                         new-content)))
    (with-temp-buffer
      (let ((old-file (make-temp-file "ogent-diff-old"))
            (new-file (make-temp-file "ogent-diff-new"))
            ;; Show bytes that are not text instead of asking about them.
            (coding-system-for-write 'utf-8-unix)
            (coding-system-for-read 'utf-8-unix))
        (unwind-protect
            (progn
              (with-temp-file old-file
                (insert old-content))
              (with-temp-file new-file
                (insert computed-new))
              (let ((status
                     (call-process "diff" nil '(t nil) nil "-a" "-u"
                                   "-L" (if file-exists file-path "/dev/null")
                                   "-L" file-path "--" old-file new-file)))
                (pcase status
                  (0 "(no changes)")
                  (1 (when (zerop (buffer-size))
                       (user-error "Diff produced no preview for %s" file-path))
                     (buffer-string))
                  (_ (user-error "Diff failed for %s (status %s)"
                                 file-path status)))))
          (delete-file old-file)
          (delete-file new-file))))))

(defvar ogent-diff-mode-map
  (let ((map (make-sparse-keymap)))
    (define-key map (kbd "a") #'ogent-diff-accept)
    (define-key map (kbd "r") #'ogent-diff-reject)
    (define-key map (kbd "RET") #'ogent-diff-accept)
    map)
  "Keymap for ogent diff blocks.")

(defun ogent-ui--fontify-diff (diff-text)
  "Add faces to DIFF-TEXT for syntax highlighting."
  (with-temp-buffer
    (insert diff-text)
    (goto-char (point-min))
    (while (not (eobp))
      (let ((line-start (point))
            (line-end (line-end-position)))
        (cond
         ((looking-at "^@@")
          (add-face-text-property line-start line-end 'ogent-diff-header))
         ((looking-at "^\\+")
          (add-face-text-property line-start line-end 'ogent-diff-added))
         ((looking-at "^-")
          (add-face-text-property line-start line-end 'ogent-diff-removed))
         ((looking-at "^\\(---\\|+++\\)")
          (add-face-text-property line-start line-end 'ogent-diff-header)))
        (forward-line 1)))
    (buffer-string)))

(defun ogent-ui--insert-diff-block (diff-id file-path diff-text status)
  "Insert a diff block with DIFF-ID for FILE-PATH.
DIFF-TEXT is the unified diff content.  STATUS is pending/applied/rejected.
Return a marker that stays at the block as text around it changes."
  (let ((marker (point-marker))
        (status-face (pcase status
                       ('pending 'ogent-diff-pending)
                       ('applied 'ogent-diff-applied)
                       ('rejected 'ogent-diff-rejected)
                       (_ 'default)))
        (status-text (pcase status
                       ('pending "[PENDING - Press 'a' to accept, 'r' to reject]")
                       ('applied "[APPLIED]")
                       ('rejected "[REJECTED]")
                       ('error "[ERROR - Press 'a' to retry, 'r' to reject]")
                       (_ "[UNKNOWN]"))))
    (insert (format "#+begin_diff %s\n" diff-id))
    (insert (format "File: %s\n" file-path))
    (insert "Status: ")
    (let ((status-start (point)))
      (insert status-text)
      (add-face-text-property status-start (point) status-face))
    (insert "\n")
    (insert (ogent-ui--fontify-diff diff-text))
    (unless (bolp) (insert "\n"))
    (insert "#+end_diff\n")
    ;; Add text properties for navigation and keybindings
    (save-excursion
      (goto-char marker)
      (let ((end (point)))
        (search-forward "#+end_diff")
        (setq end (point))
        (put-text-property marker end 'ogent-diff-id diff-id)
        (put-text-property marker end 'keymap ogent-diff-mode-map)))
    (set-marker-insertion-type marker t)
    marker))

(defun ogent-ui--update-diff-status (diff-id new-status)
  "Update the status of diff DIFF-ID to NEW-STATUS in the buffer."
  (let ((diff-info (gethash diff-id ogent-ui--pending-diffs)))
    (when diff-info
      (let ((buffer (plist-get diff-info :buffer))
            (marker (plist-get diff-info :marker)))
        (when (and (buffer-live-p buffer) (markerp marker)
                   (eq (marker-buffer marker) buffer))
          (with-current-buffer buffer
            (org-with-wide-buffer
             (goto-char marker)
             (when (and (equal (ogent-ui--diff-at-point) diff-id)
                        (zerop (forward-line 2))
                        (looking-at "^Status: \\[.*\\]"))
               (let* ((start (match-beginning 0))
                      (end (match-end 0))
                      (status-face (pcase new-status
                                     ('applied 'ogent-diff-applied)
                                     ('rejected 'ogent-diff-rejected)
                                     ('error 'error)
                                     (_ 'ogent-diff-pending)))
                      (status-text (pcase new-status
                                     ('applied "Status: [APPLIED]")
                                     ('rejected "Status: [REJECTED]")
                                     ('error
                                      (format "Status: [ERROR - %s]"
                                              (plist-get diff-info :reason)))
                                     (_ "Status: [PENDING]"))))
                 (delete-region start end)
                 (insert status-text)
                 (add-text-properties
                  start (point) (list 'ogent-diff-id diff-id 'keymap ogent-diff-mode-map))
                 (add-face-text-property start (point) status-face))))))))))

(defun ogent-ui--diff-at-point ()
  "Return the diff-id at point, or nil."
  (get-text-property (point) 'ogent-diff-id))

(defun ogent-ui--execute-reviewed-edit (proposal)
  "Execute PROPOSAL only while its reviewed file state still matches."
  (let ((path (plist-get proposal :file-path))
        (state (plist-get proposal :file-state)))
    (unless state
      (user-error "Missing file snapshot; review the edit again"))
    (ogent-tools-check-file-state path state)
    (let ((ogent-tools--reviewed-state (cons path state))
          (ogent-tool-execution-start-function (plist-get proposal :on-execution)))
      (ogent-ui--execute-tool (plist-get proposal :tool-name)
                              (plist-get proposal :tool-args)))))

(defun ogent-ui--apply-diff (diff-id diff-info)
  "Execute DIFF-INFO for DIFF-ID and return non-nil only on success."
  (ogent-ui--record-diff-result
   diff-id diff-info
   (condition-case err
       (ogent-ui--execute-reviewed-edit diff-info)
     (error (concat "Tool error: " (error-message-string err))))))

(defun ogent-ui--record-diff-result (diff-id diff-info result)
  "Record RESULT for DIFF-ID in DIFF-INFO and its review block."
  (let* ((status (if (eq (ogent-ui--tool-result-status result) 'error) 'error 'applied))
         (line (car (split-string (format "%s" result) "\n")))
         (summary (truncate-string-to-width
                   (string-remove-prefix "Tool error: " line) 60 nil nil "...")))
    (plist-put diff-info :status status)
    (plist-put diff-info :result result)
    (plist-put diff-info :reason (and (eq status 'error) summary))
    (puthash diff-id diff-info ogent-ui--pending-diffs)
    (ogent-ui--update-diff-status diff-id status)
    (message "%s: %s: %s" (plist-get diff-info :file-path)
             (if (eq status 'applied) "Applied" "Edit failed") summary)
    (eq status 'applied)))

(defun ogent-diff-accept ()
  "Accept and apply the diff at point."
  (interactive)
  (if-let* ((diff-id (ogent-ui--diff-at-point)))
      (if-let* ((diff-info (gethash diff-id ogent-ui--pending-diffs))
                ((memq (plist-get diff-info :status) '(pending error))))
          (ogent-ui--apply-diff diff-id diff-info)
        (message "Diff already processed"))
    (message "No diff at point")))

(defun ogent-diff-reject ()
  "Reject the diff at point."
  (interactive)
  (if-let* ((diff-id (ogent-ui--diff-at-point)))
      (if-let* ((diff-info (gethash diff-id ogent-ui--pending-diffs))
                ((memq (plist-get diff-info :status) '(pending error))))
          (progn
            (plist-put diff-info :status 'rejected)
            (puthash diff-id diff-info ogent-ui--pending-diffs)
            (ogent-ui--update-diff-status diff-id 'rejected)
            (message "Rejected diff for %s" (plist-get diff-info :file-path)))
        (message "Diff already processed"))
    (message "No diff at point")))

(defun ogent-ui--is-edit-tool-p (tool-name)
  "Return non-nil if TOOL-NAME is a file editing tool."
  (member tool-name '("write-file" "edit-file")))

(defun ogent-ui--edit-proposal (tool-name tool-args)
  "Freeze TOOL-NAME and TOOL-ARGS with an absolute path and file snapshot."
  (let* ((spec (or (ogent-tool-spec-get tool-name)
                   (seq-find (lambda (entry)
                               (equal tool-name (symbol-name (plist-get entry :name))))
                             ogent-tools-default-registry)))
         (values (ogent-tool-execution-copy-data
                  (ogent-tool-contract-values spec tool-args)))
         (path (ogent-tools--resolve-path (car values))))
    (setcar values path)
    (list :id (ogent-ui--next-diff-id)
          :on-execution ogent-tool-execution-start-function
          :file-path path
          :file-state (ogent-tools-file-state path)
          :tool-name tool-name
          :tool-args (cl-loop for arg in (plist-get spec :args) for value in values
                              append (list (intern (concat ":" (plist-get arg :name))) value)))))

(defun ogent-ui--show-diff-for-tool (tool-name tool-args)
  "Show a diff preview for TOOL-NAME with TOOL-ARGS.
Return the diff ID if a diff was created, nil otherwise."
  (if (and (eq ogent-ui-edit-preview-style 'inline-diff)
           (ogent-ui--inline-diff-available-p))
      (ogent-ui--show-inline-diff-for-tool tool-name tool-args)
    (when (eq ogent-ui-edit-preview-style 'inline-diff)
      (message "Inline diff not available; falling back to diff block preview."))
    (let* ((proposal (ogent-ui--edit-proposal tool-name tool-args))
           (diff-id (plist-get proposal :id))
           (file-path (plist-get proposal :file-path))
           (args (plist-get proposal :tool-args))
           (diff-text
            (pcase tool-name
              ("write-file" (ogent-ui--generate-diff file-path (plist-get args :content)))
              ("edit-file"
               (ogent-ui--generate-diff file-path nil (plist-get args :old_string)
                                        (plist-get args :new_string)
                                        (plist-get args :replace_all)))
              (_ (error "Unknown edit tool: %s" tool-name)))))
      (ogent-tools-check-file-state file-path (plist-get proposal :file-state))
      (let ((marker (ogent-ui--insert-diff-block diff-id file-path diff-text 'pending)))
        (puthash diff-id
                 (append proposal (list :diff-text diff-text :buffer (current-buffer)
                                        :marker marker :status 'pending))
                 ogent-ui--pending-diffs)
        diff-id))))

(defun ogent-ui--accept-inline-edit (proposal)
  "Apply PROPOSAL to its reviewed file and refresh the visiting buffer."
  (unless (equal buffer-file-name (plist-get proposal :file-path))
    (user-error "The buffer no longer visits the reviewed file"))
  (let ((result (ogent-ui--execute-reviewed-edit proposal)))
    (when (eq (ogent-ui--tool-result-status result) 'error)
      (user-error "%s" result)))
  (unless (buffer-modified-p)
    (revert-buffer t t t)))

(defun ogent-ui--show-inline-diff-for-tool (tool-name tool-args)
  "Show an inline diff preview for TOOL-NAME with TOOL-ARGS.
Leave the source text untouched until the reviewed tool runs on acceptance."
  (unless (ogent-ui--inline-diff-available-p)
    (error "Inline-diff not available"))
  (let* ((proposal (ogent-ui--edit-proposal tool-name tool-args))
         (file-path (plist-get proposal :file-path))
         (args (plist-get proposal :tool-args))
         (buffer (find-file-noselect file-path)))
    (with-current-buffer buffer
      (when (buffer-narrowed-p)
        (user-error "Widen %s before reviewing file changes" (buffer-name)))
      (let ((edits (ogent-ui--tool-edits-for-inline-diff tool-name args buffer)))
        (ogent-tools-check-file-state file-path (plist-get proposal :file-state))
        (inline-diff-preview
         (mapcar (lambda (edit)
                   (list (ogent-edit-start-pos edit) (ogent-edit-end-pos edit)
                         (ogent-edit-new-text edit)))
                 edits)
         (lambda () (ogent-ui--accept-inline-edit proposal)))
        (goto-char (ogent-edit-start-pos (car edits)))))
    (display-buffer buffer)
    (ogent-ui--insert-tool-block
     tool-name tool-args
     (format "Review %s.  Use C-c C-c to apply to disk or C-c C-k to reject." file-path))
    (plist-get proposal :id)))

(defun ogent-ui-pending-diffs ()
  "Return a list of all pending diff info plists."
  (let (diffs)
    (maphash (lambda (_id info)
               (when (memq (plist-get info :status) '(pending error))
                 (push info diffs)))
             ogent-ui--pending-diffs)
    (nreverse diffs)))

(defun ogent-ui--preflight-diff (id info targets)
  "Check the reviewed proposal INFO for ID and reserve its path in TARGETS."
  (let* ((path (plist-get info :file-path))
         (name (plist-get info :tool-name))
         (spec (and (ogent-ui--is-edit-tool-p name) (ogent-tool-spec-get name)))
         (args (plist-get info :tool-args))
         (state (plist-get info :file-state)))
    (unless (and (equal id (plist-get info :id)) spec
                 (functionp (plist-get spec :function))
                 (stringp path) (file-name-absolute-p path)
                 (equal path (car (ogent-tool-contract-values spec args))))
      (user-error "Invalid edit proposal"))
    (when (equal name "edit-file")
      (ogent-tools--edit-validate (plist-get args :old_string)
                                  (plist-get args :new_string)
                                  (plist-get args :replace_all)))
    (unless state (user-error "Missing file snapshot"))
    (ogent-tools-check-file-state path state)
    (let ((target (file-truename path)))
      (when (gethash target targets)
        (user-error "Multiple proposals for the same file"))
      (puthash target t targets))))

(defun ogent-accept-all-diffs ()
  "Preflight all live review blocks in this buffer before applying any diff."
  (interactive)
  (let ((targets (make-hash-table :test 'equal))
        batch failures outcomes)
    (maphash
     (lambda (id info)
       (when (and (memq (plist-get info :status) '(pending error))
                  (eq (plist-get info :buffer) (current-buffer)))
         (let ((marker (plist-get info :marker)))
           (cond
            ((not (and (markerp marker) (eq (marker-buffer marker) (current-buffer))))
             (push (cons id info) batch)
             (push (cons id "Missing review marker") failures))
            ;; Deleted blocks and blocks outside the restriction are out of scope.
            ((and (<= (point-min) marker) (< marker (point-max))
                  (equal (get-text-property marker 'ogent-diff-id) id))
             (push (cons id info) batch)
             (condition-case err
                 (ogent-ui--preflight-diff id info targets)
               (error (push (cons id (error-message-string err)) failures))))))))
     ogent-ui--pending-diffs)
    (pcase-dolist (`(,id . ,info) (nreverse batch))
      (let ((reason (cdr (assoc id failures))))
        (cond
         (reason (ogent-ui--record-diff-result id info (concat "Tool error: " reason)))
         ((null failures) (ogent-ui--apply-diff id info)))
        (push (format "%s: %s" (plist-get info :file-path)
                      (cond (reason reason)
                            (failures "skipped")
                            ((eq (plist-get info :status) 'applied) "applied")
                            (t (plist-get info :reason))))
              outcomes)))
    (message "%s" (if outcomes (string-join (nreverse outcomes) "
")
                    "No pending diffs"))))

(defun ogent-reject-all-diffs ()
  "Reject all pending diffs in the current buffer."
  (interactive)
  (let ((count 0))
    (maphash (lambda (diff-id info)
               (when (and (memq (plist-get info :status) '(pending error))
                          (eq (plist-get info :buffer) (current-buffer)))
                 (plist-put info :status 'rejected)
                 (puthash diff-id info ogent-ui--pending-diffs)
                 (ogent-ui--update-diff-status diff-id 'rejected)
                 (cl-incf count)))
             ogent-ui--pending-diffs)
    (message "Rejected %d diff(s)" count)))

(provide 'ogent-ui-toolcalls)
;;; ogent-ui-toolcalls.el ends here
