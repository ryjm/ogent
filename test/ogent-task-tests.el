;;; ogent-task-tests.el --- Delegated TODO workflow tests -*- lexical-binding: t; -*-

;;; Commentary:
;; Run real Git worktrees and owned CLI processes with no provider access.

;;; Code:

(require 'ogent-test-helper)
(require 'ogent-task)
(require 'ogent-ui-task)
(require 'ogent-ui-armory-conversations)

(defmacro ogent-task-tests--with-repo (&rest body)
  "Run BODY in an isolated repository with a fixture coding agent."
  (declare (indent 0) (debug t))
  `(let* ((dir (ogent-test--provision-store-directory 'task))
          (repo (expand-file-name "project with spaces" dir))
          (root (expand-file-name "armory" repo))
          (ogent-task-directory (expand-file-name "tasks" dir))
          (ogent-armory-codex-executable (expand-file-name "agent-fixture" dir))
          (ogent-task--active (make-hash-table :test #'equal))
          (ogent-armory-runner-confirm-before-run nil)
          (ogent-armory-runner-ensure-beads-redirect nil)
          (source-file (expand-file-name "work.org" repo))
          source)
     (make-directory repo t)
     (ogent-task--git repo "init" "-q")
     (ogent-armory-scaffold root "Fixture workspace" :create-editor nil)
     (ogent-armory-write-agent root
                               (list :slug "coder" :name "Coder" :provider "codex"
                                     :workspace repo :active t)
                               "Work only on the assigned task.")
     (with-temp-file (expand-file-name "value.txt" repo) (insert "old\n"))
     (with-temp-file source-file (insert "* TODO Improve the value\nMake a focused patch.\n"))
     (with-temp-file ogent-armory-codex-executable
       (insert "#!/usr/bin/env python3\nimport pathlib, sys\n"
               "prompt=sys.stdin.read()\n"
               "pathlib.Path('value.txt').write_text('better\\n' if 'Better please' in prompt else 'new\\n')\n"
               "pathlib.Path('added.txt').write_text('created\\n')\n"
               "print('Changed the actual fixture files.\\n#+begin_armory\\nSUMMARY: Value improved\\nARTIFACT: value.txt\\n#+end_armory')\n"))
     (set-file-modes ogent-armory-codex-executable #o755)
     (ogent-task--git repo "add" "--all")
     (ogent-task--git repo "-c" "user.name=Fixture" "-c" "user.email=fixture@example.invalid"
                      "commit" "-qm" "Initial fixture")
     (setq source (find-file-noselect source-file))
     (with-current-buffer source
       (goto-char (point-min))
       (org-entry-put nil "OGENT_ARMORY" root))
     (unwind-protect
         (with-current-buffer source (goto-char (point-min)) ,@body)
       (dolist (buffer (buffer-list))
         (when (and (buffer-file-name buffer)
                    (file-in-directory-p (buffer-file-name buffer) dir))
           (with-current-buffer buffer (set-buffer-modified-p nil))
           (kill-buffer buffer))))))

(defun ogent-task-tests--wait (record)
  "Wait at most ten seconds for RECORD's agent and asynchronous check."
  (let ((deadline (+ (float-time) 10)))
    (while (and (gethash (plist-get record :file) ogent-task--active)
                (< (float-time) deadline))
      (accept-process-output nil 0.05))
    (should-not (gethash (plist-get record :file) ogent-task--active))))

(defun ogent-task-tests--contents (file)
  "Return exact disk text at FILE."
  (with-temp-buffer (insert-file-contents file) (buffer-string)))

(ert-deftest ogent-task-delegation-isolates-checks-and-applies-on-command ()
  "A real CLI changes its worktree; checks pass; only explicit apply changes source."
  (ogent-task-tests--with-repo
    (let* ((ogent-task-check-command "test -f added.txt && grep -qx new value.txt")
           (index-before (ogent-task--git repo "write-tree"))
           (record (ogent-task-delegate "coder" repo)))
      (should (equal "running" (org-entry-get nil "OGENT_TASK_STATUS")))
      (ogent-task-tests--wait record)
      (should (equal "ready" (plist-get (ogent-task--read (plist-get record :file)) :status)))
      (should (equal "passed" (plist-get record :checks)))
      (should (equal "old\n" (ogent-task-tests--contents (expand-file-name "value.txt" repo))))
      (should-not (file-exists-p (expand-file-name "added.txt" repo)))
      (should (equal index-before (ogent-task--git repo "write-tree")))
      (should (equal "TODO" (org-get-todo-state)))
      (ogent-task-apply)
      (should (equal "new\n" (ogent-task-tests--contents (expand-file-name "value.txt" repo))))
      (should (equal "created\n" (ogent-task-tests--contents (expand-file-name "added.txt" repo))))
      (should (equal "TODO" (org-get-todo-state)))
      (should-error (ogent-task-apply) :type 'user-error))))

(ert-deftest ogent-task-dirty-tracked-snapshot-keeps-original-index ()
  "Tracked disk edits become the baseline, while the user's index stays intact."
  (ogent-task-tests--with-repo
    (write-region "personal draft\n" nil (expand-file-name "value.txt" repo) nil 'silent)
    (let* ((before (ogent-task--git repo "write-tree"))
           (record (ogent-task-delegate "coder" repo)))
      (ogent-task-tests--wait record)
      (should (equal before (ogent-task--git repo "write-tree")))
      (should (string-match-p "-personal draft" (ogent-task-tests--contents
                                                 (ogent-task--file record "patch.diff"))))
      (ogent-task-apply)
      (should (equal "new\n" (ogent-task-tests--contents (expand-file-name "value.txt" repo)))))))

(ert-deftest ogent-task-patches-keep-the-bytes-of-other-encodings ()
  "Keep Latin-1 and CRLF bytes through snapshot, review and patch application."
  (ogent-task-tests--with-repo
    (let ((write (lambda (file bytes)
                   (let ((coding-system-for-write 'no-conversion))
                     (write-region bytes nil file nil 'silent))))
          (bytes (lambda (file)
                   (with-temp-buffer
                     (set-buffer-multibyte nil)
                     (insert-file-contents-literally file)
                     (buffer-string))))
          (original (expand-file-name "latin.txt" repo)))
      (funcall write original "caf\351\r\n")
      (ogent-task--git repo "add" "latin.txt")
      (funcall write original "caf\351 1\r\n")
      (let* ((directory (expand-file-name "tasks/one" dir))
             (record (append (list :file (expand-file-name "task.org" directory))
                             (ogent-task--snapshot repo directory)))
             (copy (expand-file-name "latin.txt" (plist-get record :worktree))))
        (should (equal (funcall bytes copy) "caf\351 1\r\n"))
        (funcall write copy "caf\351 2\r\n")
        (ogent-task--collect record)
        (funcall write copy "caf\351 3\r\n")
        (ogent-test--check-interrupted-write
         (ogent-task--file record "patch.diff")
         (lambda () (should-error (ogent-task--collect record) :type 'file-error)))
        (ogent-task--apply-bytes repo (ogent-task--verified-patch record nil) "--binary")
        (should (equal (funcall bytes original) "caf\351 2\r\n"))))))

(ert-deftest ogent-task-write-verifies-source-after-heading-deletion ()
  "Skip a neighbor at a collapsed marker and follow the original ID if moved."
  (ogent-task-tests--with-repo
    (let ((record (ogent-task-delegate "coder" repo)))
      (ogent-task-tests--wait record)
      (goto-char (point-max))
      (insert "* TODO Neighbor\n:PROPERTIES:\n:ID: other\n:END:\n")
      (re-search-backward "^\\* TODO Neighbor")
      (delete-region (point-min) (point))
      (should (= (point-min) (marker-position (plist-get record :source-marker))))
      (ogent-task--write record)
      (should-not (org-entry-get nil "OGENT_TASK_FILE"))
      (should-not (org-entry-get nil "OGENT_TASK_STATUS"))
      (goto-char (point-max))
      (insert "* TODO Moved\n:PROPERTIES:\n:ID: " (plist-get record :source-id) "\n:END:\n")
      (ogent-task--write record)
      (goto-char (plist-get record :source-marker))
      (should (equal (plist-get record :source-id) (org-entry-get nil "ID")))
      (should (equal "ready" (org-entry-get nil "OGENT_TASK_STATUS"))))))

(ert-deftest ogent-task-quit-removes-uncommitted-worktrees ()
  "Remove the new worktree on quit during snapshot or confirmation."
  (ogent-task-tests--with-repo
    (let ((git (symbol-function 'ogent-task--git))
          (before (ogent-task--git repo "worktree" "list" "--porcelain")))
      (cl-letf (((symbol-function 'ogent-task--git)
                 (lambda (directory &rest args)
                   (when (equal args '("write-tree")) (signal 'quit nil))
                   (apply git directory args))))
        (should (condition-case nil (progn (ogent-task-delegate "coder" repo) nil)
                  (quit t))))
      (should (equal before (ogent-task--git repo "worktree" "list" "--porcelain")))
      (cl-letf (((symbol-function 'ogent-armory-runner--confirm)
                 (lambda (_plan) (signal 'quit nil))))
        (should (condition-case nil (progn (ogent-task-delegate "coder" repo) nil)
                  (quit t))))
      (should (equal before (ogent-task--git repo "worktree" "list" "--porcelain"))))))

(ert-deftest ogent-task-rejects-stale-attempt-with-same-run-id ()
  "Ignore stale agent and check completions even with a matching run ID."
  (ogent-task-tests--with-repo
    (cl-letf (((symbol-function 'ogent-armory-runner-start) #'identity))
      (let* ((record (ogent-task-delegate "coder" repo))
             (file (plist-get record :file))
             (plan (plist-get record :handle))
             (next (copy-sequence record)))
        (should (= 1 (plist-get (ogent-task--read file) :attempt)))
        (plist-put next :attempt 2)
        (ogent-task--write next)
        (ogent-task--finished plan 1)
        (should (equal "running" (plist-get (ogent-task--read file) :status)))
        (plist-put next :status "checking")
        (ogent-task--write next)
        (let ((output (generate-new-buffer " *stale-check*")))
          (ogent-task--check-finished record plan nil output)
          (should-not (buffer-live-p output)))
        (should (= 2 (plist-get (ogent-task--read file) :attempt)))
        (should (equal "checking" (plist-get (ogent-task--read file) :status)))
        (should-not (ogent-task--patch-bytes record))
        (should (string-match-p "waiting" (ogent-task-tests--contents
                                           (ogent-task--file record "checks.log"))))))))

(ert-deftest ogent-task-unconfirmed-revision-preserves-ready-patch ()
  "Keep the previous attempt and patch on decline or quit at confirmation."
  (ogent-task-tests--with-repo
    (let* ((record (ogent-task-delegate "coder" repo))
           (file (plist-get record :file)))
      (ogent-task-tests--wait record)
      (let* ((bytes (ogent-task--patch-bytes record))
             (log (ogent-task--file record "checks.log"))
             (output (ogent-task-tests--contents log)))
        (should bytes)
        (cl-letf (((symbol-function 'ogent-armory-runner--confirm) #'ignore))
          (should-error (ogent-task-revise "Retry") :type 'user-error))
        (cl-letf (((symbol-function 'ogent-armory-runner--confirm)
                   (lambda (_plan) (signal 'quit nil))))
          (should (condition-case nil (progn (ogent-task-revise "Retry") nil)
                    (quit t))))
        (let ((saved (ogent-task--read file)))
          (should (equal "ready" (plist-get saved :status)))
          (should (= (plist-get record :attempt) (plist-get saved :attempt)))
          (should (equal (plist-get record :patch-digest) (plist-get saved :patch-digest)))
          (should (equal bytes (ogent-task--patch-bytes saved)))
          (should (equal output (ogent-task-tests--contents log))))))))

(ert-deftest ogent-task-failed-revision-invalidates-results-and-keeps-feedback ()
  "Clear prior results and leave feedback open on failed or missing dispatch."
  (ogent-task-tests--with-repo
    (let* ((ogent-task-check-command "exit 7")
           (record (ogent-task-delegate "coder" repo))
           (file (plist-get record :file)))
      (ogent-task-tests--wait record)
      (should (equal "7" (plist-get record :check-exit)))
      (should (ogent-task--patch-bytes record))
      (with-temp-buffer
        (ogent-task-patch-mode)
        (setq-local ogent-task-patch--file file)
        (ogent-task-patch-refresh)
        (goto-char (point-min))
        (search-forward "@@")
        (ogent-task-comment "Keep this feedback"))
      (cl-letf (((symbol-function 'ogent-armory-runner-start)
                 (lambda (_plan) (error "Cannot dispatch"))))
        (should-error (ogent-task-revise)))
      (let ((failed (ogent-task--read file)))
        (should (= 2 (plist-get failed :attempt)))
        (should (equal "failed" (plist-get failed :status)))
        (should (string-empty-p (or (plist-get failed :patch-digest) "")))
        (should (string-empty-p (or (plist-get failed :check-exit) "")))
        (should (equal "not run" (plist-get failed :checks)))
        (should-not (ogent-task--patch-bytes failed))
        (should-error (ogent-task-apply) :type 'user-error))
      (dolist (start (list #'ignore
                           (lambda (_plan) '(:status "failed"))
                           (lambda (plan)
                             (ogent-task--finished plan 1)
                             (list :plan plan :finished t))))
        (cl-letf (((symbol-function 'ogent-armory-runner-start) start))
          (should (equal "failed" (plist-get (ogent-task-revise "Retry") :status))))
        (should (string-match-p "Keep this feedback" (ogent-task--feedback file)))
        (should-not (ogent-task--patch-bytes record))
        (should-not (gethash file ogent-task--active))
        (should (file-directory-p (plist-get record :worktree)))))))

(ert-deftest ogent-task-clarification-skips-checks ()
  "Keep a successful agent asking a question in the awaiting-input state."
  (ogent-task-tests--with-repo
    (with-temp-file ogent-armory-codex-executable
      (insert "#!/bin/sh\ncat >/dev/null\necho '<ask_user>Which value?</ask_user>'\n"))
    (let* ((ogent-task-check-command "exit 0")
           (record (ogent-task-delegate "coder" repo)))
      (ogent-task-tests--wait record)
      (should (equal "awaiting-input"
                     (plist-get (ogent-task--read (plist-get record :file)) :status)))
      (should (equal "not run" (plist-get record :checks)))
      (should-not (plist-get record :check-process)))))

(ert-deftest ogent-task-cancel-requires-confirmed-local-stop ()
  "Refuse cancellation without a live owner or a successful runner stop."
  (ogent-task-tests--with-repo
    (cl-letf (((symbol-function 'ogent-armory-runner-start) #'identity)
              ((symbol-function 'ogent-armory-runner-stop-conversation) #'ignore))
      (let* ((record (ogent-task-delegate "coder" repo))
             (file (plist-get record :file)))
        (should-error (ogent-task-cancel) :type 'user-error)
        (should (equal "running" (plist-get record :status)))
        (should-not (plist-get record :cancelling))
        (remhash file ogent-task--active)
        (dolist (status '("running" "checking"))
          (plist-put record :status status)
          (ogent-task--write record)
          (should-error (ogent-task-cancel) :type 'user-error)
          (should (equal status (plist-get (ogent-task--read file) :status))))))))

(ert-deftest ogent-task-force-abandons-orphan-as-failed ()
  "Recover a task after restart without claiming its process stopped."
  (ogent-task-tests--with-repo
    (cl-letf (((symbol-function 'ogent-armory-runner-start) #'identity))
      (let* ((record (ogent-task-delegate "coder" repo))
             (file (plist-get record :file)))
        (remhash file ogent-task--active)
        (dolist (status '("running" "checking"))
          (plist-put record :status status)
          (when (equal status "checking") (plist-put record :checks "running"))
          (ogent-task--write record)
          (ogent-task-cancel t)
          (let ((saved (ogent-task--read file)))
            (should (equal "failed" (plist-get saved :status)))
            (should (string-match-p "abandoned without confirmation" (plist-get saved :summary)))
            (should-not (equal "running" (plist-get saved :checks)))))))))

(ert-deftest ogent-task-cancel-handles-synchronous-runner-finish ()
  "Treat a nonzero exit during runner stop as cancellation."
  (ogent-task-tests--with-repo
    (cl-letf (((symbol-function 'ogent-armory-runner-start) #'identity))
      (let* ((record (ogent-task-delegate "coder" repo))
             (file (plist-get record :file)))
        (cl-letf (((symbol-function 'ogent-armory-runner-stop-conversation)
                   (lambda (_root _conversation)
                     (ogent-task--finished (plist-get record :plan) 1)
                     t)))
          (ogent-task-cancel))
        (should (equal "cancelled" (plist-get (ogent-task--read file) :status)))
        (should-not (plist-get record :cancelling))
        (should-not (gethash file ogent-task--active))))))

(ert-deftest ogent-task-check-log-error-settles-failure ()
  "Settle the check even when saving its output fails."
  (ogent-task-tests--with-repo
    (let* ((ogent-task-check-command "echo done")
           (record (ogent-task-delegate "coder" repo))
           (write (symbol-function 'ogent-task--write-text)))
      (cl-letf (((symbol-function 'ogent-task--write-text)
                 (lambda (file text)
                   (when (string-suffix-p "checks.log" file) (error "Log unavailable"))
                   (funcall write file text))))
        (ogent-task-tests--wait record))
      (should (equal "failed" (plist-get (ogent-task--read (plist-get record :file)) :status)))
      (should (equal "failed" (plist-get record :checks)))
      (should-not (buffer-live-p (plist-get record :check-buffer))))))

(ert-deftest ogent-task-apply-survives-revert-error ()
  "Persist application before a failing revert hook and warn about the failure."
  (ogent-task-tests--with-repo
    (let* ((record (ogent-task-delegate "coder" repo))
           (file (plist-get record :file))
           (buffer (find-file-noselect (expand-file-name "value.txt" repo)))
           status warning)
      (ogent-task-tests--wait record)
      (with-current-buffer buffer
        (add-hook 'after-revert-hook
                  (lambda ()
                    (setq status (plist-get (ogent-task--read file) :status))
                    (error "Revert hook failed"))
                  nil t))
      (cl-letf (((symbol-function 'display-warning)
                 (lambda (_type text &rest _) (setq warning text))))
        (ogent-task-apply))
      (should (equal "applied" status))
      (should (string-match-p "Revert hook failed" warning))
      (should (equal "applied" (plist-get (ogent-task--read file) :status)))
      (should-error (ogent-task-reject) :type 'user-error))))

(ert-deftest ogent-task-ignore-superseded-completion ()
  "Ignore an old plan with either a newer local or durable owner."
  (ogent-task-tests--with-repo
    (let (plans)
      (cl-letf (((symbol-function 'ogent-armory-runner-start)
                 (lambda (plan) (push plan plans))))
        (let* ((old (ogent-task-delegate "coder" repo))
               (file (plist-get old :file))
               (new (ogent-task--start (copy-sequence old)))
               (log (ogent-task--file new "checks.log")))
          (should-not (equal (plist-get old :run-id) (plist-get new :run-id)))
          (dolist (owner (list new old))
            (puthash file owner ogent-task--active)
            (ogent-task--finished (cadr plans) 1)
            (should (eq owner (gethash file ogent-task--active)))
            (should (equal "running" (plist-get (ogent-task--read file) :status)))
            (should (string-match-p "waiting" (ogent-task-tests--contents log)))
            (should-not (ogent-task--patch-bytes new))))))))

(ert-deftest ogent-task-apply-preserves-edits-from-revert-hook ()
  "Preserve a draft made in the next buffer by a revert hook."
  (ogent-task-tests--with-repo
    (let* ((record (ogent-task-delegate "coder" repo))
           (first (find-file-noselect (expand-file-name "value.txt" repo)))
           (next (find-file-noselect (expand-file-name "added.txt" repo))))
      (ogent-task-tests--wait record)
      (with-current-buffer first
        (add-hook 'after-revert-hook
                  (lambda ()
                    (with-current-buffer next
                      (set-visited-file-modtime)
                      (insert "draft")))
                  nil t))
      (let (warning)
        (cl-letf (((symbol-function 'display-warning)
                   (lambda (_type text &rest _) (setq warning text))))
          (should-error (ogent-task-apply) :type 'user-error))
        (should (string-match-p (regexp-quote (buffer-name next)) warning)))
      (should (buffer-modified-p next))
      (should (equal "draft" (with-current-buffer next (buffer-string))))
      (should (equal "applied" (plist-get (ogent-task--read (plist-get record :file))
                                          :status))))))

(ert-deftest ogent-task-conflicting-disk-and-unsaved-text-block-apply ()
  "Applying a patch never overwrites changed disk content or unsaved editor text."
  (ogent-task-tests--with-repo
    (let ((record (ogent-task-delegate "coder" repo))
          (path (expand-file-name "value.txt" repo)))
      (ogent-task-tests--wait record)
      (write-region "human disk edit\n" nil path nil 'silent)
      (should-error (ogent-task-apply) :type 'user-error)
      (should (equal "human disk edit\n" (ogent-task-tests--contents path)))
      (write-region "old\n" nil path nil 'silent)
      (let ((buffer (find-file-noselect path)))
	(with-current-buffer buffer (goto-char 1) (insert "Unsaved "))
	(should-error (ogent-task-apply) :type 'user-error)
	(should (equal "old\n" (ogent-task-tests--contents path)))))))

(ert-deftest ogent-task-apply-rejects-changed-or-missing-patch ()
  "Refuse a substituted valid patch and missing bytes before invoking Git."
  (ogent-task-tests--with-repo
    (let* ((record (ogent-task-delegate "coder" repo))
           (patch (ogent-task--file record "patch.diff"))
           invoked)
      (ogent-task-tests--wait record)
      (should (equal (plist-get (ogent-task--read (plist-get record :file)) :patch-digest)
                     (secure-hash 'sha256 (ogent-task--patch-bytes record))))
      (with-temp-buffer
        (insert-file-contents patch)
        (search-forward "+new\n")
        (replace-match "+bad\n" t t)
        (write-region nil nil patch nil 'silent))
      (cl-letf (((symbol-function 'ogent-task--apply-bytes)
                 (lambda (&rest _) (setq invoked t) "")))
        (should-error (ogent-task-apply) :type 'user-error)
        (delete-file patch)
        (should-error (ogent-task-apply) :type 'user-error))
      (should-not invoked)
      (should (equal "ready" (plist-get (ogent-task--read (plist-get record :file)) :status)))
      (should (equal "old\n" (ogent-task-tests--contents (expand-file-name "value.txt" repo))))
      (should-not (file-exists-p (expand-file-name "added.txt" repo))))))

(ert-deftest ogent-task-apply-checks-explicit-digest ()
  "Require the supplied digest to match the recorded patch before applying."
  (ogent-task-tests--with-repo
    (let* ((record (ogent-task-delegate "coder" repo))
           (path (expand-file-name "value.txt" repo)))
      (ogent-task-tests--wait record)
      (should-error (ogent-task-apply (secure-hash 'sha256 "different")) :type 'user-error)
      (should (equal "old\n" (ogent-task-tests--contents path)))
      (ogent-task-apply (secure-hash 'sha256 (ogent-task--patch-bytes record)))
      (should (equal "new\n" (ogent-task-tests--contents path))))))

(ert-deftest ogent-task-empty-patch-has-no-changes ()
  "Report an empty patch consistently from the source and the reader."
  (ogent-task-tests--with-repo
    (with-temp-file ogent-armory-codex-executable
      (insert "#!/bin/sh\ncat >/dev/null\n"))
    (let ((record (ogent-task-delegate "coder" repo))
          (reason "This task has no proposed file changes"))
      (ogent-task-tests--wait record)
      (should (equal "" (ogent-task--patch-bytes record)))
      (should (equal reason (error-message-string (should-error (ogent-task-apply)
                                                                :type 'user-error))))
      (with-temp-buffer
        (ogent-task-patch-mode)
        (setq-local ogent-task-patch--file (plist-get record :file))
        (ogent-task-patch-refresh)
        (should (string-match-p "no file changes" (buffer-string)))
        (should (equal (plist-get ogent-task-patch--record :review-digest)
                       (plist-get record :patch-digest)))
        (should (equal reason (error-message-string
                               (should-error (ogent-task-patch-apply) :type 'user-error))))))))

(ert-deftest ogent-task-apply-requires-refresh-after-revision ()
  "Keep the first review pinned while a revision replaces the saved patch."
  (ogent-task-tests--with-repo
    (let ((record (ogent-task-delegate "coder" repo))
          (path (expand-file-name "value.txt" repo)))
      (ogent-task-tests--wait record)
      (with-temp-buffer
        (ogent-task-patch-mode)
        (setq-local ogent-task-patch--file (plist-get record :file))
        (ogent-task-patch-refresh)
        (ogent-task-tests--wait (ogent-task-revise "Better please"))
        (should (string-match-p (regexp-quote "+new") (buffer-string)))
        (should-error (ogent-task-patch-apply) :type 'user-error)
        (should-error (ogent-task-apply) :type 'user-error)
        (with-current-buffer source (should-error (ogent-task-apply) :type 'user-error))
        (should (equal "old\n" (ogent-task-tests--contents path)))
        (ogent-task-patch-refresh)
        (should (string-match-p (regexp-quote "+better") (buffer-string)))
        (ogent-task-patch-apply)
        (should (equal "better\n" (ogent-task-tests--contents path)))))))

(ert-deftest ogent-task-failed-checks-and-no-checks-are-distinct ()
  "Actual nonzero verification output is retained and never described as success."
  (ogent-task-tests--with-repo
    (let* ((ogent-task-check-command "printf 'specific failure\\n'; exit 7")
           (record (ogent-task-delegate "coder" repo)))
      (ogent-task-tests--wait record)
      (should (equal "check-failed" (plist-get record :status)))
      (should (equal "7" (plist-get record :check-exit)))
      (should (string-match-p "specific failure"
                              (ogent-task-tests--contents (ogent-task--file record "checks.log"))))
      (should (equal "old\n" (ogent-task-tests--contents (expand-file-name "value.txt" repo)))))))

(ert-deftest ogent-task-check-launch-failure-does-not-stay-running ()
  "An unavailable check process leaves a readable failure, rather than active evidence."
  (ogent-task-tests--with-repo
    (let* ((ogent-task-check-command "owned command")
           (record (ogent-task-delegate "coder" repo)))
      (cl-letf (((symbol-function 'make-process)
                 (lambda (&rest _) (error "Owned check launch failure"))))
        (ogent-task-tests--wait record))
      (should (equal "failed" (plist-get record :status)))
      (should (equal "not run" (plist-get record :checks)))
      (should (string-match-p "Owned check launch failure"
                              (ogent-task-tests--contents (ogent-task--file record "checks.log")))))))

(ert-deftest ogent-task-hunk-feedback-revises-the-same-worktree ()
  "A hunk comment drives another real run and produces a revised reviewable patch."
  (save-window-excursion
    (ogent-task-tests--with-repo
      (let ((record (ogent-task-delegate "coder" repo)))
	(ogent-task-tests--wait record)
	(switch-to-buffer source)
	(ogent-task-review)
	(unwind-protect
            (progn
              (goto-char (point-min)) (search-forward "@@")
              (ogent-task-comment "Better please")
              (should (string-match-p "Better please" (ogent-task--feedback (plist-get record :file))))
              (let ((revised (ogent-task-patch-revise)))
		(should (string-match-p "State: running" (buffer-string)))
		(ogent-task-tests--wait revised)
		(should (equal (plist-get record :worktree) (plist-get revised :worktree)))
		(should (string-match-p "+better"
					(ogent-task-tests--contents (ogent-task--file revised "patch.diff"))))
		(should (equal "" (ogent-task--feedback (plist-get record :file))))))
          (kill-buffer (current-buffer)))))))

(ert-deftest ogent-task-review-survives-restart-and-keeps-focus-on-completion ()
  "Stored records reopen without live state and a background completion keeps focus."
  (save-window-excursion
    (ogent-task-tests--with-repo
      (let ((record (ogent-task-delegate "coder" repo))
            (other (generate-new-buffer " *other-work*")))
	(unwind-protect
            (progn
              (switch-to-buffer other) (insert "Still editing.")
              (ogent-task-tests--wait record)
              (should (eq (window-buffer (selected-window)) other))
              (clrhash ogent-task--active)
              (switch-to-buffer source)
              (ogent-task-review)
              (should (string-match-p "Checks: not run" (buffer-string)))
              (should (string-match-p "diff --git" (buffer-string)))
              (let ((overriding-terminal-local-map nil) (overriding-local-map nil))
		(call-interactively (key-binding (kbd "q"))))
              (should (eq (current-buffer) source)))
          (kill-buffer other))))))

(ert-deftest ogent-task-workspace-override-changes-prompt-and-cli-invocation ()
  "Runner plans use the same override for context, command arguments and cwd."
  (ogent-task-tests--with-repo
    (let* ((snapshot (ogent-task--snapshot repo (expand-file-name "snapshot" dir)))
           (worktree (plist-get snapshot :worktree))
           (plan (ogent-armory-runner-plan root "coder" :workspace worktree :instruction "Do it.")))
      (should (equal (file-name-as-directory worktree) (plist-get plan :workspace)))
      (should (member (file-name-as-directory worktree) (plist-get plan :args)))
      (should (string-match-p (regexp-quote worktree) (plist-get plan :prompt))))))

(ert-deftest ogent-task-conversation-continue-and-retry-keep-worktree ()
  "Use the persisted worktree for continuation, retry and direct replanning."
  (ogent-task-tests--with-repo
    (let* ((record (ogent-task-delegate "coder" repo))
           (id (plist-get record :conversation))
           (worktree (file-name-as-directory (plist-get record :worktree)))
           (file (ogent-armory-conversation-file root id))
           plans)
      (ogent-task-tests--wait record)
      (should (equal worktree (plist-get (ogent-armory-conversation-read root id)
                                         :task-worktree)))
      (with-temp-buffer
        (ogent-armory-conversation-mode)
        (setq-local ogent-armory-conversation--root root
                    ogent-armory-conversation--file file)
        (cl-letf (((symbol-function 'read-string) (lambda (&rest _) "Try again"))
                  ((symbol-function 'ogent-armory-runner-start)
                   (lambda (plan) (push plan plans))))
          (ogent-armory-conversation-continue "Continue")
          (ogent-armory-conversation-retry)
          (ogent-armory-ui--retry-session root (list :agent "coder" :path file))))
      (should (= 3 (length plans)))
      (push (ogent-armory-runner-plan root "coder" :conversation-id id :workspace repo)
            plans)
      (dolist (plan plans)
        (should (equal id (plist-get plan :conversation-id)))
        (should (equal worktree (plist-get plan :workspace)))
        (should (equal "org-todo" (plist-get plan :trigger)))
        (should (string-match-p (regexp-quote worktree) (plist-get plan :prompt))))
      (should (equal "old\n" (ogent-task-tests--contents (expand-file-name "value.txt" repo)))))))

(ert-deftest ogent-task-conversation-refuses-missing-worktree ()
  "Block task retries and continuations after the worktree disappears."
  (ogent-task-tests--with-repo
    (let* ((record (ogent-task-delegate "coder" repo))
           (id (plist-get record :conversation))
           (file (ogent-armory-conversation-file root id))
           started)
      (ogent-task-tests--wait record)
      (let ((plan (ogent-armory-runner-plan root "coder" :conversation-id id)))
        (ogent-task--git repo "worktree" "remove" "--force" (plist-get record :worktree))
        (should-error (ogent-armory-runner-start plan) :type 'user-error))
      (with-temp-buffer
        (setq-local ogent-armory-conversation--root root
                    ogent-armory-conversation--file file)
        (cl-letf (((symbol-function 'read-string) (lambda (&rest _) "Try again"))
                  ((symbol-function 'ogent-armory-runner-start)
                   (lambda (_plan) (setq started t))))
          (should-error (ogent-armory-conversation-continue "Continue") :type 'user-error)
          (should-error (ogent-armory-conversation-retry) :type 'user-error)
          (should-error (ogent-armory-runner-plan root "coder" :conversation-id id)
                        :type 'user-error)
          (make-directory (plist-get record :worktree))
          (should-error (ogent-armory-conversation-retry) :type 'user-error)
          (ogent-armory-conversation-update-properties
           root id '(("OGENT_TASK_WORKTREE" . "")))
          (should-error (ogent-armory-conversation-retry) :type 'user-error)
          (should-not started)))
      (should (equal "old\n" (ogent-task-tests--contents (expand-file-name "value.txt" repo)))))))

(ert-deftest ogent-task-retry-refuses-missing-conversation ()
  "Refuse a missing conversation even when the reader returns nil."
  (let* ((root (ogent-test--provision-store-directory 'task))
         (item '(:conversation-id "missing" :agent "coder" :job-id "job"))
         started)
    (cl-letf (((symbol-function 'ogent-armory-run-job)
               (lambda (&rest _) (setq started t))))
      (should-error (ogent-armory-ui--retry-session root item) :type 'user-error)
      (cl-letf (((symbol-function 'ogent-armory-conversation-read) #'ignore))
        (should-error (ogent-armory-ui--retry-session root item) :type 'user-error))
      (should-not started))))

(ert-deftest ogent-task-retry-reads-legacy-task-provenance ()
  "Refuse a legacy task without a conversation ID even from a sparse row."
  (let* ((root (ogent-test--provision-store-directory 'task))
         (path (expand-file-name "session.org" root))
         (worktree (expand-file-name "worktree" root))
         (row (list :agent "coder" :job-id "job" :path path))
         started)
    (make-directory worktree)
    (with-temp-file (expand-file-name ".git" worktree))
    (with-temp-file path
      (insert "* FAILED Task\n:PROPERTIES:\n:OGENT_AGENT: coder\n"
              ":OGENT_TRIGGER: org-todo\n:OGENT_TASK_WORKTREE: " worktree "\n:END:\n"))
    (let ((session (ogent-armory-read-session-file path)))
      (should (equal "org-todo" (plist-get session :trigger)))
      (should (equal worktree (plist-get session :task-worktree))))
    (cl-letf (((symbol-function 'ogent-armory-run-job)
               (lambda (&rest _) (setq started t))))
      (should-error (ogent-armory-ui--retry-session root row) :type 'user-error)
      (should-not started))))

(ert-deftest ogent-task-patch-actions-update-state-and-full-check-reader-returns ()
  "Review exposes real check output and applying immediately updates available actions."
  (save-window-excursion
    (ogent-task-tests--with-repo
      (let* ((ogent-task-check-command "printf 'full verification details\\n'")
             (record (ogent-task-delegate "coder" repo)))
	(ogent-task-tests--wait record)
	(switch-to-buffer source) (ogent-task-review)
	(let ((patch-buffer (current-buffer)))
          (unwind-protect
              (progn
		(should (string-match-p (regexp-quote repo) (buffer-string)))
		(let ((overriding-terminal-local-map nil) (overriding-local-map nil))
                  (call-interactively (key-binding (kbd "C-c C-v"))))
		(should (derived-mode-p 'ogent-task-check-output-mode))
		(should (string-match-p "full verification details" (buffer-string)))
		(should (string-match-p "Exit: 0" (buffer-string)))
		(let ((overriding-terminal-local-map nil) (overriding-local-map nil))
                  (call-interactively (key-binding (kbd "q"))))
		(should (eq (current-buffer) patch-buffer))
		(let ((overriding-terminal-local-map nil) (overriding-local-map nil))
                  (call-interactively (key-binding (kbd "C-c C-c"))))
		(should (string-match-p "State: applied" (buffer-string)))
		(should-not (string-match-p "C-c C-c apply" (buffer-string)))
		(goto-char (point-min)) (search-forward "@@")
		(should-error (ogent-task-comment "Too late") :type 'user-error)
		(should (equal "TODO" (with-current-buffer source (org-get-todo-state)))))
            (kill-buffer patch-buffer)
            (when-let* ((checks (get-buffer (format "*ogent-checks:%s*" (plist-get record :id)))))
              (kill-buffer checks))))))))

(ert-deftest ogent-task-patch-refresh-keeps-hunk-through-state-and-header-changes ()
  "Changing metadata keeps the exact diff line selected and terminal actions contextual."
  (save-window-excursion
    (ogent-task-tests--with-repo
      (let ((record (ogent-task-delegate "coder" repo)))
	(ogent-task-tests--wait record)
	(switch-to-buffer source) (ogent-task-review)
	(unwind-protect
            (progn
              (goto-char (point-min))
              (let ((overriding-terminal-local-map nil) (overriding-local-map nil))
                (call-interactively (key-binding (kbd "C-c C-n"))))
              (should (looking-at "@@"))
              (let ((first (point))
                    (overriding-terminal-local-map nil) (overriding-local-map nil))
                (call-interactively (key-binding (kbd "n")))
                (should (> (point) first))
                (call-interactively (key-binding (kbd "p")))
                (should (= (point) first))
                (should-error (ogent-task-patch-previous-hunk) :type 'user-error)
                (should (= (point) first)))
              (goto-char (point-min)) (search-forward "+new")
              (let ((location (get-text-property (point) 'ogent-task-location)))
		(ogent-task-patch-reject)
		(should (equal location (get-text-property (point) 'ogent-task-location)))
		(should (looking-back "+new" (line-beginning-position)))
		(should (string-match-p "Patch rejected" (buffer-string)))
		(should-not (string-match-p "C-c C-c apply" (buffer-string)))))
          (kill-buffer (current-buffer)))))))

(ert-deftest ogent-task-patch-running-empty-and-failed-check-states ()
  "A reader distinguishes active checks, actual failures and absent changes."
  (ogent-task-tests--with-repo
    (let ((record (ogent-task-delegate "coder" repo)))
      (ogent-task-tests--wait record)
      (with-temp-buffer
	(ogent-task-patch-mode)
	(setq-local ogent-task-patch--file (plist-get record :file))
	(plist-put record :status "checking")
	(plist-put record :checks "running")
	(plist-put record :check-exit "7")
	(ogent-task--write record)
	(ogent-task-patch-refresh)
	(should (string-match-p "C-c C-x cancel" (buffer-string)))
	(should-not (string-match-p "C-c C-c apply" (buffer-string)))
	(goto-char (point-min)) (search-forward "@@")
	(should-error (ogent-task-comment "Wait for the result") :type 'user-error)
	(ogent-task-check-output-mode)
	(setq-local ogent-task-patch--file (plist-get record :file))
	(ogent-task-check-output-refresh)
	(should (string-match-p "Checks are still running" (buffer-string)))
	(should (string-match-p "Exit: not available" (buffer-string)))
	(ogent-task-patch-mode)
	(setq-local ogent-task-patch--file (plist-get record :file))
	(plist-put record :status "check-failed")
	(plist-put record :checks "failed")
	(ogent-task--write record)
	(ogent-task-patch-refresh)
	(should (string-match-p "Checks failed" (buffer-string)))
	(with-temp-file (ogent-task--file record "patch.diff"))
	(ogent-task-patch-refresh)
	(should (string-match-p "no file changes" (buffer-string)))
	(should-not (string-match-p "C-c C-c apply" (buffer-string)))))))

(ert-deftest ogent-task-agent-failure-retains-partial-patch-and-real-exit ()
  "A failing owned agent preserves its proposed disk changes and an honest state."
  (ogent-task-tests--with-repo
    (with-temp-file ogent-armory-codex-executable
      (insert "#!/bin/sh\ncat >/dev/null\nprintf 'partial\\n' >value.txt\nexit 3\n"))
    (let ((record (ogent-task-delegate "coder" repo)))
      (ogent-task-tests--wait record)
      (should (equal "failed" (plist-get record :status)))
      (should (string-match-p "+partial"
                              (ogent-task-tests--contents (ogent-task--file record "patch.diff"))))
      (should (string-match-p "status 3"
                              (ogent-task-tests--contents (ogent-task--file record "checks.log"))))
      (should (equal "old\n" (ogent-task-tests--contents (expand-file-name "value.txt" repo)))))))

(ert-deftest ogent-task-cancels-actual-check-without-applying ()
  "Cancelling an asynchronous check terminates it and keeps its patch unapplied."
  (ogent-task-tests--with-repo
    (let* ((ogent-task-check-command "exec python3 -c 'import time; time.sleep(3)'")
           (record (ogent-task-delegate "coder" repo))
           (deadline (+ (float-time) 5)))
      (while (and (< (float-time) deadline)
                  (not (equal (plist-get record :status) "checking")))
	(accept-process-output nil 0.02))
      (should (equal "checking" (plist-get record :status)))
      (should (equal "running" (plist-get record :checks)))
      (with-temp-buffer
	(ogent-task-patch-mode)
	(setq-local ogent-task-patch--file (plist-get record :file))
	(ogent-task-patch-cancel)
	(should (string-match-p "State: cancelled" (buffer-string)))
	(should-not (string-match-p "C-c C-c apply" (buffer-string))))
      (ogent-task-tests--wait record)
      (should (equal "cancelled" (plist-get record :status)))
      (should (equal "cancelled" (plist-get record :checks)))
      (should-not (process-live-p (plist-get record :check-process)))
      (should (equal "old\n" (ogent-task-tests--contents (expand-file-name "value.txt" repo)))))))

(ert-deftest ogent-task-rejects-patch-and-does-not-rerun-completed-todo ()
  "Reject retains artifacts, blocks apply, and completed headings cannot delegate."
  (ogent-task-tests--with-repo
    (let ((record (ogent-task-delegate "coder" repo)))
      (should-error (ogent-task-delegate "coder" repo) :type 'user-error)
      (ogent-task-tests--wait record)
      (ogent-task-reject)
      (should (file-readable-p (ogent-task--file record "patch.diff")))
      (should-error (ogent-task-apply) :type 'user-error)
      (org-todo "DONE")
      (should-error (ogent-task-delegate "coder" repo) :type 'user-error))))

(provide 'ogent-task-tests)
;;; ogent-task-tests.el ends here
