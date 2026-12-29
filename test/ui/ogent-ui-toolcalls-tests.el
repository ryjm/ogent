;;; ogent-ui-toolcalls-tests.el --- Tool completion ledger recovery tests -*- lexical-binding: t; -*-

;;; Commentary:
;; Exercise real storage failures after a streaming tool has already started.

;;; Code:

(require 'ogent-test-helper)
(require 'ogent-models)
(require 'ogent-ui-toolcalls)
(require 'ogent-zen-tools)
(require 'inline-diff)
(defvar ogent-tool-request-active-function)

(ert-deftest ogent-ui-toolcalls-replay-needs-local-provenance ()
  "Exempt local refusals while treating identical external text as unsafe."
  (let* ((spec '(:name probe :confirm t))
         (ogent-tool-registry (list spec))
         (ogent-tool-require-approval t)
         (ogent-tool--denied-tools '("probe")))
    (dolist (result (list (ogent-ui--execute-tool "missing" nil)
                          (funcall (ogent-tool-execution-wrapper spec 'text))
                          (funcall (ogent-tool-execution-wrapper spec 'json))))
      (let ((state (make-ogent-ui-tool-state)))
        (ogent-ui--note-tool-result state "probe" result)
        (should-not (ogent-ui-tool-state-unsafe-tools state))
        (ogent-ui--note-tool-result state "probe" (substring-no-properties result))
        (should (equal (ogent-ui-tool-state-unsafe-tools state) '("probe")))))))

(ert-deftest ogent-ui-toolcalls-replay-distinguishes-tool-output ()
  "Trust validation failures but never let invoked tools mark replay safe."
  (let* ((ogent-tool-require-approval nil)
         (spec (list :name 'probe :function
                     (lambda () (propertize "Tool execution denied by user" 'ogent-replay-safe t))
                     :result-function (lambda () '(:status "denied" :error (:code "unavailable")))))
         (ogent-tool-registry (list spec)))
    (dolist (format '(text json))
      (let ((tool (ogent-tool-execution-wrapper spec format))
            (state (make-ogent-ui-tool-state)))
        (ogent-ui--note-tool-result state "probe" (funcall tool "extra"))
        (should-not (ogent-ui-tool-state-unsafe-tools state))
        (let ((ogent-tool-registry nil))
          (ogent-ui--note-tool-result state "probe" (funcall tool)))
        (should-not (ogent-ui-tool-state-unsafe-tools state))
        (ogent-ui--note-tool-result state "probe" (funcall tool))
        (should (equal (ogent-ui-tool-state-unsafe-tools state) '("probe")))))))

(ert-deftest ogent-ui-toolcalls-always-allow-after-source-killed ()
  "Approve once without persisting permissions in the companion."
  (with-temp-buffer
    (setq-local ogent-tool-allow-list nil)
    (let ((ogent-tool-approval-buffer (generate-new-buffer " *approval source*"))
          (ogent-tool-require-approval t)
          (ogent-tool--denied-tools nil)
          (ogent-tool-registry '((:name probe :confirm t))))
      (cl-letf (((symbol-function 'ogent-tool--prompt-approval)
                 (lambda (&rest _)
                   (kill-buffer ogent-tool-approval-buffer)
                   'always))
                ((symbol-function 'customize-save-variable)
                 (lambda (&rest _) (ert-fail "Unexpected global permission"))))
        (should (eq (ogent-tool-approval-check "probe" nil) 'approved))
        (should-not ogent-tool-allow-list)))))

(ert-deftest ogent-ui-toolcalls-callback-failure-warns-once ()
  "Report failed delivery without retrying a successful tool or its callback."
  (dolist (async '(nil t))
    (let ((starts 0) results warnings)
      (cl-letf (((symbol-function 'gptel-tool-args) #'ignore)
                ((symbol-function 'gptel-tool-async) (lambda (_) async))
                ((symbol-function 'gptel-tool-function)
                 (lambda (_)
                   (lambda (&optional done)
                     (cl-incf starts)
                     (if done (funcall done "ok") "ok"))))
                ((symbol-function 'display-warning)
                 (lambda (_type text &rest _) (push text warnings))))
        (ogent-ui--complete-pending-tools
         (list (list 'probe nil (lambda (result)
                                  (push result results)
                                  (error "Delivery failed"))))))
      (should (= starts 1))
      (should (equal results '("ok")))
      (should (= 1 (length warnings)))
      (should (string-match-p "callback.*Delivery failed" (car warnings))))))

(ert-deftest ogent-ui-toolcalls-shell-exit-status ()
  "Classify a nonzero shell exit as an error even without stderr."
  (dolist (result '("Exit code: 7" "output\n\nExit code: 127\n" "Exit code: -1"))
    (should (eq 'error (ogent-ui--tool-result-status result))))
  (should (eq 'done (ogent-ui--tool-result-status "output\n\nExit code: 0"))))

(ert-deftest ogent-ui-toolcalls-ignore-exit-codes-in-output ()
  "Ignore exit code lines followed by more output or a final zero exit."
  (dolist (result '("Exit code: 1\n\nExit code: 0"
                    "Log line\nExit code: 1\nmore text"))
    (should (eq 'done (ogent-ui--tool-result-status result)))))

(ert-deftest ogent-ui-toolcalls-distinguish-rounds-and-call-positions ()
  "Run identical calls at distinct positions once each per provider round."
  (let ((state (make-ogent-ui-tool-state))
        (starts 0) results)
    (cl-letf (((symbol-function 'gptel-tool-args) #'ignore)
              ((symbol-function 'gptel-tool-async) #'ignore)
              ((symbol-function 'gptel-tool-function)
               (lambda (_) (lambda () (cl-incf starts)))))
      (dolist (round '(1 1 2 2))
        (let ((pending (cl-loop repeat 2
                                collect (list 'probe nil
                                              (lambda (value) (push value results))))))
          (ogent-ui--complete-pending-tools pending state (list :tool-round round))))
      (should (equal (nreverse results) '(1 2 3 4)))
      (should (= starts 4)))))

(ert-deftest ogent-ui-toolcalls-blank-ids-preserve-parallel-continuations ()
  "Run every parallel tool with a blank ID and finish each continuation."
  (let* ((state (make-ogent-ui-tool-state))
         (starts 0) results
         (info '(:tool-use ((:id "") (:id "") (:id " \t"))))
         (pending (cl-loop for tag in '(a b c)
                           collect (list 'probe nil (apply-partially
                                                     (lambda (key value)
                                                       (push (cons key value) results))
                                                     tag)))))
    (cl-letf (((symbol-function 'gptel-tool-args) #'ignore)
              ((symbol-function 'gptel-tool-async) #'ignore)
              ((symbol-function 'gptel-tool-function)
               (lambda (_) (lambda () (cl-incf starts)))))
      (ogent-ui--complete-pending-tools pending state info)
      (ogent-ui--complete-pending-tools pending state info)
      (should (equal (nreverse results) '((a . 1) (b . 2) (c . 3)))))))

(ert-deftest ogent-ui-toolcalls-reuse-id-in-new-provider-list ()
  "Honor the same provider ID in two different rounds."
  (let ((state (make-ogent-ui-tool-state))
        (starts 0) results)
    (cl-letf (((symbol-function 'gptel-tool-args) #'ignore)
              ((symbol-function 'gptel-tool-async) #'ignore)
              ((symbol-function 'gptel-tool-function)
               (lambda (_) (lambda () (cl-incf starts)))))
      (dotimes (_ 2)
        (let* ((info (list :tool-use (list (list :id "call_0" :name "probe"))))
               (pending (list (list 'probe nil (lambda (value) (push value results)))))
               (batch '((probe nil "ok"))))
          (ogent-ui--complete-pending-tools pending state info)
          (ogent-ui--complete-pending-tools pending state info)
          (should (ogent-ui--new-tool-entries state batch info t))
          (should-not (ogent-ui--new-tool-entries state batch info t))))
      (should (equal results '(2 1)))
      (should (= 2 (ogent-ui-tool-state-round state))))))

(ert-deftest ogent-ui-toolcalls-bare-id-with-new-continuation ()
  "Keep a fresh continuation when no provider list establishes identity."
  (let ((state (make-ogent-ui-tool-state))
        (info '(:call-id "call_0")))
    (dolist (continuation '(ignore identity))
      (let ((pending (list (list 'probe nil continuation))))
        (should (ogent-ui--new-tool-entries state pending info))
        (should-not (ogent-ui--new-tool-entries state pending info))))))

(defun ogent-ui-toolcalls-tests--break-ledger-file (file)
  "Make original ledger FILE unwritable and return its retained start copy."
  (let ((started (concat file ".started")))
    (rename-file file started)
    (make-directory file)
    started))

(ert-deftest ogent-ui-toolcalls-streaming-ledger-failure-finalizes-drawer ()
  "Real finish write failure preserves streamed output and clears markers."
  (let* ((root (ogent-test--provision-store-directory 'ui-ledger))
         (file (expand-file-name "ledger.org" root))
         (effect (expand-file-name "effect.txt" root))
         (ogent-tool-registry (copy-tree ogent-tools-default-registry))
         (ogent-tools--active-processes nil)
         (ogent-ledger-enabled t) (ogent-ledger-file file))
    (with-temp-buffer
      (org-mode)
      (let* ((drawer (ogent-ui--execute-tool-async
                      "bash" (list :command
                                   (format "sleep 0.05; printf effect >> %s; printf complete"
                                           (shell-quote-argument effect))
                                   :timeout 1)))
             (process (caar ogent-tools--active-processes))
             (deadline (+ (float-time) 3)))
        (should (processp process))
        (should (file-exists-p file))
        (setq file (ogent-ui-toolcalls-tests--break-ledger-file file))
        (while (and (process-live-p process) (< (float-time) deadline))
          (accept-process-output process 0.01))
        (should-not (process-live-p process))
        (accept-process-output nil 0.05)
        (should (string-match-p "complete" (buffer-string)))
        (should (string-match-p "Ledger warning: Tool has already completed" (buffer-string)))
        (should (string-match-p "Do not rerun" (buffer-string)))
        (should (string-match-p "Exit code: 0" (buffer-string)))
        (should (eq (get-text-property (point-min) 'ogent-tool-status) 'success))
        (dolist (marker (list (ogent-streaming-drawer-drawer-start drawer)
                              (ogent-streaming-drawer-result-start drawer)
                              (ogent-streaming-drawer-result-end drawer)
                              (ogent-streaming-drawer-status-marker drawer)))
          (should-not (marker-buffer marker)))
        (should-not ogent-tools--active-processes)
        (should (equal (with-temp-buffer (insert-file-contents effect) (buffer-string)) "effect"))
        (should-not (string-match-p "tool-finish"
                                    (with-temp-buffer (insert-file-contents file) (buffer-string))))))))

(ert-deftest ogent-ui-toolcalls-streaming-duplicate-terminal-ignored ()
  "A repeated streaming terminal cannot write or clean up a drawer twice."
  (let* ((root (ogent-test--provision-store-directory 'ui-ledger))
         (file (expand-file-name "ledger.org" root))
         (ogent-ledger-enabled t) (ogent-ledger-file file)
         callback
         (spec (list :name 'stream-fixture :args nil
                     :async-function 'ogent-ui-toolcalls-tests--start))
         (ogent-tool-registry (list spec)))
    (cl-letf (((symbol-function 'ogent-ui-toolcalls-tests--start)
               (lambda (complete) (setq callback complete))))
      (with-temp-buffer
        (org-mode)
        (ogent-ui--execute-tool-async "stream-fixture" nil)
        (should (file-exists-p file))
        (ogent-ui-toolcalls-tests--break-ledger-file file)
        (funcall callback 'stdout "complete")
        (cl-letf (((symbol-function 'ogent-tool-execution-record-finish)
                   (lambda (_call _data _failure _duration _effects) nil)))
          (funcall callback 'done 0))
        (should (string-search "Ledger warning" (buffer-string)))
        (let ((terminal (buffer-string)))
          (funcall callback 'done 0)
          (funcall callback 'stdout "late output")
          (should (equal terminal (buffer-string))))))))

(ert-deftest ogent-ui-toolcalls-sync-text-ledger-failure-retains-output ()
  "A sync text result includes output and an actionable ledger warning."
  (let* ((root (ogent-test--provision-store-directory 'ui-ledger))
         (file (expand-file-name "ledger.org" root))
         (ogent-ledger-enabled t) (ogent-ledger-file file)
         (runs 0)
         (ogent-tool-registry
          (list (list :name 'text-complete :args nil
                      :function (lambda ()
                                  (cl-incf runs)
                                  (should (file-exists-p file))
                                  (ogent-ui-toolcalls-tests--break-ledger-file file)
                                  "completed output"))))
         (result (ogent-ui--execute-tool 'text-complete nil)))
    (should (= runs 1))
    (should (string-prefix-p "completed output\n[Ledger warning:" result))
    (should (string-match-p "already completed" result))
    (should (string-match-p "Do not rerun" result))))

(ert-deftest ogent-ui-toolcalls-streaming-ledger-context-survives-project-switch ()
  "Streaming tools retain their ledger origin across ambient project changes."
  (dolist (initially-enabled '(t nil))
    (dolist (change-settings '(t nil))
      (let* ((origin (ogent-test--provision-store-directory 'ui-ledger))
             (other (ogent-test--provision-store-directory 'ui-ledger))
             (file (expand-file-name ".ogent/ledger.org" origin))
             (effect (expand-file-name "effect.txt" origin))
             (ogent-tool-registry (copy-tree ogent-tools-default-registry))
             (ogent-tools-project-root origin)
             (ogent-tools--active-processes nil)
             (ogent-ledger-enabled initially-enabled)
             (ogent-ledger-file ".ogent/ledger.org"))
	(with-temp-buffer
          (org-mode)
          (let* ((default-directory origin)
		 (drawer (ogent-ui--execute-tool-async
                          "bash" (list :command
                                       (format "sleep 0.05; printf effect >> %s; printf complete"
                                               (shell-quote-argument effect))
                                       :timeout 1)))
		 (process (caar ogent-tools--active-processes))
		 (deadline (+ (float-time) 3)))
            (should (processp process))
            (should (eq (file-exists-p file) initially-enabled))
            (when change-settings
              (setq ogent-ledger-enabled (not initially-enabled) ogent-ledger-file "future.org"))
            (let ((default-directory other))
              (while (and (process-live-p process) (< (float-time) deadline))
		(accept-process-output process 0.01))
              (should-not (process-live-p process))
              (accept-process-output nil 0.05)
              (should (equal default-directory other)))
            (should (string-match-p "complete" (buffer-string)))
            (should (string-match-p "Exit code: 0" (buffer-string)))
            (should-not (string-match-p "Ledger warning" (buffer-string)))
            (should (eq (get-text-property (point-min) 'ogent-tool-status) 'success))
            (dolist (marker (list (ogent-streaming-drawer-drawer-start drawer)
				  (ogent-streaming-drawer-result-start drawer)
				  (ogent-streaming-drawer-result-end drawer)
				  (ogent-streaming-drawer-status-marker drawer)))
              (should-not (marker-buffer marker)))
            (should-not ogent-tools--active-processes)
            (should (equal (with-temp-buffer (insert-file-contents effect) (buffer-string)) "effect"))
            (if initially-enabled
		(with-temp-buffer
                  (insert-file-contents file)
                  (should (= (count-matches "^:OGENT_LEDGER_TYPE: tool-start$" (point-min) (point-max)) 1))
                  (should (= (count-matches "^:OGENT_LEDGER_TYPE: tool-finish$" (point-min) (point-max)) 1)))
              (should-not (file-exists-p file)))
            (should-not (file-exists-p (expand-file-name ".ogent/ledger.org" other)))
            (should-not (file-exists-p (expand-file-name "future.org" other)))
            (should-not (file-exists-p (expand-file-name "future.org" origin)))))))))

(defmacro ogent-ui-toolcalls-tests--with-target (&rest body)
  "Run BODY with an isolated file target and review buffer."
  (declare (indent 0) (debug t))
  `(let* ((root (ogent-test--provision-store-directory 'tools))
          (file (expand-file-name "target.txt" root))
          (ogent-tool-registry (copy-tree ogent-tools-default-registry))
          (ogent-tool-require-approval nil)
          (ogent-ledger-enabled nil)
          (ogent-ui-edit-preview-style 'diff-block)
          (ogent-ui--pending-diffs (make-hash-table :test 'equal)))
     (with-temp-buffer
       (org-mode)
       ,@body)))

(defun ogent-ui-toolcalls-tests--refused (id reason)
  "Check that accepting ID fails for REASON before the tool runs."
  (let ((info (gethash id ogent-ui--pending-diffs)) executed)
    (goto-char (plist-get info :marker))
    (cl-letf (((symbol-function 'ogent-ui--execute-tool)
               (lambda (&rest _) (setq executed t))))
      (should-not (ogent-diff-accept)))
    (should-not executed)
    (should (eq (plist-get info :status) 'error))
    (should (string-match-p reason (plist-get info :result)))
    (should (search-forward "Status: [ERROR" nil t))))

(ert-deftest ogent-ui-toolcalls-rejects-failed-diff ()
  "Refuse to register a write after a diff error or signal."
  (ogent-ui-toolcalls-tests--with-target
    (dolist (status '(2 "Killed"))
      (cl-letf (((symbol-function 'call-process)
                 (lambda (&rest _)
                   (when (stringp status) (insert "partial output\n"))
                   status)))
        (should-error (ogent-ui--show-diff-for-tool
                       "write-file" (list :file_path file :content "new"))
                      :type 'user-error))
      (should (zerop (hash-table-count ogent-ui--pending-diffs)))
      (should (zerop (buffer-size))))))

(ert-deftest ogent-ui-toolcalls-write-refuses-changed-or-deleted-target ()
  "Reject byte changes and deletion even when retrying the same proposal."
  (ogent-ui-toolcalls-tests--with-target
    (write-region "old\n" nil file nil 'silent)
    (let ((id (ogent-ui--show-diff-for-tool
               "write-file" (list :file_path file :content "new"))))
      (write-region "OLD\n" nil file nil 'silent)
      (ogent-ui-toolcalls-tests--refused id "changed")
      (delete-file file)
      (ogent-ui-toolcalls-tests--refused id "changed")
      (should-not (file-exists-p file)))))

(ert-deftest ogent-ui-toolcalls-write-refuses-competing-creation ()
  "Distinguish a missing file from an empty file created during review."
  (ogent-ui-toolcalls-tests--with-target
    (let ((id (ogent-ui--show-diff-for-tool
               "write-file" (list :file_path file :content "proposal"))))
      (with-temp-file file)
      (ogent-ui-toolcalls-tests--refused id "changed")
      (should (zerop (file-attribute-size (file-attributes file)))))))

(ert-deftest ogent-ui-toolcalls-write-rechecks-before-rename ()
  "Preserve an intervening edit made while staging the reviewed write."
  (ogent-ui-toolcalls-tests--with-target
    (with-temp-file file (insert "old"))
    (let ((id (ogent-ui--show-diff-for-tool
               "write-file" (list :file_path file :content "proposal")))
          (write (symbol-function 'write-region))
          staged)
      (goto-char (point-min))
      (cl-letf (((symbol-function 'write-region)
                 (lambda (start end path &rest args)
                   (prog1 (apply write start end path args)
                     (when (string-prefix-p ".ogent-" (file-name-nondirectory path))
                       (setq staged path)
                       (funcall write "intervening" nil file nil 'silent))))))
        (should-not (ogent-diff-accept)))
      (should (eq (plist-get (gethash id ogent-ui--pending-diffs) :status) 'error))
      (should staged)
      (should-not (file-exists-p staged))
      (should (equal (with-temp-buffer (insert-file-contents file) (buffer-string))
                     "intervening")))))

(ert-deftest ogent-ui-toolcalls-reviewed-state-only-guards-its-target ()
  "Allow an unrelated atomic update while reviewing a new file."
  (ogent-ui-toolcalls-tests--with-target
    (let ((other (expand-file-name "other.txt" root))
          (execute (symbol-function 'ogent-ui--execute-tool)))
      (with-temp-file other (insert "old"))
      (ogent-ui--show-diff-for-tool "write-file" (list :file_path file :content "new"))
      (goto-char (point-min))
      (cl-letf (((symbol-function 'ogent-ui--execute-tool)
                 (lambda (name args)
                   (ogent-tools--write-atomically other "updated")
                   (funcall execute name args))))
        (should (ogent-diff-accept)))
      (should (equal "updated" (with-temp-buffer (insert-file-contents other) (buffer-string))))
      (should (equal "new" (with-temp-buffer (insert-file-contents file) (buffer-string)))))))

(ert-deftest ogent-ui-toolcalls-write-protects-unsaved-buffer ()
  "Refuse dirty targets both before review and at acceptance."
  (ogent-ui-toolcalls-tests--with-target
    (with-temp-file file (insert "old"))
    (let* ((args (list :file_path file :content "proposal"))
           (id (ogent-ui--show-diff-for-tool "write-file" args))
           (buffer (find-file-noselect file)))
      (unwind-protect
          (progn
            (with-current-buffer buffer (goto-char (point-max)) (insert " draft"))
            (ogent-ui-toolcalls-tests--refused id "Unsaved")
            (should-error (ogent-ui--show-diff-for-tool "write-file" args) :type 'user-error)
            (should (equal (with-current-buffer buffer (buffer-string)) "old draft"))
            (should (equal (with-temp-buffer (insert-file-contents file) (buffer-string)) "old")))
        (with-current-buffer buffer (set-buffer-modified-p nil))
        (kill-buffer buffer)))))

(ert-deftest ogent-ui-toolcalls-accept-all-preflights-stale-replace-all ()
  "Leave every file untouched if one reviewed replacement is stale."
  (ogent-ui-toolcalls-tests--with-target
    (with-temp-file file (insert "match"))
    (let* ((other (expand-file-name "other.txt" root))
           (stale (ogent-ui--show-diff-for-tool
                   "edit-file" (list :file_path file :old_string "match"
                                     :new_string "edited" :replace_all t)))
           (fresh (ogent-ui--show-diff-for-tool
                   "write-file" (list :file_path other :content "ok"))))
      (with-temp-file file (insert "match match"))
      (cl-letf (((symbol-function 'ogent-ui--execute-tool)
                 (lambda (&rest _) (ert-fail "Tool ran before preflight passed"))))
        (let ((report (ogent-accept-all-diffs)))
          (should (string-match-p "target.txt: .*changed" report))
          (should (string-match-p "other.txt: skipped" report))))
      (should (eq (plist-get (gethash stale ogent-ui--pending-diffs) :status) 'error))
      (should (eq (plist-get (gethash fresh ogent-ui--pending-diffs) :status) 'pending))
      (should (equal (with-temp-buffer (insert-file-contents file) (buffer-string))
                     "match match"))
      (should-not (file-exists-p other)))))

(ert-deftest ogent-ui-toolcalls-preflight-requires-live-marker ()
  "Block the batch when a review marker has been detached."
  (ogent-ui-toolcalls-tests--with-target
    (let* ((other (expand-file-name "other.txt" root))
           (id (ogent-ui--show-diff-for-tool
                "write-file" (list :file_path file :content "new"))))
      (ogent-ui--show-diff-for-tool "write-file" (list :file_path other :content "ok"))
      (set-marker (plist-get (gethash id ogent-ui--pending-diffs) :marker) nil)
      (ogent-accept-all-diffs)
      (should-not (file-exists-p file))
      (should-not (file-exists-p other)))))

(ert-deftest ogent-ui-toolcalls-accept-unchanged-edit ()
  "Apply the reviewed replacement when disk and visiting buffers are clean."
  (ogent-ui-toolcalls-tests--with-target
    (with-temp-file file (insert "old old"))
    (let* ((state (make-ogent-ui-tool-state))
           (id (let ((ogent-tool-execution-start-function
                      (apply-partially #'ogent-ui--note-tool-effect state)))
                 (ogent-ui--show-diff-for-tool
                  "edit-file" (list :file_path file :old_string "old"
                                    :new_string "new" :replace_all t)))))
      (should-not (ogent-ui-tool-state-unsafe-tools state))
      (goto-char (point-min))
      (should (ogent-diff-accept))
      (should (member "edit-file" (ogent-ui-tool-state-unsafe-tools state)))
      (should (eq (plist-get (gethash id ogent-ui--pending-diffs) :status) 'applied))
      (should (equal (with-temp-buffer (insert-file-contents file) (buffer-string))
                     "new new")))))

(ert-deftest ogent-ui-toolcalls-inline-refuses-stale-file ()
  "Reject an intervening disk edit even if the original match still exists."
  (ogent-ui-toolcalls-tests--with-target
    (with-temp-file file (insert "old\n"))
    (let ((ogent-ui-edit-preview-style 'inline-diff)
          (source (find-file-noselect file)))
      (save-window-excursion
        (unwind-protect
            (progn
              (ogent-ui--show-diff-for-tool
               "edit-file" (list :file_path file :old_string "old" :new_string "new"))
              (with-temp-file file (insert "old\nextra\n"))
              (with-current-buffer source
                (should (equal "old\n" (buffer-string)))
                (should-not (buffer-modified-p))
                (should-error (inline-diff-accept-all) :type 'user-error)
                (should inline-diff-mode)
                (cl-letf (((symbol-function 'yes-or-no-p) (lambda (_) t)))
                  (inline-diff-reject-all))
                (should-not inline-diff-mode)
                (should-not (buffer-modified-p)))
              (should (equal "old\nextra\n"
                             (with-temp-buffer (insert-file-contents file) (buffer-string)))))
          (kill-buffer source))))))

(ert-deftest ogent-ui-toolcalls-inline-write-protects-new-file-and-draft ()
  "Preserve a competing creation and unsaved text on inline acceptance."
  (ogent-ui-toolcalls-tests--with-target
    (let ((ogent-ui-edit-preview-style 'inline-diff)
          (source (find-file-noselect file)))
      (save-window-excursion
        (unwind-protect
            (progn
              (ogent-ui--show-diff-for-tool "write-file" (list :file_path file :content "new"))
              (with-current-buffer source
                (should-not (buffer-modified-p))
                (insert "draft")
                (should-error (inline-diff-accept-all) :type 'user-error)
                (should (equal "draft" (buffer-string)))
                (should-not (file-exists-p file))
                (erase-buffer)
                (set-buffer-modified-p nil)
                (with-temp-file file (insert "other"))
                (should-error (inline-diff-accept-all) :type 'user-error)
                (should (equal "other"
                               (with-temp-buffer (insert-file-contents file) (buffer-string))))))
          (with-current-buffer source (set-buffer-modified-p nil))
          (kill-buffer source))))))

(ert-deftest ogent-ui-toolcalls-inline-accept-keeps-source-clean ()
  "Apply successive inline proposals without dirtying the visiting buffer."
  (ogent-ui-toolcalls-tests--with-target
    (with-temp-file file (insert "old old\n"))
    (let ((ogent-ui-edit-preview-style 'inline-diff)
          (source (find-file-noselect file))
          (replacement (copy-sequence "new")))
      (save-window-excursion
        (unwind-protect
            (progn
              (ogent-ui--show-diff-for-tool
               "edit-file" (list :file_path file :old_string "old"
                                 :new_string replacement :replace_all t))
              (aset replacement 0 ?X)
              (with-current-buffer source
                (should (equal "old old\n" (buffer-string)))
                (should-not (buffer-modified-p))
                (should inline-diff--overlays)
                (call-interactively (key-binding (kbd "C-c C-c")))
                (should (equal "new new\n" (buffer-string)))
                (should-not (buffer-modified-p))
                (should-not inline-diff-mode))
              (ogent-ui--show-diff-for-tool "write-file" (list :file_path file :content "next\n"))
              (with-current-buffer source
                (inline-diff-accept-all)
                (should (equal "next\n" (buffer-string)))
                (should-not (buffer-modified-p)))
              (should (equal "next\n" (with-temp-buffer (insert-file-contents file) (buffer-string)))))
          (kill-buffer source))))))

(ert-deftest ogent-ui-toolcalls-accept-all-skips-deleted-block ()
  "Apply only the remaining proposal when its marker moves onto a deleted one."
  (let* ((root (ogent-test--provision-store-directory 'tools))
         (deleted (expand-file-name "deleted.txt" root))
         (kept (expand-file-name "kept.txt" root))
         (ogent-ledger-enabled nil)
         (ogent-tool-registry (copy-tree ogent-tools-default-registry))
         (ogent-ui-edit-preview-style 'diff-block)
         (ogent-ui--pending-diffs (make-hash-table :test 'equal)))
    (with-temp-buffer
      (org-mode)
      (let* ((first (ogent-ui--show-diff-for-tool
                     "write-file" (list :file_path deleted :content "removed")))
             (boundary (point))
             (second (ogent-ui--show-diff-for-tool
                      "write-file" (list :file_path kept :content "reviewed"))))
        (delete-region (point-min) boundary)
        (goto-char (point-min))
        (insert "Transcript\n")
        (ogent-accept-all-diffs)
        (should-not (file-exists-p deleted))
        (should-not (eq (plist-get (gethash first ogent-ui--pending-diffs) :status)
                        'applied))
        (should (eq (plist-get (gethash second ogent-ui--pending-diffs) :status)
                    'applied))
        (should (search-forward "Status: [APPLIED]" nil t))
        (should (equal (with-temp-buffer (insert-file-contents kept) (buffer-string))
                       "reviewed"))))))

(ert-deftest ogent-ui-toolcalls-rerun-proposes-file-edits ()
  "Propose each edit after its drawer without writing or replacing the result."
  (let* ((root (ogent-test--provision-store-directory 'tools))
         (file (expand-file-name "target.txt" root))
         (ogent-tool-registry (copy-tree ogent-tools-default-registry))
         (ogent-tool-require-approval nil)
         (ogent-ledger-enabled nil)
         (ogent-ui-edit-preview-style 'diff-block))
    (with-temp-file file (insert "before"))
    (dolist (name '("write-file" "edit-file"))
      (let ((ogent-ui--pending-diffs (make-hash-table :test 'equal))
            (args (append (list :file_path file)
                          (if (equal name "write-file")
                              '(:content "after")
                            '(:old_string "before" :new_string "after")))))
        (with-temp-buffer
          (org-mode)
          (ogent-ui--insert-tool-drawer
           "read-file" (list :file_path (expand-file-name "other" root)) "Previous")
          (ogent-ui--insert-tool-drawer name args "Rejected")
          (let ((drawer (buffer-string)))
            (re-search-backward "^:TOOL:$")
            (cl-letf (((symbol-function 'ogent-tool-approval-check)
                       (lambda (&rest _) 'denied)))
              (should-error (ogent-tool-rerun) :type 'user-error)
              (should (equal drawer (buffer-string))))
            (ogent-tool-rerun)
            (should (string-prefix-p (concat drawer "#+begin_diff ") (buffer-string))))
          (let ((pending (ogent-ui-pending-diffs)))
            (should (= 1 (length pending)))
            (should (equal (plist-get (car pending) :tool-name) name))
            (should (equal (plist-get (car pending) :file-path) file)))
          (should (equal (with-temp-buffer (insert-file-contents file) (buffer-string))
                         "before")))))))

(ert-deftest ogent-ui-toolcalls-rerun-dispatches-write-alias ()
  "Dispatch an aliased drawer write for review without creating the file."
  (ogent-ui-toolcalls-tests--with-target
    (let ((dispatch (symbol-function 'ogent-tool-execution-call)) called)
      (ogent-ui--insert-tool-drawer "write" (list :file_path file :content "new") "old")
      (goto-char (point-min))
      (cl-letf (((symbol-function 'ogent-tool-execution-call)
                 (lambda (name args callback prompt)
                   (setq called (list name prompt))
                   (funcall dispatch name args callback prompt))))
        (ogent-tool-rerun))
      (should (equal called '("write-file" t)))
      (should (= 1 (length (ogent-ui-pending-diffs))))
      (should-not (file-exists-p file)))))

(ert-deftest ogent-ui-toolcalls-rerun-updates-non-edit-result ()
  "Replace the result of an approved read with its new text."
  (ogent-ui-toolcalls-tests--with-target
    (with-temp-file file (insert "updated\n"))
    (ogent-ui--insert-tool-drawer "read-file" (list :file_path file) "stale")
    (goto-char (point-min))
    (ogent-tool-rerun)
    (should (search-forward "updated" nil t))
    (should-not (string-match-p "stale" (buffer-string)))))

(ert-deftest ogent-ui-toolcalls-rerun-denied-shell-keeps-drawer ()
  "Deny a shell alias before executing it or replacing the drawer result."
  (ogent-ui-toolcalls-tests--with-target
    (let ((ogent-tool-require-approval t)
          (ogent-tool--denied-tools '("bash")))
      (ogent-ui--insert-tool-drawer
       "shell" (list :command (concat "touch " (shell-quote-argument file))) "previous")
      (goto-char (point-min))
      (let ((drawer (buffer-string)))
        (should-error (ogent-tool-rerun) :type 'user-error)
        (should (equal drawer (buffer-string)))
        (should-not (file-exists-p file))))))

(defconst ogent-ui-toolcalls-tests--org-text
  "* heading\n,* escaped\n  #+end_src\n:END:\n  :end:\ntail"
  "Exercise Org syntax that could prematurely end a drawer.")

(defun ogent-ui-toolcalls-tests--headings ()
  "Return the raw titles of all headings in the current buffer."
  (org-element-map (org-element-parse-buffer 'headline) 'headline
    (lambda (headline) (org-element-property :raw-value headline))))

(ert-deftest ogent-ui-toolcalls-drawer-contains-org-syntax ()
  "Keep Org syntax in arguments and results inside the drawer."
  (with-temp-buffer
    (org-mode)
    (insert "* Topic\n")
    (let* ((text ogent-ui-toolcalls-tests--org-text)
           (args (list :command text)))
      (ogent-ui--insert-tool-drawer "bash" args text)
      (insert "after\n")
      (should (equal (ogent-ui-toolcalls-tests--headings) '("Topic")))
      (goto-char (point-min))
      (search-forward ":TOOL:")
      (goto-char (org-element-property :end (org-element-at-point)))
      (should (looking-at-p "after$"))
      (search-backward ":result")
      (should (equal (ogent-tool--parse-args-at-point) args))
      (let ((record (car (ogent-zen--parse-inline-tool-drawers
                          (point-min) (point-max)))))
        (should (equal (read (plist-get record :args)) args))
        (should (equal (plist-get record :result) text))))))

(ert-deftest ogent-ui-toolcalls-streaming-output-stays-in-drawer ()
  "Keep streamed output inside the result block at any chunk size."
  (dolist (size '(1 3 100))
    (with-temp-buffer
      (org-mode)
      (insert "* Topic\n")
      (let ((drawer (ogent-ui--insert-streaming-drawer
                     "bash" '(:command "x")))
            (chunks (seq-partition ogent-ui-toolcalls-tests--org-text size)))
        (insert "after\n")
        (narrow-to-region (point-min) (+ 2 (point-min)))
        (dolist (chunk chunks)
          (ogent-ui--streaming-drawer-append drawer chunk))
        (ogent-ui--streaming-drawer-finalize drawer 'success 0)
        (widen)
        (should (equal (ogent-ui-toolcalls-tests--headings) '("Topic")))
        (should (string-suffix-p ":END:\nafter\n" (buffer-string)))
        (let ((record (car (ogent-zen--parse-inline-tool-drawers
                            (point-min) (point-max)))))
          (should (equal (plist-get record :result)
                         (concat ogent-ui-toolcalls-tests--org-text
                                 "\nExit code: 0"))))))))

(ert-deftest ogent-ui-toolcalls-streaming-without-output-drops-placeholder ()
  "Remove the running placeholder when a silent command finishes."
  (with-temp-buffer
    (org-mode)
    (let ((drawer (ogent-ui--insert-streaming-drawer "bash" '(:command "x"))))
      (should (string-match-p "(running\\.\\.\\.)" (buffer-string)))
      (ogent-ui--streaming-drawer-finalize drawer 'success 0)
      (should (string-match-p
               ":result\nExit code: 0\n#\\+end_src\n:END:\n\\'"
               (buffer-string))))))

(ert-deftest ogent-ui-toolcalls-malformed-arguments-still-render ()
  "Render multiline or mistyped arguments on one summary line."
  (dolist (args '((:command "cat <<E\n* x\nE") (:command 42) (:command)
                  (:pattern ["a"]) (:other . 3) "text" nil))
    (dolist (name '("bash" "grep" "custom-tool"))
      (with-temp-buffer
        (org-mode)
        (ogent-ui--insert-tool-drawer name args "ok")
        (goto-char (point-min))
        (forward-line 2)
        (should (looking-at-p "#\\+begin_src elisp :args$"))))))

(ert-deftest ogent-ui-toolcalls-diff-status-follows-its-block ()
  "Update the intended diff after text above it changes."
  (let ((ogent-ui--pending-diffs (make-hash-table :test #'equal)))
    (with-temp-buffer
      (org-mode)
      (dolist (id '("d1" "d2"))
        (puthash id (list :buffer (current-buffer)
                          :marker (ogent-ui--insert-diff-block
                                   id "/f" "+x\n" 'pending))
                 ogent-ui--pending-diffs))
      (goto-char (point-min))
      (insert (make-string 80 ?x) "\n")
      (save-restriction
        (narrow-to-region (point-min) (point))
        (ogent-ui--update-diff-status "d1" 'applied)
        (ogent-ui--update-diff-status "d2" 'rejected)
        (should (buffer-narrowed-p)))
      (goto-char (point-min))
      (should (re-search-forward "begin_diff d1\nFile: /f\nStatus: \\[APPLIED\\]" nil t))
      (should (re-search-forward "begin_diff d2\nFile: /f\nStatus: \\[REJECTED\\]" nil t)))))

(ert-deftest ogent-ui-toolcalls-rerun-shows-its-own-outcome ()
  "Show each new outcome and allow another rerun from the result."
  (with-temp-buffer
    (org-mode)
    (ogent-ui--insert-tool-drawer "bash" '(:command "echo ✓") "first")
    (goto-char (point-min))
    (search-forward "first")
    (pcase-dolist (`(,result ,status ,icon)
                   '(("Tool error: broken\n:END:" error "✗")
                     ("fine" success "✓")))
      (cl-letf ((ogent-tool-registry (copy-tree ogent-tools-default-registry))
                ((symbol-function 'ogent-tool-approval-check)
                 (lambda (&rest _) 'approved))
                ((symbol-function 'ogent-ui--execute-tool)
                 (lambda (name args)
                   (should (equal (list name args)
                                  '(bash (:command "echo ✓"))))
                   result)))
        (ogent-tool-rerun))
      (goto-char (point-min))
      (forward-line 1)
      (should (looking-at-p (format ".*echo ✓ %s$" icon)))
      (search-forward ":result\n")
      (should (looking-at-p (regexp-quote (ogent-ui--escape-drawer-text result))))
      (let ((tool (ogent-tool-at-point)))
        (should (equal (plist-get tool :id)
                       (get-text-property (point-min) 'ogent-tool-id)))
        (should (equal (plist-get tool :name) 'bash))
        (should (equal (plist-get tool :status) status))
        (should (equal (plist-get tool :result) result))))))

(provide 'ogent-ui-toolcalls-tests)
;;; ogent-ui-toolcalls-tests.el ends here
