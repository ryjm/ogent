;;; ogent-ui-toolcalls-tests.el --- Tool completion ledger recovery tests -*- lexical-binding: t; -*-

;;; Commentary:
;; Exercise real storage failures after a streaming tool has already started.

;;; Code:

(require 'ogent-test-helper)
(require 'ogent-models)
(require 'ogent-ui-toolcalls)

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
        (funcall callback 'done 0)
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

(ert-deftest ogent-ui-toolcalls-rerun-updates-non-edit-result ()
  "Keep direct execution and result replacement for non-edit tools."
  (with-temp-buffer
    (org-mode)
    (ogent-ui--insert-tool-drawer "read-file" '(:file_path "example") "stale")
    (goto-char (point-min))
    (cl-letf (((symbol-function 'ogent-ui--execute-tool)
               (lambda (name args)
                 (should (equal name "read-file"))
                 (should (equal args '(:file_path "example")))
                 "updated")))
      (ogent-tool-rerun))
    (should (search-forward "updated" nil t))
    (should-not (string-match-p "stale" (buffer-string)))))

(provide 'ogent-ui-toolcalls-tests)
;;; ogent-ui-toolcalls-tests.el ends here
