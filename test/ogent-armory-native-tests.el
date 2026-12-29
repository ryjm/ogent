;;; ogent-armory-native-tests.el --- Tests for the native gptel Armory runner -*- lexical-binding: t; -*-

;;; Commentary:
;; Tests for running Armory agents in-process through a gptel tool-use
;; loop.  All gptel traffic is stubbed via `cl-letf'; the conversation
;; lifecycle helpers are stubbed so no files are created.

;;; Code:

(require 'cl-lib)
(require 'ogent-test-helper)
(require 'ogent-armory-adapter)
(require 'ogent-armory-conversations)
(require 'ogent-armory-runner)
(require 'ogent-armory-native)
(require 'ogent-ledger)
;; Load analytics up front: the runner soft-requires it at record
;; time, and a require AFTER cl-letf installs a stub would clobber it.
(require 'ogent-analytics)
(defvar gptel-model)

(defvar ogent-armory-native-test--results nil
  "Tool results delivered to the simulated gptel FSM.")

(defvar ogent-armory-native-test--requests nil
  "Captured gptel request plists, oldest first.")

(defvar ogent-armory-native-test--finalized nil
  "Plist captured from the stubbed finalize path.")

(defvar ogent-armory-native-test--created nil
  "Non-nil once the stubbed conversation creation ran.")

(defvar ogent-armory-native-test--tool-log nil
  "Arguments the stub echo tool was invoked with, newest first.")

(defun ogent-armory-native-test--echo-tool (text)
  "Echo TEXT back, recording the invocation."
  (push text ogent-armory-native-test--tool-log)
  (format "echo: %s" text))

(defun ogent-armory-native-test--plan (&rest overrides)
  "Return a synthetic gptel-native plan with OVERRIDES prepended."
  (append overrides
          (list :adapter (ogent-armory-adapter-get "gptel-native")
                :adapter-id "gptel-native"
                :provider 'gptel
                :program nil
                :args nil
                :prompt "Do the task."
                :root temporary-file-directory
                :workspace temporary-file-directory
                :agent '(:slug "native-agent" :name "Native Agent")
                :job nil
                :conversation-id "native-test-conv"
                :model nil
                :runtime-mode 'native)))

(defun ogent-armory-native-test--tool-call (name args)
  "Return a canned gptel tool-call response for NAME with ARGS."
  (cons 'tool-call (list (list :name name :args args))))

(defmacro ogent-armory-native-test--with-stubs (rounds &rest body)
  "Run BODY with gptel and the conversation lifecycle stubbed.
ROUNDS evaluates to the canned callback invocations per request: a
list whose Nth element is a list of (RESPONSE . INFO) conses replayed
into the Nth request's callback, or a function of the request index
returning such a list.  Captures land in
`ogent-armory-native-test--requests' and
`ogent-armory-native-test--finalized'."
  (declare (indent 1) (debug t))
  `(let ((ogent-armory-native-test--requests nil)
         (ogent-armory-native-test--finalized nil)
         (ogent-armory-native-test--created nil)
         (ogent-armory-native-test--tool-log nil)
         (ogent-armory-runner-ensure-beads-redirect nil)
         (rounds ,rounds)
         (index -1)
         (stopped nil)
         (ogent-armory-native-test--results nil))
     (cl-letf (((symbol-function 'gptel-tool-name)
                (lambda (tool) (symbol-name (plist-get tool :name))))
               ((symbol-function 'gptel-tool-args)
                (lambda (tool) (plist-get tool :args)))
               ((symbol-function 'gptel-tool-function)
                (lambda (tool) (plist-get tool :function)))
               ((symbol-function 'gptel-tool-async)
                (lambda (tool) (plist-get tool :async)))
               ((symbol-function 'gptel--fsm-transition)
                (lambda (&rest _) (setq stopped t)))
               ((symbol-function 'gptel-request)
                (lambda (prompt &rest args)
                  (push (list :prompt prompt :model gptel-model :args args)
                        ogent-armory-native-test--requests)
                  (let ((callback (plist-get args :callback)))
                    (cl-labels
			((round ()
			   (setq index (1+ index))
                           (dolist (invocation (if (functionp rounds)
						   (funcall rounds index)
						 (nth index rounds)))
                             (let ((response (car invocation)))
                               (if (eq (car-safe response) 'tool-call)
                                   (dolist (call (cdr response))
                                     (let* ((name (plist-get call :name))
                                            (spec (ogent-tool-spec-get (intern name)))
                                            (tool (append
                                                   (list :function
							 (if spec
                                                             (ogent-tool-execution-wrapper spec)
                                                           (lambda (&rest _)
                                                             (concat "Unknown tool: " name))))
                                                   spec)))
                                       (funcall callback
						(list 'tool-call
                                                      (list tool (plist-get call :args)
                                                            (lambda (result)
                                                              (push result ogent-armory-native-test--results)
                                                              (funcall callback
                                                                       (list 'tool-result (list tool (plist-get call :args) result))
                                                                       nil)
                                                              (unless stopped (round)))))
						nil)))
				 (funcall callback response (cdr invocation)))))))
                      (round)))
                  'stub-handle))
               ((symbol-function 'ogent-armory-runner--create-conversation)
                (lambda (_plan _started)
                  (setq ogent-armory-native-test--created t)
                  "stub-conversation.org"))
               ((symbol-function 'ogent-armory-runner--finalize-conversation)
                (lambda (_plan output error-output exit-status)
                  (setq ogent-armory-native-test--finalized
                        (list :output output
                              :error error-output
                              :exit exit-status))
                  "stub-conversation.org"))
               ((symbol-function 'ogent-armory-runner--capture-actions)
                (lambda (&rest _) nil))
               ((symbol-function 'ogent-tool--prompt-approval)
                (lambda (name _args)
                  (error "Unexpected approval prompt for %s" name))))
       ,@body)))

(defmacro ogent-armory-native-test--with-echo-registry (&rest body)
  "Run BODY with a stub echo tool registry and quiet approval policy."
  (declare (indent 0) (debug t))
  `(let ((ogent-tool-registry
          '((:name echo
                   :function ogent-armory-native-test--echo-tool
                   :description "Echo test tool."
                   :args ((:name "text" :type "string"
                                 :description "Text to echo"))
                   :category "test"
                   :effects ((:kind read :target file :scope workspace
                                    :risk low)))))
         (ogent-tool-allow-list nil)
         (ogent-tool-require-approval t)
         (ogent-tool--denied-tools nil))
     ,@body))

;;; Adapter registration

(ert-deftest ogent-armory-native-adapter-registered ()
  "The gptel-native adapter is registered with honest capabilities."
  (let ((adapter (ogent-armory-adapter-get "gptel-native")))
    (should adapter)
    (should (equal (plist-get adapter :adapter-type) "gptel_native"))
    (should (equal (plist-get adapter :runtime-modes) '(native)))
    ;; Resume is honestly supported: native resume reloads stored turns
    ;; (see ogent-armory-native-resume-capability-matches-behavior).
    (should (plist-get adapter :supports-session-resume))
    (should-not (plist-get adapter :unsupported-reason))
    (should-not (ogent-armory-adapter-executable adapter))
    (should (eq (ogent-armory-adapter-get "gptel") adapter))
    (should (eq (ogent-armory-adapter-get "gptel_native") adapter))))

(ert-deftest ogent-armory-native-adapter-invocation-has-no-program ()
  "The gptel-native invocation is an in-process stub without a program."
  (let* ((adapter (ogent-armory-adapter-get "gptel-native"))
         (invocation (ogent-armory-adapter-build-invocation
                      adapter '(:prompt "hi" :runtime-mode native))))
    (should-not (plist-get invocation :program))
    (should-not (plist-get invocation :args))
    (should-not (plist-get invocation :stdin))
    (should (eq (plist-get invocation :runtime-mode) 'native))))

(ert-deftest ogent-armory-native-adapter-environment-tolerates-no-program ()
  "Environment probing works for the executable-less native adapter."
  (let ((status (ogent-armory-adapter-test-environment
                 (ogent-armory-adapter-get "gptel-native"))))
    (should (equal (plist-get status :status) "missing"))
    (should-not (plist-get status :available))))

;;; Native loop

(ert-deftest ogent-armory-native-single-shot-finalizes-with-text ()
  "A response without tool calls finalizes the run with that text."
  (ogent-armory-native-test--with-stubs '((("Final answer." . nil)))
    (let ((state (ogent-armory-native-start
                  (ogent-armory-native-test--plan))))
      (should (plist-get state :finished))
      (should ogent-armory-native-test--created)
      (should (= 1 (length ogent-armory-native-test--requests)))
      ;; A single-turn conversation is sent as a bare prompt string.
      (should (equal (plist-get (car ogent-armory-native-test--requests)
                                :prompt)
                     "Do the task."))
      (should (equal (plist-get ogent-armory-native-test--finalized :exit) 0))
      (should (equal (plist-get ogent-armory-native-test--finalized :output)
                     "Final answer.")))))

(ert-deftest ogent-armory-native-tool-round-trip ()
  "A tool call executes through the registry and results feed back."
  (ogent-armory-native-test--with-echo-registry
    (ogent-armory-native-test--with-stubs
        (list (list (cons (ogent-armory-native-test--tool-call
                           "echo" '(:text "hi"))
                          nil))
              '(("All done." . nil)))
      (let ((state (ogent-armory-native-start
                    (ogent-armory-native-test--plan))))
        (should (plist-get state :finished))
        ;; The stub tool really ran, through the registry :function.
        (should (equal ogent-armory-native-test--tool-log '("hi")))
	(should (= 1 (length ogent-armory-native-test--requests)))
	(should (equal ogent-armory-native-test--results '("echo: hi")))
	;; Stored output carries the tool transcript then final text.
        (let ((output (plist-get ogent-armory-native-test--finalized
                                 :output)))
          (should (equal (plist-get ogent-armory-native-test--finalized
                                    :exit)
                         0))
          (should (string-match-p "\\[tool 1\\] echo" output))
          (should (string-match-p "=> echo: hi" output))
          (should (string-suffix-p "All done." output)))))))

(ert-deftest ogent-armory-native-round-text-precedes-tool-calls ()
  "Preserve model text accompanying a tool round in the transcript."
  (ogent-armory-native-test--with-echo-registry
    (ogent-armory-native-test--with-stubs
        (list (list (cons "Let me check." '(:tool-use t))
                    (cons (ogent-armory-native-test--tool-call
                           "echo" '(:text "hi"))
                          nil))
              '(("Done." . nil)))
      (ogent-armory-native-start (ogent-armory-native-test--plan))
      (should (= 1 (length ogent-armory-native-test--requests)))
      (let ((output (plist-get ogent-armory-native-test--finalized :output)))
        (should (string-match-p "Let me check\\." output))
        (should (string-suffix-p "Done." output))))))

(ert-deftest ogent-armory-native-deduplicates-pending-and-results ()
  "Start each native call once and count only new result rounds."
  (let* ((ogent-armory-native--runs (make-hash-table :test #'equal))
         (ogent-armory-native-max-iterations 4)
         (state (list :plan (list :conversation-file "run") :iteration 1))
         (callback (ogent-armory-native--callback state))
         (starts 0) completions finish
         (tool (list :name 'probe :async t
                     :function (lambda (done) (cl-incf starts) (setq finish done))))
         (pending (list 'tool-call
                        (list tool nil (lambda (value) (push value completions)))))
         (results (list 'tool-result (list tool nil "done"))))
    (puthash "run" state ogent-armory-native--runs)
    (ogent-armory-native-test--with-stubs nil
      (funcall callback pending nil)
      (funcall callback pending nil)
      (should (= starts 1))
      (funcall finish "done")
      (funcall callback pending nil)
      (should (equal completions '("done")))
      (should (= starts 1))
      (funcall callback results nil)
      (funcall callback (list 'tool-result (list tool nil "done")) nil)
      (should (= 2 (plist-get state :iteration)))
      (should (= 1 (length (plist-get state :transcript))))
      ;; The next round may legitimately repeat the exact same operation.
      (funcall callback (list 'tool-call (list tool nil #'ignore)) nil)
      (funcall finish "done")
      (funcall callback results nil)
      (should (= starts 2))
      (should (= 3 (plist-get state :iteration)))
      (let ((info '(:tool-use ((:id "next" :name "probe" :args nil)))))
        (funcall callback t info)
        (funcall callback pending nil)
        (should (= starts 3))
        (funcall callback (list 'tool-call (list tool nil #'ignore)) info)
        (should (= starts 3))
        (funcall finish "done")
        (funcall callback results info)
        (funcall callback '(tool-result (:id "next" :name "probe" :result "done")) nil))
      (should (= 4 (plist-get state :iteration)))
      (should (= 3 (length (plist-get state :transcript))))
      (should-not (plist-get state :finished)))))

(ert-deftest ogent-armory-native-counts-unannounced-idless-rounds ()
  "Stop at the cap after two identical result-only rounds."
  (dolist (metadata '(t nil))
    (let ((ogent-armory-native-max-iterations 2)
          (ogent-armory-native--runs (make-hash-table :test #'equal)))
      (ogent-armory-native-test--with-stubs nil
        (let* ((state (ogent-armory-native-start (ogent-armory-native-test--plan)))
               (callback (ogent-armory-native--callback state)))
          (dotimes (_ 2)
            (let ((batch (list 'tool-result (list '(:name probe) nil "done")))
                  (info (and metadata (list :tool-use (list (list :name "probe"))))))
              (funcall callback batch info)
              (funcall callback batch info)))
          (should (equal (mapcar (lambda (entry) (plist-get entry :iteration))
                                 (plist-get state :transcript))
                         '(2 1)))
          (should (plist-get state :finished))
          (should (string-match-p "iterations"
                                  (plist-get ogent-armory-native-test--finalized :error))))))))

(ert-deftest ogent-armory-native-iteration-cap-stops-tool-loop ()
  "A model that always calls tools stops at the iteration cap."
  (ogent-armory-native-test--with-echo-registry
    (ogent-armory-native-test--with-stubs
        (lambda (_index)
          (list (cons (ogent-armory-native-test--tool-call
                       "echo" '(:text "again"))
                      nil)))
      (let ((ogent-armory-native-max-iterations 3))
        (let ((state (ogent-armory-native-start
                      (ogent-armory-native-test--plan))))
          (should (plist-get state :finished))
          (should (= 1 (length ogent-armory-native-test--requests)))
          (should (= 3 (length ogent-armory-native-test--tool-log)))
          (should (equal (plist-get ogent-armory-native-test--finalized
                                    :exit)
                         1))
          (should (string-match-p
                   "iterations"
                   (plist-get ogent-armory-native-test--finalized
                              :error))))))))

(ert-deftest ogent-armory-native-denied-tool-is-not-executed ()
  "A tool the approval flow denies never runs; the denial feeds back."
  (ogent-armory-native-test--with-stubs
      (list (list (cons (ogent-armory-native-test--tool-call
                         "echo" '(:text "hi"))
                        nil))
            '(("Understood." . nil)))
    (let ((ogent-tool-registry
           '((:name echo
                    :function ogent-armory-native-test--echo-tool
                    :description "Echo test tool."
                    :args ((:name "text" :type "string"
                                  :description "Text to echo"))
                    :confirm t)))
          (ogent-tool-allow-list nil)
          (ogent-tool-require-approval t)
          (ogent-tool--denied-tools nil))
      (cl-letf (((symbol-function 'ogent-tool--prompt-approval)
                 (lambda (&rest _) 'deny)))
        (ogent-armory-native-start (ogent-armory-native-test--plan))
        (should-not ogent-armory-native-test--tool-log)
        (should (= 1 (length ogent-armory-native-test--requests)))
        (should (string-match-p
                 "denied by user"
                 (car ogent-armory-native-test--results)))))))

(ert-deftest ogent-armory-native-unknown-tool-reports-back ()
  "An unregistered tool feeds an error string back instead of crashing."
  (ogent-armory-native-test--with-stubs
      (list (list (cons (ogent-armory-native-test--tool-call
                         "no-such-tool" nil)
                        nil))
            '(("OK." . nil)))
    (let ((ogent-tool-registry nil))
      (ogent-armory-native-start (ogent-armory-native-test--plan))
      (should (= 1 (length ogent-armory-native-test--requests)))
      (should (string-match-p
               "Unknown tool: no-such-tool"
               (car ogent-armory-native-test--results))))))

(ert-deftest ogent-armory-native-nil-response-finalizes-failed ()
  "A nil gptel response finalizes the run as failed with the status."
  (ogent-armory-native-test--with-stubs
      '(((nil . (:status "401 unauthorized"))))
    (ogent-armory-native-start (ogent-armory-native-test--plan))
    (should (equal (plist-get ogent-armory-native-test--finalized :exit) 1))
    (should (string-match-p
             "401 unauthorized"
             (plist-get ogent-armory-native-test--finalized :error)))))

(ert-deftest ogent-armory-native-request-error-finalizes-failed ()
  "An error signaled while sending finalizes the run as failed."
  (ogent-armory-native-test--with-stubs nil
    (cl-letf (((symbol-function 'gptel-request)
               (lambda (&rest _) (error "backend exploded"))))
      (let ((state (ogent-armory-native-start
                    (ogent-armory-native-test--plan))))
        (should (plist-get state :finished))
        (should (equal (plist-get ogent-armory-native-test--finalized :exit)
                       1))
        (should (string-match-p
                 "backend exploded"
                 (plist-get ogent-armory-native-test--finalized :error)))))))

;;; Model selection

(ert-deftest ogent-armory-native-honors-plan-model ()
  "The plan's model designator resolves through the ogent registry."
  (let ((ogent-model-registry (cons '(:id "native-test-model" :backend nil)
                                    ogent-model-registry)))
    (ogent-armory-native-test--with-stubs '((("ok" . nil)))
      (ogent-armory-native-start
       (ogent-armory-native-test--plan :model "native-test-model"))
      (should (equal (plist-get (car ogent-armory-native-test--requests)
                                :model)
                     "native-test-model")))))

(ert-deftest ogent-armory-native-falls-back-to-default-model ()
  "Without a plan model the run uses the session default model."
  (let* ((ogent-model-registry (cons '(:id "native-default-model"
                                           :backend nil)
                                     ogent-model-registry))
         (ogent-default-model "native-default-model")
         (ogent-model-roles nil))
    (ogent-armory-native-test--with-stubs '((("ok" . nil)))
      (ogent-armory-native-start (ogent-armory-native-test--plan))
      (should (equal (plist-get (car ogent-armory-native-test--requests)
                                :model)
                     "native-default-model")))))

;;; Ledger and analytics

(defun ogent-armory-native-test--failing-tool (_text)
  "Signal an error like a broken tool implementation."
  (error "tool blew up"))

(ert-deftest ogent-armory-native-ledger-records-tool-events ()
  "Executed tools record ledger start and finish events with effects."
  (ogent-armory-native-test--with-echo-registry
    (ogent-armory-native-test--with-stubs
        (list (list (cons (ogent-armory-native-test--tool-call
                           "echo" '(:text "hi"))
                          nil))
              '(("Done." . nil)))
      (let ((ogent-ledger-enabled t)
            (events nil))
        (cl-letf (((symbol-function 'ogent-ledger-record)
                   (lambda (type data)
                     (push (cons type data) events)
                     data)))
          (ogent-armory-native-start (ogent-armory-native-test--plan))
          (should (equal ogent-armory-native-test--tool-log '("hi")))
          (let ((start (assq 'tool-start events))
                (finish (assq 'tool-finish events)))
            (should start)
            (should (equal (plist-get (cdr start) :name) "echo"))
            (should (plist-get (cdr start) :effects))
            (should finish)
            (should (equal (plist-get (cdr finish) :name) "echo"))
            (should (plist-get (cdr finish) :result-hash))
            (should (numberp (plist-get (cdr finish) :duration)))
            (should-not (plist-get (cdr finish) :error))))))))

(ert-deftest ogent-armory-native-ledger-records-tool-error-finish ()
  "A failing tool records an error finish and feeds the error back."
  (ogent-armory-native-test--with-stubs
      (list (list (cons (ogent-armory-native-test--tool-call
                         "boom" '(:text "hi"))
                        nil))
            '(("Understood." . nil)))
    (let ((ogent-tool-registry
           '((:name boom
                    :function ogent-armory-native-test--failing-tool
                    :description "Failing test tool."
                    :args ((:name "text" :type "string"
                                  :description "Ignored")))))
          (ogent-tool-allow-list nil)
          (ogent-tool-require-approval t)
          (ogent-tool--denied-tools nil)
          (ogent-ledger-enabled t)
          (events nil))
      (cl-letf (((symbol-function 'ogent-ledger-record)
                 (lambda (type data)
                   (push (cons type data) events)
                   data)))
        (ogent-armory-native-start (ogent-armory-native-test--plan))
        (let ((finish (assq 'tool-finish events)))
          (should finish)
          (should (string-match-p "tool blew up"
                                  (plist-get (cdr finish) :error)))
          (should-not (plist-get (cdr finish) :result-hash))
          (should (numberp (plist-get (cdr finish) :duration))))
        (should (string-match-p
                 "Tool error: tool blew up"
                 (car ogent-armory-native-test--results)))))))

(ert-deftest ogent-armory-native-analytics-records-final-completion ()
  "A successful run records the final round in the analytics eval loop."
  (let ((recorded nil))
    (cl-letf (((symbol-function 'ogent-analytics-record-completion)
               (lambda (model prompt response &optional template)
                 (push (list model prompt response template) recorded))))
      ;; Success: model, prompt, and response are recorded once.
      (let ((ogent-model-registry (cons '(:id "native-test-model"
                                              :backend nil)
                                        ogent-model-registry)))
        (ogent-armory-native-test--with-stubs '((("Final answer." . nil)))
          (ogent-armory-native-start
           (ogent-armory-native-test--plan :model "native-test-model"))
          (should (equal recorded
                         '(("native-test-model" "Do the task."
                            "Final answer." nil))))))
      ;; Failure: analytics never records, mirroring the engine's
      ;; success-only close path.
      (setq recorded nil)
      (ogent-armory-native-test--with-stubs
          '(((nil . (:status "boom"))))
        (ogent-armory-native-start (ogent-armory-native-test--plan))
        (should-not recorded)))))

;;; Runner dispatch

(ert-deftest ogent-armory-native-runner-start-dispatches-without-process ()
  "gptel-native plans route to the native loop; make-process never runs."
  (ogent-armory-native-test--with-stubs '((("Dispatched." . nil)))
    (cl-letf (((symbol-function 'make-process)
               (lambda (&rest _)
                 (error "make-process must not run for native plans")))
              ((symbol-function 'make-term)
               (lambda (&rest _)
                 (error "make-term must not run for native plans"))))
      (let ((state (ogent-armory-runner-start
                    (ogent-armory-native-test--plan))))
        (should (plist-get state :finished))
        (should ogent-armory-native-test--created)
        (should (= 1 (length ogent-armory-native-test--requests)))
        (should (equal (plist-get ogent-armory-native-test--finalized
                                  :output)
                       "Dispatched."))))))

;;; Live round streaming and native resume

(defmacro ogent-armory-native-test-with-temp-dir (var &rest body)
  "Bind VAR to a temporary Armory directory while running BODY."
  (declare (indent 1) (debug t))
  `(let ((,var (make-temp-file "ogent-armory-native-" t)))
     ,@body))

(defun ogent-armory-native-test--file-bytes (file)
  "Return FILE's contents as raw bytes."
  (with-temp-buffer
    (set-buffer-multibyte nil)
    (insert-file-contents-literally file)
    (buffer-string)))

(defun ogent-armory-native-test--conversation-tree (root conversation-id)
  "Return sorted (RELATIVE-NAME . BYTES) pairs for CONVERSATION-ID under ROOT."
  (let ((dir (ogent-armory-conversation-directory root conversation-id)))
    (mapcar (lambda (file)
              (cons (file-relative-name file dir)
                    (ogent-armory-native-test--file-bytes file)))
            (sort (directory-files-recursively dir "") #'string<))))

(ert-deftest ogent-armory-native-streams-rounds-into-visiting-buffer ()
  "Round text streams into a visiting buffer; the file waits for finalize."
  (ogent-armory-native-test-with-temp-dir dir
    (let ((ogent-armory-runner-ensure-beads-redirect nil)
          (ogent-analytics-enabled nil)
          (callback nil))
      (cl-letf (((symbol-function 'gptel-request)
                 (lambda (_prompt &rest args)
                   (setq callback (plist-get args :callback))
                   'stub-handle)))
        (let* ((plan (ogent-armory-native-test--plan
                      :root dir :conversation-id "stream-conv"))
               (state (ogent-armory-native-start plan))
               (file (plist-get plan :conversation-file))
               (buffer (find-file-noselect file)))
          (unwind-protect
              (let ((before (ogent-armory-native-test--file-bytes file)))
                ;; Streaming must survive a read-only conversation buffer.
                (with-current-buffer buffer (setq buffer-read-only t))
                (funcall callback "Hello " '(:tool-pending t))
                (should (string-suffix-p
                         "Hello "
                         (with-current-buffer buffer (buffer-string))))
                ;; No per-chunk file write: bytes unchanged mid-run.
                (should (equal (ogent-armory-native-test--file-bytes file)
                               before))
                (funcall callback "world" '(:tool-pending t))
                ;; Chunks accumulate incrementally at the marker.
                (should (string-suffix-p
                         "Hello world"
                         (with-current-buffer buffer (buffer-string))))
                (should (equal (ogent-armory-native-test--file-bytes file)
                               before))
                (funcall callback "." nil)
                (should (plist-get state :finished))
                ;; Finalize alone rewrote the file.
                (should-not (equal (ogent-armory-native-test--file-bytes file)
                                   before))
                ;; The visiting buffer reverts onto the canonical record.
                (should (equal (with-current-buffer buffer (buffer-string))
                               (decode-coding-string
                                (ogent-armory-native-test--file-bytes file)
                                'utf-8)))
                ;; Echoing never dirties the buffer.
                (should-not (buffer-modified-p buffer)))
            (kill-buffer buffer)))))))

(ert-deftest ogent-armory-native-no-visiting-buffer-file-byte-identical ()
  "Without a visiting buffer the store is byte-identical to finalize-only."
  (ogent-armory-native-test-with-temp-dir native-root
    (ogent-armory-native-test-with-temp-dir manual-root
      (let ((ogent-armory-runner-ensure-beads-redirect nil)
            (ogent-analytics-enabled nil))
        (cl-letf (((symbol-function 'ogent-armory-runner--iso-now)
                   (lambda () "2026-07-16T12:00:00+0000"))
                  ((symbol-function 'float-time)
                   (lambda (&optional _specified-time) 1000.0)))
          ;; Native run with nothing visiting the conversation file.
          (cl-letf (((symbol-function 'gptel-request)
                     (lambda (_prompt &rest args)
                       (funcall (plist-get args :callback)
                                "Final answer." nil)
                       'stub-handle)))
            (let ((plan (ogent-armory-native-test--plan
                         :root native-root :conversation-id "ident-conv")))
              (ogent-armory-native-start plan)
              (should-not (get-file-buffer
                           (plist-get plan :conversation-file)))))
          ;; Today's behavior: create + finalize, no streaming code at all.
          (let ((plan (ogent-armory-native-test--plan
                       :root manual-root :conversation-id "ident-conv")))
            (plist-put plan :conversation-file
                       (ogent-armory-runner--create-conversation
                        plan (ogent-armory-runner--iso-now)))
            (plist-put plan :duration "0.00s")
            (ogent-armory-runner--finalize-conversation
             plan "Final answer." nil 0)))
        (should (equal (ogent-armory-native-test--conversation-tree
                        native-root "ident-conv")
                       (ogent-armory-native-test--conversation-tree
                        manual-root "ident-conv")))))))

(ert-deftest ogent-armory-native-resumes-stale-running-conversation ()
  "Resume a stale running conversation and reject a live overlap."
  (ogent-armory-native-test-with-temp-dir dir
    (let ((ogent-armory-native--runs (make-hash-table :test #'equal))
          (ogent-armory-runner-ensure-beads-redirect nil)
          (ogent-analytics-enabled nil)
          (id "interrupted"))
      (ogent-armory-conversation-create
       dir (list :id id :agent "native-agent" :title "Chat" :status "running"))
      (ogent-armory-conversation-append-turn dir id "user" "Interrupted" :turn 1)
      (should (equal (plist-get (ogent-armory-conversation-read dir id) :status)
                     "running"))
      (cl-letf (((symbol-function 'ogent-gptel-request)
                 (lambda (_prompt &rest args) (plist-get args :callback))))
        (let* ((plan (ogent-armory-native-test--plan
                      :root dir :conversation-id id :prompt "Resume"))
               (state (ogent-armory-native-start plan)))
          (should (= 2 (plist-get plan :turn-number)))
          (ogent-armory-conversation-update-properties
           dir id '(("OGENT_STATUS" . "done")))
          (should-error (ogent-armory-runner--create-conversation
                         (copy-sequence plan) (ogent-armory-runner--iso-now))
                        :type 'user-error)
          (funcall (plist-get state :handle) "Resumed" nil)
          (should (equal (mapcar (lambda (turn) (plist-get turn :turn))
                                 (ogent-armory-conversation-read-turns dir id))
                         '(1 2 2))))))))

(ert-deftest ogent-armory-native-rejects-overlapping-continuations ()
  "Keep the first handle and pair each accepted reply with its own turn."
  (ogent-armory-native-test-with-temp-dir dir
    (let ((ogent-armory-native--runs (make-hash-table :test #'equal))
          (ogent-armory-runner-ensure-beads-redirect nil)
          (ogent-analytics-enabled nil)
          (id "continue")
          handles cancelled)
      (ogent-armory-conversation-create
       dir (list :id id :agent "native-agent" :title "Chat" :status "done"))
      (cl-letf (((symbol-function 'ogent-gptel-request)
                 (lambda (_prompt &rest args)
                   (push (plist-get args :callback) handles)
                   (car handles)))
                ((symbol-function 'ogent-gptel-cancel)
                 (lambda (handle _buffer) (push handle cancelled))))
        (cl-labels ((start (prompt)
                      (ogent-armory-native-start
                       (ogent-armory-native-test--plan
                        :root dir :conversation-id id :prompt prompt))))
          (let* ((first (start "First"))
                 (handle (plist-get first :handle)))
            (should-error (start "Overlap") :type 'user-error)
            (should (= 1 (length handles)))
            (should (= 1 (length (ogent-armory-conversation-read-turns dir id))))
            (should (ogent-armory-native-stop dir id))
            (should (equal cancelled (list handle)))
            (let ((second (start "Second")))
              (should-not (eq handle (plist-get second :handle)))
              (funcall handle "Late reply" nil)
              (should (eq second (gethash (ogent-armory-conversation-file dir id)
                                          ogent-armory-native--runs)))
              (funcall (plist-get second :handle) "Second answer" nil)
              (should (zerop (hash-table-count ogent-armory-native--runs))))
            (let ((turns (ogent-armory-conversation-read-turns dir id)))
              (should (equal (mapcar (lambda (turn)
                                       (list (plist-get turn :turn)
                                             (plist-get turn :role)))
                                     turns)
                             '((1 "user") (1 "agent") (2 "user") (2 "agent"))))
              (should (equal (plist-get (nth 2 turns) :content) "Second"))
              (should (equal (plist-get (nth 3 turns) :content) "Second answer")))))))))

(ert-deftest ogent-armory-native-resume-rebuilds-message-list ()
  "Resume reloads stored turns into the gptel message list (golden)."
  (ogent-armory-native-test-with-temp-dir dir
    (let ((ogent-armory-runner-ensure-beads-redirect nil)
          (ogent-analytics-enabled nil)
          (conversation-id "resume-conv")
          (captured nil)
          (state nil))
      (ogent-armory-conversation-create
       dir (list :id conversation-id :agent "native-agent"
                 :title "Fixture" :status "done"))
      (ogent-armory-conversation-append-turn
       dir conversation-id "user" "First question."
       :ts "2026-07-15T09:00:00Z")
      (ogent-armory-conversation-append-turn
       dir conversation-id "agent" "First answer."
       :ts "2026-07-15T09:00:05Z")
      (cl-letf (((symbol-function 'gptel-request)
                 (lambda (prompt &rest args)
                   (setq captured prompt)
                   (funcall (plist-get args :callback) "Second answer." nil)
                   'stub-handle)))
        (setq state (ogent-armory-native-start
                     (ogent-armory-native-test--plan
                      :root dir :conversation-id conversation-id
                      :prompt "Continue the task."))))
      ;; Golden message list: stored turns oldest first, new prompt last.
      (should (equal captured
                     '("First question." "First answer."
                       "Continue the task.")))
      ;; Fresh iteration budget: a resumed conversation is a new run.
      (should (= (plist-get state :iteration) 1))
      (should (plist-get state :finished))
      ;; Turn numbering continues from the stored turns.
      (should (equal (mapcar (lambda (turn)
                               (list (plist-get turn :turn)
                                     (plist-get turn :role)))
                             (ogent-armory-conversation-read-turns
                              dir conversation-id))
                     '((1 "user") (1 "agent") (2 "user") (2 "agent")))))))

(ert-deftest ogent-armory-native-resume-capability-matches-behavior ()
  "The registry resume flag is true and backed by working turn reload."
  (ogent-armory-native-test-with-temp-dir dir
    (should (plist-get (ogent-armory-adapter-get "gptel-native")
                       :supports-session-resume))
    ;; Fresh conversation: nothing to reload.
    (should-not (ogent-armory-native--resume-messages
                 (ogent-armory-native-test--plan
                  :root dir :conversation-id "fresh-conv")))
    ;; Stored conversation: turns come back for the message list.
    (ogent-armory-conversation-create
     dir '(:id "cap-conv" :agent "native-agent" :title "Cap" :status "done"))
    (ogent-armory-conversation-append-turn
     dir "cap-conv" "user" "Hi." :ts "2026-07-15T09:00:00Z")
    (should (equal (ogent-armory-native--resume-messages
                    (ogent-armory-native-test--plan
                     :root dir :conversation-id "cap-conv"))
                   '("Hi.")))))

(ert-deftest ogent-armory-native-start-failure-retires-run ()
  "Mark the conversation failed after a startup write or request error."
  (dolist (failure '(ogent-armory-conversation-append-event ogent-gptel-request))
    (ogent-armory-native-test-with-temp-dir dir
      (let* ((ogent-armory-native--runs (make-hash-table :test #'equal))
             (ogent-armory-runner-ensure-beads-redirect nil)
             (plan (ogent-armory-native-test--plan :root dir))
             (id (plist-get plan :conversation-id)))
        (cl-letf (((symbol-function failure)
                   (lambda (&rest _) (error "Startup failed"))))
          (if (eq failure 'ogent-gptel-request)
              (should (plist-get (ogent-armory-native-start plan) :finished))
            (should-error (ogent-armory-native-start plan))))
        (should (zerop (hash-table-count ogent-armory-native--runs)))
        (should (equal (plist-get (ogent-armory-conversation-read dir id) :status)
                       "failed"))))))

(ert-deftest ogent-armory-native-finalize-failure-retires-run ()
  "Release the run and persist failure when the final turn cannot be saved."
  (ogent-armory-native-test-with-temp-dir dir
    (let* ((ogent-armory-native--runs (make-hash-table :test #'equal))
           (ogent-armory-runner-ensure-beads-redirect nil)
           (plan (ogent-armory-native-test--plan :root dir))
           (id (plist-get plan :conversation-id))
           (state (cl-letf (((symbol-function 'ogent-gptel-request) #'ignore))
                    (ogent-armory-native-start plan))))
      (should (ogent-armory-native-running-p dir id))
      (cl-letf (((symbol-function 'ogent-armory-conversation-append-turn)
                 (lambda (&rest _) (error "Turn write failed"))))
        (should-error (ogent-armory-native--finalize state 0 nil)))
      (should (zerop (hash-table-count ogent-armory-native--runs)))
      (should (equal (plist-get (ogent-armory-conversation-read dir id) :status)
                     "failed")))))

(provide 'ogent-armory-native-tests)

;;; ogent-armory-native-tests.el ends here
