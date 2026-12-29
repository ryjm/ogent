;;; ogent-task.el --- Delegate an Org TODO and review its patch -*- lexical-binding: t; -*-

;;; Commentary:
;; Attach isolated asynchronous Armory runs to ordinary Org headings.  Keep
;; original checkouts untouched until the user explicitly applies a patch.

;;; Code:

(require 'cl-lib)
(require 'diff-mode)
(require 'org)
(require 'org-id)
(require 'ogent-armory-conversations)
(require 'ogent-armory-runner)
(require 'ogent-file)
(require 'ogent-workbench)

(defgroup ogent-task nil
  "Work delegated from Org TODOs."
  :group 'ogent)

(defcustom ogent-task-directory
  (expand-file-name "ogent/tasks/" user-emacs-directory)
  "Directory for task Org records and isolated Git worktrees."
  :type 'directory
  :group 'ogent-task)

(defcustom ogent-task-check-command nil
  "Shell command run after a delegated task finishes.
An inherited OGENT_CHECK property overrides this default.  Nil records
checks as not run.  Commands execute asynchronously in the task worktree."
  :type '(choice (const nil) string)
  :group 'ogent-task)

(defvar-local ogent-task-patch--file nil
  "Task record associated with this patch buffer.")

(defvar-local ogent-task-patch--record nil
  "Task record and digest of the patch displayed in this reader.")

(defvar ogent-task--active (make-hash-table :test #'equal)
  "Live task records, including their process and source marker.")

(defconst ogent-task--fields
  '(:id :title :workspace :worktree :baseline :root :agent :model :adapter
        :conversation :run-id :status :check :checks :check-exit :source :source-id
        :patch-digest :summary)
  "Durable string-valued task fields stored in Org properties.")

(defun ogent-task--property (key)
  "Return the Org property name for task KEY."
  (concat "OGENT_TASK_" (upcase (substring (symbol-name key) 1))))

(defun ogent-task--git (directory &rest args)
  "Run Git ARGS in DIRECTORY and return exact output or signal an error.
Bytes that are not UTF-8 stay raw; see `ogent-task--write-text'."
  (with-temp-buffer
    (let ((default-directory (file-name-as-directory directory))
          (coding-system-for-read 'utf-8-unix))
      (unless (zerop (apply #'process-file "git" nil t nil args))
        (user-error "Task Git operation failed: %s" (string-trim (buffer-string))))
      (buffer-string))))

(defun ogent-task--file (record name)
  "Return the path of artifact NAME beside RECORD."
  (expand-file-name name (file-name-directory (plist-get record :file))))

(defun ogent-task--write-text (file text)
  "Write TEXT atomically to FILE as UTF-8 and return the exact bytes.
Keep undecodable bytes in patches and check output unchanged."
  (let ((bytes (encode-coding-string text 'utf-8-unix))
        (coding-system-for-write 'no-conversion))
    (with-temp-buffer
      (set-buffer-multibyte nil)
      (insert bytes)
      (ogent-file-write-atomically file))
    bytes))

(defun ogent-task--source-heading (id &optional marker)
  "Return the heading matching ID, preferring MARKER when still valid."
  (when marker (goto-char marker))
  (if (string-empty-p (or id ""))
      (and marker (org-at-heading-p) (point))
    (cl-loop for property in '("ID" "ORG_ID")
             for pos = (if (and marker (org-at-heading-p)
                                (equal id (org-entry-get nil property)))
                           (point)
                         (org-find-property property id))
             when (and pos (equal id (org-entry-get pos property)))
             return pos)))

(defun ogent-task--write (record)
  "Persist RECORD without replacing its instruction or feedback."
  (let ((file (plist-get record :file)))
    (make-directory (file-name-directory file) t)
    (with-current-buffer (find-file-noselect file)
      (unless (derived-mode-p 'org-mode) (org-mode))
      (save-excursion
        (when (= (buffer-size) 0)
          (insert "#+title: " (plist-get record :title) "\n\n* "
                  (plist-get record :title) "\n\n** Task\n"
                  (ogent-workbench--src (plist-get record :instruction))
                  "\n** Review\n"
                  "[[file:patch.diff][Proposed changes]]\n"
                  "[[file:checks.log][Check output]]\n"
                  (if (plist-get record :conversation)
                      (concat "[[file:"
                              (org-link-escape
                               (ogent-armory-conversation-file
                                (plist-get record :root) (plist-get record :conversation)))
                              "][Conversation]]\n")
                    "")
                  (concat "[[id:" (plist-get record :source-id) "][Source TODO]]\n")
                  "\n** Feedback\n"))
        (goto-char (point-min))
        (org-next-visible-heading 1)
        (org-entry-put nil "OGENT_TASK_ATTEMPT"
                       (number-to-string (or (plist-get record :attempt) 0)))
        (dolist (key ogent-task--fields)
          (org-entry-put (point) (ogent-task--property key)
                         (or (plist-get record key) "")))
        (when-let* ((conversation (plist-get record :conversation)))
          (org-entry-put (point) "OGENT_CONVERSATION_FILE"
                         (ogent-armory-conversation-file
                          (plist-get record :root) conversation))))
      (save-buffer)))
  (when-let* ((marker (plist-get record :source-marker))
              (source (marker-buffer marker)))
    (with-current-buffer source
      (org-with-wide-buffer
       (let ((heading (ogent-task--source-heading (plist-get record :source-id) marker))
             (overlay (cl-find-if
                       (lambda (ov) (equal (overlay-get ov 'ogent-task)
                                           (plist-get record :id)))
                       (append (car (overlay-lists)) (cdr (overlay-lists))))))
         (if (not heading)
             (when overlay (delete-overlay overlay))
           (goto-char heading)
           (set-marker marker heading)
           (org-entry-put nil "OGENT_TASK_FILE" (plist-get record :file))
           (org-entry-put nil "OGENT_TASK_STATUS" (plist-get record :status))
           (let ((end (line-end-position)))
             (if overlay (move-overlay overlay end end)
               (setq overlay (make-overlay end end)))
             (overlay-put overlay 'ogent-task (plist-get record :id))
             (overlay-put overlay 'after-string
                          (propertize (concat "  [" (plist-get record :status)
                                              "; checks " (or (plist-get record :checks) "not run")
                                              "]") 'face 'shadow))))))))
  record)

(defun ogent-task--read (file)
  "Return the durable task at FILE, including its original instruction."
  (unless (file-readable-p file) (user-error "Task record was not found: %s" file))
  (with-current-buffer (find-file-noselect file)
    (save-excursion
      (goto-char (point-min))
      (org-next-visible-heading 1)
      (unless (org-entry-get (point) "OGENT_TASK_ID") (user-error "Not an ogent task"))
      (let ((record (list :file file :attempt
                          (string-to-number (or (org-entry-get nil "OGENT_TASK_ATTEMPT") "0")))))
        (dolist (key ogent-task--fields)
          (setq record (plist-put record key
                                  (org-entry-get (point) (ogent-task--property key)))))
        (plist-put record :instruction
                   (org-element-map (org-element-parse-buffer) 'src-block
		     (lambda (element)
		       (org-unescape-code-in-string (org-element-property :value element)))
		     nil t))
        (when-let* ((path (plist-get record :source))
                    (source (find-buffer-visiting path)))
          (with-current-buffer source
            (org-with-wide-buffer
             (when-let* ((heading (ogent-task--source-heading (plist-get record :source-id))))
               (plist-put record :source-marker (copy-marker heading))))))
        record))))

(defun ogent-task--current-file ()
  "Return the task record belonging to the current heading or patch."
  (or ogent-task-patch--file
      (when (derived-mode-p 'org-mode)
        (or (org-entry-get nil "OGENT_TASK_FILE" t)
            (when (org-entry-get nil "OGENT_TASK_ID" t) buffer-file-name)))
      (user-error "This heading has no delegated task")))

(defun ogent-task--remove-worktree (workspace worktree)
  "Remove an uncommitted WORKTREE from WORKSPACE without masking errors."
  (condition-case err
      (ogent-task--git workspace "worktree" "remove" "--force" worktree)
    (error (display-warning 'ogent-task (error-message-string err)))))

(defun ogent-task--snapshot (workspace directory)
  "Create a detached task worktree in DIRECTORY from WORKSPACE.
Include tracked disk edits; leave the original index and checkout untouched."
  (let* ((worktree (expand-file-name "worktree" directory))
         (snapshot (expand-file-name "snapshot.diff" directory))
         committed)
    (when (or (file-exists-p worktree) (file-symlink-p worktree))
      (user-error "Task worktree already exists"))
    (make-directory directory t)
    (ogent-task--write-text
     snapshot (ogent-task--git workspace "diff" "--binary" "HEAD"))
    (unwind-protect
        (progn
          (ogent-task--git workspace "worktree" "add" "--detach" worktree "HEAD")
          (unless (zerop (file-attribute-size (file-attributes snapshot)))
            (ogent-task--git worktree "apply" "--binary" snapshot))
          (ogent-task--git worktree "add" "--all")
          (setq committed
                (list :worktree worktree
                      :baseline (string-trim (ogent-task--git worktree "write-tree")))))
      (unless committed
        (ogent-task--remove-worktree workspace worktree)))))

(defun ogent-task--instruction (record &optional feedback)
  "Build the agent instruction from RECORD and optional FEEDBACK."
  (concat "Complete this task in your assigned isolated workspace:\n"
          (plist-get record :instruction)
          "\nMake the changes on disk. Keep changes focused. "
          "Do not change the original checkout or remove this worktree.\n"
          "Explain the result and any remaining decisions.\n"
          (when-let* ((check (plist-get record :check)))
            (unless (string-empty-p check)
              (concat "The requested verification command is: " check "\n")))
          feedback))

(defun ogent-task--start (record &optional feedback)
  "Start RECORD's Armory run, optionally incorporating FEEDBACK."
  (let ((file (plist-get record :file))
        (patch (ogent-task--file record "patch.diff"))
        (plan (ogent-armory-runner-plan
               (plist-get record :root) (plist-get record :agent)
               :workspace (plist-get record :worktree)
               :instruction (ogent-task--instruction record feedback)
               :conversation-id (plist-get record :conversation)
               :conversation-title (plist-get record :title)
               :model (plist-get record :model)
               :adapter-id (plist-get record :adapter)
               :trigger "org-todo"))
        committed)
    (unless (ogent-armory-runner--confirm plan)
      (user-error "Task run cancelled before dispatch"))
    (plist-put record :attempt (1+ (or (plist-get record :attempt) 0)))
    (plist-put record :run-id (org-id-new))
    (plist-put record :status "running")
    (plist-put record :checks "not run")
    (dolist (key '(:patch :diff :patch-digest :check-status :check-exit
                          :check-process :check-buffer :handle :summary))
      (plist-put record key nil))
    (unwind-protect
        (progn
          (when (file-exists-p patch) (delete-file patch))
          (ogent-task--write-text (ogent-task--file record "checks.log")
                                  "Checks not run: waiting for the agent result.\n")
          (let ((handle (ogent-task--dispatch record plan)))
            ;; Native dispatch may finalize synchronously and return its
            ;; state even when the initial request could not be sent.
            (when (and handle
                       (not (member (plist-get record :status) '("failed" "cancelled")))
                       (not (and (listp handle)
                                 (or (member (plist-get handle :status)
                                             '("failed" "cancelled" "unstarted"))
                                     (and (equal (plist-get record :status) "running")
                                          (plist-get handle :finished))))))
              (plist-put record :handle handle)
              (setq committed t)))
          record)
      (unless committed
        (when (eq record (gethash file ogent-task--active))
          (remhash file ogent-task--active))
        (unless (equal (plist-get record :status) "cancelled")
          (plist-put record :status "failed"))
        (ogent-task--write record)))))

(defun ogent-task--dispatch (record plan)
  "Register RECORD and start its confirmed PLAN."
  (plist-put record :conversation (plist-get plan :conversation-id))
  (plist-put record :model (or (plist-get plan :model) ""))
  (plist-put record :adapter (plist-get plan :adapter-id))
  (plist-put plan :org-task-run-id (plist-get record :run-id))
  (plist-put plan :org-task-attempt (plist-get record :attempt))
  (plist-put plan :org-task-file (plist-get record :file))
  (plist-put record :plan plan)
  (ogent-task--write record)
  (puthash (plist-get record :file) record ogent-task--active)
  (ogent-armory-runner-start plan))

;;;###autoload
(defun ogent-task-delegate (&optional agent directory)
  "Delegate the current Org TODO to AGENT in DIRECTORY's Git workspace.
Use inherited OGENT_WORKSPACE, OGENT_AGENT, OGENT_ARMORY and OGENT_CHECK
properties when present.  With no Armory, use the selected native model."
  (interactive)
  (unless (derived-mode-p 'org-mode) (user-error "Delegate an Org TODO heading"))
  (unless buffer-file-name (user-error "Save this Org file before delegating"))
  (org-back-to-heading t)
  (unless (member (org-get-todo-state) org-not-done-keywords)
    (user-error "Mark this heading TODO before delegating"))
  (when-let* ((previous (org-entry-get nil "OGENT_TASK_FILE")))
    (when (member (plist-get (ogent-task--read previous) :status)
                  '("running" "checking" "ready" "check-failed"))
      (user-error "This task already has a run or patch; review or revise it")))
  (let* ((source (current-buffer))
         (source-marker (point-marker))
         (title (org-get-heading t t t t))
         (source-id (org-id-get-create))
         (workspace (string-trim
                     (ogent-task--git
                      (or directory (org-entry-get nil "OGENT_WORKSPACE" t)
                          default-directory) "rev-parse" "--show-toplevel")))
         (id (org-id-new))
         (task-dir (expand-file-name id ogent-task-directory))
         (root (or (org-entry-get nil "OGENT_ARMORY" t)
                   (ogent-armory-find-root (or directory default-directory))))
         (slug (or agent (org-entry-get nil "OGENT_AGENT" t)))
         (check (or (org-entry-get nil "OGENT_CHECK" t) ogent-task-check-command))
         (instruction (buffer-substring-no-properties
                       (save-excursion (org-end-of-meta-data t) (point))
                       (save-excursion (org-end-of-subtree t t) (point))))
         record)
    (when (file-remote-p workspace) (user-error "Task worktrees require a local Git workspace"))
    (dolist (buffer (buffer-list))
      (when (and (not (eq buffer source)) (buffer-file-name buffer)
                 (file-in-directory-p (buffer-file-name buffer) workspace)
                 (buffer-modified-p buffer))
        (user-error "Save %s before taking the task snapshot" (buffer-name buffer))))
    (if root
        (setq slug (or slug (ogent-armory-runner--read-agent root)))
      (when slug (user-error "Set OGENT_ARMORY to use agent %s" slug))
      (setq root (expand-file-name "armory" task-dir) slug "editor")
      (ogent-armory-scaffold root "Org task" :create-editor nil)
      (ogent-armory-write-agent
       root (list :slug slug :name "Editor" :role "Complete the Org task"
                  :provider "gptel" :model (ogent-ui--model-id-or-default)
                  :workspace workspace :active t)
       "Work on the user's task. Preserve unrelated work."))
    (setq record
          (list :id id :file (expand-file-name "task.org" task-dir)
                :title title :workspace workspace :root root :agent slug
                :instruction (concat title "\n" instruction)
                :check (or check "") :source (or buffer-file-name "")
                :source-id source-id :source-marker source-marker))
    ;; Only the initial delegation owns a disposable worktree.  Revisions
    ;; must keep the user's existing worktree even when dispatch fails.
    (unwind-protect
        (progn
          (nconc record (ogent-task--snapshot workspace task-dir))
          (ogent-task--start record))
      (when (and (plist-get record :worktree) (not (plist-get record :handle)))
        (ogent-task--remove-worktree workspace (plist-get record :worktree))))
    (when (equal (plist-get record :status) "running")
      (message "ogent: %s is running; keep working, then review from this heading" title))
    record))

(defun ogent-task--collect (record)
  "Save RECORD's proposed patch relative to its initial snapshot."
  (let ((worktree (plist-get record :worktree)))
    (ogent-task--git worktree "add" "--all")
    (let* ((patch (ogent-task--git worktree "diff" "--cached" "--binary"
                                   (plist-get record :baseline)))
           (bytes (ogent-task--write-text (ogent-task--file record "patch.diff") patch)))
      (plist-put record :patch-digest (secure-hash 'sha256 bytes)))))

(defun ogent-task--patch-bytes (record)
  "Return the literal patch bytes for RECORD, or nil if missing."
  (let ((file (ogent-task--file record "patch.diff")))
    (when (file-regular-p file)
      (with-temp-buffer
        (set-buffer-multibyte nil)
        (insert-file-contents-literally file)
        (buffer-string)))))

(defun ogent-task--complete (record)
  "Collect RECORD's patch and publish its final review state."
  (condition-case err
      (progn
        (ogent-task--collect record)
        (ogent-task--write record)
        (remhash (plist-get record :file) ogent-task--active)
        (message "ogent: %s — %s" (plist-get record :title) (plist-get record :status)))
    (error
     (plist-put record :status "failed")
     (ogent-task--write record)
     (remhash (plist-get record :file) ogent-task--active)
     (message "ogent: task result could not be collected: %s" (error-message-string err)))))

(defun ogent-task--current-run-p (record plan status)
  "Check that RECORD and PLAN own the task on disk in phase STATUS."
  (let ((file (plist-get record :file))
        (run-id (plist-get plan :org-task-run-id)))
    (and run-id (equal run-id (plist-get record :run-id))
         (integerp (plist-get record :attempt))
         (equal (plist-get plan :org-task-attempt) (plist-get record :attempt))
         (eq record (gethash file ogent-task--active))
         (file-readable-p file)
         ;; A visiting buffer can still contain an earlier session's run.
         (with-temp-buffer
           (insert-file-contents file)
           (delay-mode-hooks (org-mode))
           (goto-char (point-min))
           (org-next-visible-heading 1)
           (and (equal (number-to-string (plist-get record :attempt))
                       (org-entry-get nil "OGENT_TASK_ATTEMPT"))
                (equal run-id (org-entry-get nil "OGENT_TASK_RUN-ID"))
                (equal status (org-entry-get nil "OGENT_TASK_STATUS")))))))

(defun ogent-task--awaiting-input-p (record)
  "Return non-nil when RECORD's conversation requests clarification."
  (let ((conversation (ogent-armory-conversation-read
                       (plist-get record :root) (plist-get record :conversation))))
    (or (plist-get conversation :awaiting-input)
        (member (plist-get conversation :status) '("awaiting-input" "needs-clarification")))))

(defun ogent-task--check-finished (record plan process buffer)
  "Settle RECORD for PLAN when PROCESS exits, then release its output BUFFER."
  (unwind-protect
      (when (and (not (plist-get record :cancelling))
                 (ogent-task--current-run-p record plan "checking"))
        (let ((exit (process-exit-status process)))
          (plist-put record :check-exit (number-to-string exit))
          (condition-case err
              (progn
                (ogent-task--write-text
                 (ogent-task--file record "checks.log")
                 (concat "$ " (plist-get record :check) "\n\n"
                         (with-current-buffer buffer (buffer-string))))
                (plist-put record :checks (if (zerop exit) "passed" "failed"))
                (plist-put record :status (if (zerop exit) "ready" "check-failed")))
            ((error quit)
             (plist-put record :checks "failed")
             (plist-put record :status "failed")
             (message "ogent: cannot save check output: %s" (error-message-string err))))
          (ogent-task--complete record)))
    (when (buffer-live-p buffer) (kill-buffer buffer))))

(defun ogent-task--finished (plan exit-status)
  "Collect the delegated PLAN after its agent exits with EXIT-STATUS."
  (when-let* ((file (plist-get plan :org-task-file))
              (record (gethash file ogent-task--active))
              ((ogent-task--current-run-p record plan "running")))
    (condition-case err
        (let ((check (plist-get record :check)))
          (cond
           ((or (plist-get record :cancelling) (plist-get plan :cancelled))
            (plist-put record :status "cancelled")
            (ogent-task--write-text (ogent-task--file record "checks.log")
                                    "Checks not run: agent run cancelled.\n")
            (ogent-task--complete record))
           ((not (zerop exit-status))
            (plist-put record :status "failed")
            (ogent-task--write-text
             (ogent-task--file record "checks.log")
             (format "Checks not run: agent exited with status %d.\n" exit-status))
            ;; A synchronous dispatch failure has no new work to collect.
            (when (plist-get record :handle) (ogent-task--complete record)))
           ((ogent-task--awaiting-input-p record)
            (plist-put record :status "awaiting-input")
            (ogent-task--write-text (ogent-task--file record "checks.log")
                                    "Checks not run: agent needs clarification.\n")
            (ogent-task--complete record))
           ((string-empty-p (or check ""))
            (plist-put record :status "ready")
            (ogent-task--write-text
             (ogent-task--file record "checks.log")
             "Checks not run: set OGENT_CHECK on the task or its parent.\n")
            (ogent-task--complete record))
           (t
            (plist-put record :status "checking")
            (plist-put record :checks "running")
            (ogent-task--write record)
            (let ((default-directory (file-name-as-directory (plist-get record :worktree)))
                  (buffer (generate-new-buffer " *ogent-task-check*")))
              (plist-put record :check-buffer buffer)
              (plist-put
               record :check-process
               (make-process
                :name "ogent-task-check" :buffer buffer
                :command (list shell-file-name shell-command-switch check)
                :coding 'utf-8-unix
                :connection-type 'pipe :noquery t
                :sentinel
                (lambda (process _event)
                  (unless (process-live-p process)
                    (ogent-task--check-finished record plan process buffer)))))))))
      (error
       (plist-put record :status "failed")
       (when-let* ((buffer (plist-get record :check-buffer)))
         (when (buffer-live-p buffer) (kill-buffer buffer)))
       (when (equal (plist-get record :checks) "running")
         (plist-put record :checks "not run")
         (ignore-errors
           (ogent-task--write-text
            (ogent-task--file record "checks.log")
            (concat "Checks could not start: " (error-message-string err) "\n"))))
       (ogent-task--write record)
       (remhash file ogent-task--active)
       (message "ogent: task completion failed: %s" (error-message-string err))))))

(defun ogent-task-comment (&optional note)
  "Attach NOTE to the current delegated patch hunk."
  (interactive)
  (unless ogent-task-patch--file (user-error "Open the task patch first"))
  (let ((status (plist-get (ogent-task--read ogent-task-patch--file) :status)))
    (when (member status '("running" "checking" "applied"))
      (user-error "Task is %s; comments require a completed unapplied patch" status)))
  (let* ((file ogent-task-patch--file)
         (hunk (save-excursion
                 (diff-beginning-of-hunk)
                 (let* ((start (point))
                        (header (save-excursion
                                  (diff-beginning-of-file)
                                  (let ((begin (point)))
                                    (re-search-forward "^@@" start t)
                                    (buffer-substring-no-properties begin (line-beginning-position))))))
                   (diff-end-of-hunk)
                   (concat header (buffer-substring-no-properties start (point))))))
         (comment (or note (read-string "Hunk comment: "))))
    (when (string-empty-p (string-trim comment)) (user-error "Comment is empty"))
    (with-current-buffer (find-file-noselect file)
      (save-excursion
        (goto-char (point-max))
        (insert "\n*** OPEN Hunk comment\n")
        (forward-line -1)
        (org-entry-put (point) "OGENT_FEEDBACK_STATUS" "open")
        (org-end-of-meta-data t)
        (insert (ogent-workbench--src comment) (ogent-workbench--src hunk)))
      (save-buffer))
    (message "ogent: hunk comment saved; add more, then revise the patch")))

(defun ogent-task--feedback (file)
  "Return all open hunk comments at FILE with their exact patch context."
  (with-current-buffer (find-file-noselect file)
    (let (comments)
      (org-map-entries
       (lambda ()
         (when (equal (org-entry-get (point) "OGENT_FEEDBACK_STATUS") "open")
           (push (buffer-substring-no-properties
                  (point) (save-excursion (org-end-of-subtree t t) (point))) comments)))
       nil 'file)
      (mapconcat #'identity (nreverse comments) "\n"))))

;;;###autoload
(defun ogent-task-revise (&optional instruction)
  "Revise the task patch using its hunk comments and INSTRUCTION."
  (interactive)
  (let* ((file (ogent-task--current-file))
         (record (ogent-task--read file))
         (feedback (ogent-task--feedback file)))
    (when (member (plist-get record :status) '("running" "checking" "applied"))
      (user-error "Task is %s; review its current result first" (plist-get record :status)))
    (when (and (string-empty-p feedback) (null instruction))
      (setq instruction (read-string "Revision: ")))
    (let ((checks (ogent-task--file record "checks.log")))
      (setq record
            (ogent-task--start
             record
             (concat "\nRevise your current patch using this feedback:\n" feedback
                     (when instruction (concat "\n" instruction))
                     (when (file-readable-p checks)
                       (concat "\nActual verification output:\n"
                               (with-temp-buffer
                                 (insert-file-contents checks nil 0 20000)
                                 (buffer-string))))))))
    (when (and (plist-get record :handle)
               (member (plist-get record :status)
                       '("running" "checking" "ready" "check-failed" "awaiting-input")))
      (with-current-buffer (find-file-noselect file)
        (org-map-entries
         (lambda ()
           (when (equal (org-entry-get nil "OGENT_FEEDBACK_STATUS") "open")
             (org-entry-put nil "OGENT_FEEDBACK_STATUS" "submitted"))) nil 'file)
        (save-buffer)))
    record))

(defun ogent-task--verified-patch (record expected-digest)
  "Check RECORD and EXPECTED-DIGEST against the patch and return its bytes."
  (let* ((bytes (or (ogent-task--patch-bytes record)
                    (user-error "Task patch.diff is missing")))
         (digest (secure-hash 'sha256 bytes))
         (recorded (plist-get record :patch-digest))
         (review (or ogent-task-patch--record
                     (cl-loop for buffer in (buffer-list)
                              for view = (buffer-local-value 'ogent-task-patch--record buffer)
                              when (equal (plist-get view :file) (plist-get record :file))
                              return view)))
         (reviewed (plist-get review :review-digest)))
    (when (string-empty-p bytes)
      (user-error "This task has no proposed file changes"))
    (when (string-empty-p (or recorded "")) (setq recorded nil))
    (unless (or expected-digest recorded reviewed)
      (user-error "Review the task patch before applying it"))
    (when review
      (dolist (key '(:id :file :workspace :baseline))
        (unless (equal (plist-get review key) (plist-get record key))
          (user-error "Task target changed; refresh the review"))))
    (dolist (expected (list expected-digest recorded reviewed))
      (when (and expected (not (equal expected digest)))
        (user-error "Task patch.diff changed; refresh and review it again")))
    bytes))

(defun ogent-task--apply-bytes (workspace bytes &rest args)
  "Run Git apply in WORKSPACE with verified BYTES and ARGS."
  (with-temp-buffer
    (let ((default-directory (file-name-as-directory workspace))
          (coding-system-for-write 'no-conversion))
      (unless (zerop (apply #'call-process-region bytes nil "git" nil t nil "apply" args))
        (user-error "Task Git operation failed: %s" (string-trim (buffer-string))))
      (buffer-string))))

;;;###autoload
(defun ogent-task-apply (&optional expected-digest)
  "Apply the reviewed patch after checking its optional EXPECTED-DIGEST."
  (interactive)
  (let* ((record (ogent-task--read (ogent-task--current-file)))
         (workspace (plist-get record :workspace))
         bytes paths buffers skipped)
    (when (member (plist-get record :status) '("running" "checking" "applied" "cancelled" "rejected"))
      (user-error "Task is %s; no patch can be applied" (plist-get record :status)))
    (unless (and workspace (file-name-absolute-p workspace)
                 (not (file-remote-p workspace)) (file-directory-p workspace))
      (user-error "Task workspace is unavailable: %s" workspace))
    (setq bytes (ogent-task--verified-patch record expected-digest)
          paths (split-string (ogent-task--apply-bytes workspace bytes "--numstat" "-z")
                              "\0" t))
    (unless paths (user-error "This task has no proposed file changes"))
    (dolist (row paths)
      (unless (string-match "\t[^\t]*\t" row) (user-error "Unsupported patch file record"))
      (let ((path (expand-file-name (substring row (match-end 0)) workspace)))
        (when-let* ((buffer (find-buffer-visiting path)))
          (when (buffer-modified-p buffer)
            (user-error "Save or undo changes in %s before applying this patch" (buffer-name buffer)))
          (push buffer buffers))))
    (ogent-task--apply-bytes workspace bytes "--check" "--binary")
    (ogent-task--apply-bytes workspace bytes "--binary")
    (plist-put record :status "applied")
    (ogent-task--write record)
    (dolist (buffer buffers)
      (when (buffer-live-p buffer)
        (if (buffer-modified-p buffer)
            (progn
              (push (buffer-name buffer) skipped)
              (display-warning 'ogent-task
                               (format "Patch applied, kept unsaved changes in %s"
                                       (buffer-name buffer))))
          (condition-case err
              (with-current-buffer buffer (revert-buffer t t))
            (error
             (display-warning 'ogent-task
                              (format "Patch applied, could not revert %s: %s"
                                      (buffer-name buffer) (error-message-string err))))))))
    (when skipped
      (user-error "Patch applied on disk, kept unsaved changes in %s"
                  (string-join skipped ", ")))
    (message "ogent: patch applied; review your task before marking it DONE")))

;;;###autoload
(defun ogent-task-reject ()
  "Reject the current task patch while retaining its record and artifacts."
  (interactive)
  (let ((record (ogent-task--read (ogent-task--current-file))))
    (when (member (plist-get record :status) '("running" "checking" "applied"))
      (user-error "Task is %s; cancel active work before rejecting" (plist-get record :status)))
    (plist-put record :status "rejected")
    (ogent-task--write record)
    (message "ogent: patch rejected; the original checkout is unchanged")))

(defun ogent-task--stop (record)
  "Stop RECORD's local check or agent and return non-nil on success."
  ;; Both process deletion and runner stop can finish synchronously.
  (plist-put record :cancelling t)
  (unwind-protect
      (if (equal (plist-get record :status) "checking")
          (let ((process (plist-get record :check-process)))
            (when (and (processp process) (process-live-p process))
              (delete-process process)
              (when (process-live-p process) (user-error "Task check did not stop"))
              (plist-put record :checks "cancelled")
              t))
        (and (plist-get record :handle)
             (ogent-armory-runner-stop-conversation
              (plist-get record :root) (plist-get record :conversation))))
    (plist-put record :cancelling nil)))

;;;###autoload
(defun ogent-task-cancel (&optional force)
  "Cancel the heading's active run or check, preserving its artifacts.
With prefix argument FORCE, mark an orphaned task as failed if no
local stop can be confirmed.  Its process may still be running."
  (interactive "P")
  (let* ((file (ogent-task--current-file))
         (active (gethash file ogent-task--active))
         (record (or active (ogent-task--read file)))
         (plan (plist-get record :plan))
         (status (plist-get record :status)))
    (unless (member status '("running" "checking"))
      (user-error "Task is not running; reject its patch to leave it unapplied"))
    (when (and active (not (ogent-task--current-run-p record plan status)))
      (user-error "This Emacs does not own the current task attempt"))
    (cond
     ((and active (ogent-task--stop record))
      ;; The runner may already have finalized cancellation synchronously.
      (when (ogent-task--current-run-p record plan status)
        (plist-put record :status "cancelled")
        (ogent-task--complete record)))
     ((not force)
      (user-error "No confirmed local stop.  Use a prefix argument to abandon the task"))
     (t
      (let ((summary "Task abandoned without confirmation that the local process stopped."))
        (plist-put record :status "failed")
        (plist-put record :summary summary)
        (when (equal status "checking") (plist-put record :checks "unknown"))
        (ogent-task--write record)
        (remhash file ogent-task--active)
        (message "ogent: %s" summary))))))

(add-hook 'ogent-armory-runner-finished-hook #'ogent-task--finished)

(provide 'ogent-task)
;;; ogent-task.el ends here
