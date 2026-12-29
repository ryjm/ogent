;;; ogent-armory-conversations.el --- Org Armory conversations -*- lexical-binding: t; -*-

;;; Commentary:
;; Canonical Org-backed conversation records for Armory-style task runs.

;;; Code:

(require 'cl-lib)
(require 'org)
(require 'seq)
(require 'subr-x)
(require 'ogent-armory)
(require 'ogent-file)

(defgroup ogent-armory-conversations nil
  "Org-native Armory conversation records."
  :group 'ogent-armory)

(defconst ogent-armory-conversations--index-file "index.org"
  "File name for a canonical conversation index.")

(defconst ogent-armory-conversations--events-file "events.org"
  "File name for a canonical conversation event log.")

(defconst ogent-armory-conversations--session-file "session.org"
  "File name for a canonical conversation session handle.")

(defun ogent-armory-conversations-directory (directory)
  "Return the canonical conversations directory under DIRECTORY."
  (expand-file-name ".agents/.conversations"
                    (ogent-armory--directory directory)))

(defun ogent-armory-conversation-directory (directory conversation-id)
  "Return the directory for CONVERSATION-ID under DIRECTORY."
  (expand-file-name conversation-id
                    (ogent-armory-conversations-directory directory)))

(defun ogent-armory-conversation-file (directory conversation-id)
  "Return the index Org file for CONVERSATION-ID under DIRECTORY."
  (expand-file-name ogent-armory-conversations--index-file
                    (ogent-armory-conversation-directory
                     directory conversation-id)))

(defun ogent-armory-conversation-turns-directory (directory conversation-id)
  "Return the turn directory for CONVERSATION-ID under DIRECTORY."
  (expand-file-name "turns"
                    (ogent-armory-conversation-directory
                     directory conversation-id)))

(defun ogent-armory-conversation-attachments-directory
    (directory conversation-id)
  "Return the attachments directory for CONVERSATION-ID under DIRECTORY."
  (expand-file-name "attachments"
                    (ogent-armory-conversation-directory
                     directory conversation-id)))

(defun ogent-armory-conversation-pending-directory (directory pending-id)
  "Return pending conversation directory PENDING-ID under DIRECTORY."
  (expand-file-name pending-id
                    (expand-file-name
                     "_pending"
                     (ogent-armory-conversations-directory directory))))

(defun ogent-armory-conversation-pending-attachments-directory
    (directory pending-id)
  "Return pending attachments directory PENDING-ID under DIRECTORY."
  (expand-file-name "attachments"
                    (ogent-armory-conversation-pending-directory
                     directory pending-id)))

(defun ogent-armory-conversation-artifacts-file (directory conversation-id)
  "Return the artifacts Org file for CONVERSATION-ID under DIRECTORY."
  (expand-file-name "artifacts.org"
                    (ogent-armory-conversation-directory
                     directory conversation-id)))

(defun ogent-armory-conversation-events-file (directory conversation-id)
  "Return the events Org file for CONVERSATION-ID under DIRECTORY."
  (expand-file-name ogent-armory-conversations--events-file
                    (ogent-armory-conversation-directory
                     directory conversation-id)))

(defun ogent-armory-conversation-session-file (directory conversation-id)
  "Return the session Org file for CONVERSATION-ID under DIRECTORY."
  (expand-file-name ogent-armory-conversations--session-file
                    (ogent-armory-conversation-directory
                     directory conversation-id)))

(defun ogent-armory-conversations--new-id ()
  "Return a filesystem-safe generated conversation id."
  (format "%s-%06x"
          (format-time-string "%Y%m%dT%H%M%S")
          (random #x1000000)))

(defun ogent-armory-conversation-stage-attachments (directory files)
  "Copy FILES into a pending attachment folder under DIRECTORY."
  (let* ((pending-id (ogent-armory-conversations--new-id))
         (target-dir (ogent-armory-conversation-pending-attachments-directory
                      directory pending-id))
         (staged nil))
    (make-directory target-dir t)
    (dolist (file files)
      (unless (file-readable-p file)
        (user-error "Attachment not readable: %s" file))
      (let ((target (ogent-armory--unique-file
                     (expand-file-name (file-name-nondirectory file)
                                       target-dir))))
        (copy-file file target)
        (push target staged)))
    (list :pending-id pending-id
          :attachment-paths (nreverse staged))))

(defun ogent-armory-conversation-finalize-attachments
    (directory pending-id conversation-id)
  "Move PENDING-ID attachments into CONVERSATION-ID under DIRECTORY."
  (let ((source-dir (ogent-armory-conversation-pending-attachments-directory
                     directory pending-id))
        (target-dir (ogent-armory-conversation-attachments-directory
                     directory conversation-id))
        (attachments nil))
    (when (file-directory-p source-dir)
      (make-directory target-dir t)
      (dolist (file (directory-files source-dir t directory-files-no-dot-files-regexp))
        (when (file-regular-p file)
          (let ((target (ogent-armory--unique-file
                         (expand-file-name (file-name-nondirectory file)
                                           target-dir))))
            (rename-file file target)
            (push (file-relative-name target directory) attachments))))
      (let ((pending-root (ogent-armory-conversation-pending-directory
                           directory pending-id)))
        (when (file-directory-p pending-root)
          (delete-directory pending-root t))))
    (nreverse attachments)))

(defun ogent-armory-conversations--list-property (value)
  "Return VALUE as a list suitable for a multivalue property."
  (cond
   ((listp value) value)
   ((stringp value) (ogent-armory--tags-from-string value))
   (t (list (format "%s" value)))))

(defun ogent-armory-conversations--number-property (value)
  "Return VALUE as a number, or nil when blank."
  (when-let* ((text (ogent-armory--blank-to-nil value)))
    (string-to-number text)))

(defun ogent-armory-conversations--status (value)
  "Return VALUE normalized for canonical conversation status."
  (let ((status (downcase (or value ""))))
    (pcase status
      ((or "done" "completed" "success" "succeeded") "done")
      ((or "failed" "error") "failed")
      ((or "awaiting-input" "awaiting_input" "needs-reply") "awaiting-input")
      ((or "archive" "archived") "archived")
      ((or "cancelled" "canceled") "cancelled")
      ("" "idle")
      (_ status))))

(defun ogent-armory-conversations--legacy-status (status)
  "Return canonical status from legacy session STATUS."
  (pcase (upcase (or status ""))
    ("DONE" "done")
    ("FAILED" "failed")
    ("TODO" "idle")
    (_ (ogent-armory-conversations--status status))))

(defun ogent-armory-conversations--turn-file
    (directory conversation-id turn role)
  "Return the turn file under DIRECTORY for CONVERSATION-ID, TURN, and ROLE."
  (expand-file-name
   (format "%03d-%s.org" turn role)
   (ogent-armory-conversation-turns-directory directory conversation-id)))

(defun ogent-armory-conversations--parse-turn-file-name (name)
  "Return plist metadata parsed from turn file NAME."
  (when (string-match "\\`\\([0-9]\\{3,\\}\\)-\\(user\\|agent\\)\\.org\\'" name)
    (list :turn (string-to-number (match-string 1 name))
          :role (match-string 2 name))))

(defun ogent-armory-conversations--role-sort-value (role)
  "Return sort value for ROLE."
  (if (equal role "user") 0 1))

(defun ogent-armory-conversations--format-index (conversation)
  "Return CONVERSATION formatted as an Org index record."
  (let* ((id (or (plist-get conversation :id)
                 (ogent-armory-conversations--new-id)))
         (title (or (plist-get conversation :title) id))
         (status (ogent-armory-conversations--status
                  (or (plist-get conversation :status) "idle"))))
    (concat
     (format "#+title: %s\n\n" title)
     (format "* %s\n" title)
     (ogent-armory--format-properties
      `(("OGENT_CONVERSATION" . t)
        ("OGENT_CONVERSATION_ID" . ,id)
        ("OGENT_AGENT" . ,(plist-get conversation :agent))
        ("OGENT_ARMORY_PATH" . ,(plist-get conversation :armory-path))
        ("OGENT_TITLE" . ,title)
        ("OGENT_TRIGGER" . ,(or (plist-get conversation :trigger) "manual"))
        ("OGENT_TASK_WORKTREE" . ,(plist-get conversation :task-worktree))
        ("OGENT_STATUS" . ,status)
        ("OGENT_STARTED_AT" . ,(plist-get conversation :started))
        ("OGENT_COMPLETED_AT" . ,(plist-get conversation :completed))
        ("OGENT_LAST_ACTIVITY_AT" . ,(plist-get conversation :last-activity))
        ("OGENT_EXIT_CODE" . ,(plist-get conversation :exit-code))
        ("OGENT_JOB_ID" . ,(plist-get conversation :job-id))
        ("OGENT_JOB_NAME" . ,(plist-get conversation :job-name))
        ("OGENT_SCHEDULED_AT" . ,(plist-get conversation :scheduled-at))
        ("OGENT_SCHEDULED_KEY" . ,(plist-get conversation :scheduled-key))
        ("OGENT_PROVIDER" . ,(plist-get conversation :provider))
        ("OGENT_ADAPTER" . ,(plist-get conversation :adapter))
        ("OGENT_MODEL" . ,(plist-get conversation :model))
        ("OGENT_EFFORT" . ,(plist-get conversation :effort))
        ("OGENT_RUNTIME_MODE" . ,(plist-get conversation :runtime-mode))
        ("OGENT_CONTEXT_WINDOW" . ,(plist-get conversation :context-window))
        ("OGENT_TOKENS_INPUT" . ,(plist-get conversation :tokens-input))
        ("OGENT_TOKENS_OUTPUT" . ,(plist-get conversation :tokens-output))
        ("OGENT_TOKENS_CACHE" . ,(plist-get conversation :tokens-cache))
        ("OGENT_TOKENS_TOTAL" . ,(plist-get conversation :tokens-total))
        ("OGENT_MENTIONS" . ,(plist-get conversation :mentioned-paths))
        ("OGENT_SKILLS" . ,(plist-get conversation :skills))
        ("OGENT_ATTACHMENTS" . ,(plist-get conversation :attachment-paths))
        ("OGENT_ARTIFACTS" . ,(plist-get conversation :artifact-paths))
        ("OGENT_DURATION" . ,(plist-get conversation :duration))
        ("OGENT_SUMMARY" . ,(plist-get conversation :summary))
        ("OGENT_CONTEXT_SUMMARY" . ,(plist-get conversation :context-summary))
        ("OGENT_AWAITING_INPUT" . ,(plist-get conversation :awaiting-input))
        ("OGENT_ARCHIVED" . ,(plist-get conversation :archived))
        ("OGENT_TITLE_PINNED" . ,(plist-get conversation :title-pinned))
        ("OGENT_BOARD_ORDER" . ,(plist-get conversation :board-order))
        ("OGENT_MUTED" . ,(plist-get conversation :muted))
        ("OGENT_ERROR_KIND" . ,(plist-get conversation :error-kind))
        ("OGENT_ERROR_HINT" . ,(plist-get conversation :error-hint))
        ("OGENT_ERROR_RETRY_AFTER" . ,(plist-get conversation :error-retry-after))
        ("OGENT_LAST_RESUME_RESULT" . ,(plist-get conversation :last-resume-result))
        ("OGENT_PARENT_TASK" . ,(plist-get conversation :parent-task))
        ("OGENT_TRIGGERING_AGENT" . ,(plist-get conversation :triggering-agent))
        ("OGENT_SPAWN_DEPTH" . ,(plist-get conversation :spawn-depth))
        ("OGENT_ACTIONS_PROPOSED_AT" . ,(plist-get conversation :actions-proposed-at))))
     "\n")))

(defvar ogent-armory-conversations--checkpoint nil
  "Function to preserve each file touched by a multi-file operation.")

(defun ogent-armory-conversations--write-atomically (file &optional content)
  "Replace FILE with CONTENT or the current buffer and invalidate its cache."
  (when ogent-armory-conversations--checkpoint
    (funcall ogent-armory-conversations--checkpoint file))
  (let ((coding-system-for-write 'utf-8-unix))
    (if content
        (with-temp-buffer
          (insert content)
          (ogent-file-write-atomically file))
      (ogent-file-write-atomically file)))
  (ogent-armory--invalidate-cache-for-file file))

(defun ogent-armory-conversation-create (directory conversation)
  "Create CONVERSATION under DIRECTORY and return its index path.
CONVERSATION is a plist.  When `:id' is absent, generate one."
  (let* ((id (or (plist-get conversation :id)
                 (ogent-armory-conversations--new-id)))
         (conversation (plist-put (copy-sequence conversation) :id id))
         (file (ogent-armory-conversation-file directory id)))
    (make-directory (ogent-armory-conversation-turns-directory directory id) t)
    (make-directory (ogent-armory-conversation-attachments-directory
                     directory id)
                    t)
    (dolist (entry (list (cons (ogent-armory-conversation-artifacts-file directory id)
                               "Artifacts")
                         (cons (ogent-armory-conversation-events-file directory id)
                               "Events")
                         (cons (ogent-armory-conversation-session-file directory id)
                               "Session")))
      (unless (file-exists-p (car entry))
        (ogent-armory-conversations--write-atomically
         (car entry) (format "#+title: %s\n\n* %s\n" (cdr entry) (cdr entry)))))
    (ogent-armory-conversations--write-atomically
     file
     (ogent-armory-conversations--format-index conversation))
    file))

(defun ogent-armory-conversations--read-index-file (file &optional id)
  "Read conversation index FILE and return a plist.
ID is the fallback conversation id."
  (unless (file-readable-p file)
    (user-error "Armory conversation not found: %s" file))
  (with-temp-buffer
    (ogent-armory--insert-file file)
    (ogent-armory--org-mode)
    (let ((title (ogent-armory--first-heading-title)))
      (list
       :id (or (ogent-armory--blank-to-nil
                (org-entry-get nil "OGENT_CONVERSATION_ID"))
               id)
       :agent (ogent-armory--blank-to-nil
               (org-entry-get nil "OGENT_AGENT"))
       :armory-path (ogent-armory--blank-to-nil
                     (org-entry-get nil "OGENT_ARMORY_PATH"))
       :title (or (ogent-armory--blank-to-nil
                   (org-entry-get nil "OGENT_TITLE"))
                  title)
       :trigger (or (ogent-armory--blank-to-nil
                     (org-entry-get nil "OGENT_TRIGGER"))
                    "manual")
       :task-worktree (ogent-armory--blank-to-nil
                       (org-entry-get nil "OGENT_TASK_WORKTREE"))
       :status (ogent-armory-conversations--status
                (org-entry-get nil "OGENT_STATUS"))
       :started (ogent-armory--blank-to-nil
                 (org-entry-get nil "OGENT_STARTED_AT"))
       :completed (ogent-armory--blank-to-nil
                   (org-entry-get nil "OGENT_COMPLETED_AT"))
       :last-activity (ogent-armory--blank-to-nil
                       (org-entry-get nil "OGENT_LAST_ACTIVITY_AT"))
       :exit-code (ogent-armory-conversations--number-property
                   (org-entry-get nil "OGENT_EXIT_CODE"))
       :job-id (ogent-armory--blank-to-nil
                (org-entry-get nil "OGENT_JOB_ID"))
       :job-name (ogent-armory--blank-to-nil
                  (org-entry-get nil "OGENT_JOB_NAME"))
       :scheduled-at (ogent-armory--blank-to-nil
                      (org-entry-get nil "OGENT_SCHEDULED_AT"))
       :scheduled-key (ogent-armory--blank-to-nil
                       (org-entry-get nil "OGENT_SCHEDULED_KEY"))
       :provider (ogent-armory--blank-to-nil
                  (org-entry-get nil "OGENT_PROVIDER"))
       :adapter (ogent-armory--blank-to-nil
                 (org-entry-get nil "OGENT_ADAPTER"))
       :model (ogent-armory--blank-to-nil
               (org-entry-get nil "OGENT_MODEL"))
       :effort (ogent-armory--blank-to-nil
                (org-entry-get nil "OGENT_EFFORT"))
       :runtime-mode (ogent-armory--blank-to-nil
                      (org-entry-get nil "OGENT_RUNTIME_MODE"))
       :context-window (ogent-armory-conversations--number-property
                        (org-entry-get nil "OGENT_CONTEXT_WINDOW"))
       :tokens-input (ogent-armory-conversations--number-property
                      (org-entry-get nil "OGENT_TOKENS_INPUT"))
       :tokens-output (ogent-armory-conversations--number-property
                       (org-entry-get nil "OGENT_TOKENS_OUTPUT"))
       :tokens-cache (ogent-armory-conversations--number-property
                      (org-entry-get nil "OGENT_TOKENS_CACHE"))
       :tokens-total (ogent-armory-conversations--number-property
                      (org-entry-get nil "OGENT_TOKENS_TOTAL"))
       :mentioned-paths (ogent-armory-conversations--list-property
                         (org-entry-get nil "OGENT_MENTIONS"))
       :skills (ogent-armory-conversations--list-property
                (org-entry-get nil "OGENT_SKILLS"))
       :attachment-paths (ogent-armory-conversations--list-property
                          (org-entry-get nil "OGENT_ATTACHMENTS"))
       :artifact-paths (ogent-armory-conversations--list-property
                        (org-entry-get nil "OGENT_ARTIFACTS"))
       :duration (ogent-armory--blank-to-nil
                  (org-entry-get nil "OGENT_DURATION"))
       :summary (ogent-armory--blank-to-nil
                 (org-entry-get nil "OGENT_SUMMARY"))
       :context-summary (ogent-armory--blank-to-nil
                         (org-entry-get nil "OGENT_CONTEXT_SUMMARY"))
       :awaiting-input (ogent-armory--truth-value
                        (org-entry-get nil "OGENT_AWAITING_INPUT"))
       :archived (or (equal (ogent-armory-conversations--status
                             (org-entry-get nil "OGENT_STATUS"))
                            "archived")
                     (ogent-armory--truth-value
                      (org-entry-get nil "OGENT_ARCHIVED")))
       :title-pinned (ogent-armory--truth-value
                      (org-entry-get nil "OGENT_TITLE_PINNED"))
       :board-order (ogent-armory-conversations--number-property
                     (org-entry-get nil "OGENT_BOARD_ORDER"))
       :muted (ogent-armory--truth-value
               (org-entry-get nil "OGENT_MUTED"))
       :error-kind (ogent-armory--blank-to-nil
                    (org-entry-get nil "OGENT_ERROR_KIND"))
       :error-hint (ogent-armory--blank-to-nil
                    (org-entry-get nil "OGENT_ERROR_HINT"))
       :error-retry-after (ogent-armory-conversations--number-property
                           (org-entry-get nil "OGENT_ERROR_RETRY_AFTER"))
       :last-resume-result (ogent-armory--blank-to-nil
                            (org-entry-get nil "OGENT_LAST_RESUME_RESULT"))
       :parent-task (ogent-armory--blank-to-nil
                     (org-entry-get nil "OGENT_PARENT_TASK"))
       :triggering-agent (ogent-armory--blank-to-nil
                          (org-entry-get nil "OGENT_TRIGGERING_AGENT"))
       :spawn-depth (ogent-armory-conversations--number-property
                     (org-entry-get nil "OGENT_SPAWN_DEPTH"))
       :actions-proposed-at (ogent-armory--blank-to-nil
                             (org-entry-get nil "OGENT_ACTIONS_PROPOSED_AT"))
       :path file
       :body (ogent-armory--heading-body)))))

(defun ogent-armory-conversation-read (directory conversation-id)
  "Read CONVERSATION-ID from DIRECTORY and return a plist."
  (ogent-armory-conversations--read-index-file
   (ogent-armory-conversation-file directory conversation-id)
   conversation-id))

(cl-defun ogent-armory-conversation-list
    (directory &key agent status trigger)
  "Return canonical conversations under DIRECTORY.
Optional filters narrow by AGENT, STATUS, and TRIGGER."
  (let ((conversations-dir (ogent-armory-conversations-directory directory))
        conversations)
    (when (file-directory-p conversations-dir)
      (dolist (entry (directory-files conversations-dir nil
                                      directory-files-no-dot-files-regexp))
        (let ((file (ogent-armory-conversation-file directory entry)))
          (when (file-regular-p file)
            (let ((conversation
                   (ogent-armory-conversations--read-index-file file entry)))
              (when (and (or (null agent)
                             (equal (plist-get conversation :agent) agent))
                         (or (null status)
                             (equal (plist-get conversation :status) status))
                         (or (null trigger)
                             (equal (plist-get conversation :trigger) trigger)))
                (push conversation conversations)))))))
    (seq-sort
     (lambda (left right)
       (string> (or (plist-get left :last-activity)
                    (plist-get left :completed)
                    (plist-get left :started)
                    "")
                (or (plist-get right :last-activity)
                    (plist-get right :completed)
                    (plist-get right :started)
                    "")))
     conversations)))

(defun ogent-armory-conversations--session-status (status)
  "Return legacy display status for canonical STATUS."
  (pcase (ogent-armory-conversations--status status)
    ("done" "DONE")
    ("failed" "FAILED")
    ("running" "RUNNING")
    ("awaiting-input" "AWAITING-INPUT")
    ("archived" "ARCHIVED")
    ("cancelled" "CANCELLED")
    (_ "TODO")))

(defun ogent-armory-conversations--as-session (conversation)
  "Return CONVERSATION as a session-shaped plist for legacy UI surfaces."
  (list :id (plist-get conversation :id)
        :conversation-id (plist-get conversation :id)
        :record-kind 'conversation
        :trigger (plist-get conversation :trigger)
        :task-worktree (plist-get conversation :task-worktree)
        :name (plist-get conversation :title)
        :agent (plist-get conversation :agent)
        :provider (plist-get conversation :provider)
        :model (plist-get conversation :model)
        :job-id (plist-get conversation :job-id)
        :exit-status (plist-get conversation :exit-code)
        :status (ogent-armory-conversations--session-status
                 (plist-get conversation :status))
        :workspace nil
        :duration (plist-get conversation :duration)
        :finished (or (plist-get conversation :completed)
                      (plist-get conversation :last-activity)
                      (plist-get conversation :started))
        :tags nil
        :app-paths (plist-get conversation :artifact-paths)
        :archived (plist-get conversation :archived)
        :muted (plist-get conversation :muted)
        :board-order (plist-get conversation :board-order)
        :last-activity (plist-get conversation :last-activity)
        :scheduled-at (plist-get conversation :scheduled-at)
        :scheduled-key (plist-get conversation :scheduled-key)
        :body (plist-get conversation :body)
        :path (plist-get conversation :path)))

(cl-defun ogent-armory-conversation-list-sessions
    (directory &key agent status trigger)
  "Return canonical session-shaped plists under DIRECTORY.
Use AGENT, STATUS, and TRIGGER to filter conversations."
  (mapcar
   #'ogent-armory-conversations--as-session
   (ogent-armory-conversation-list
    directory
    :agent agent
    :status status
    :trigger trigger)))

(defun ogent-armory-conversations--property-line (property)
  "Return PROPERTY formatted as an Org drawer line."
  (format ":%s: %s"
          (car property)
          (ogent-armory--property-value (cdr property))))

(defun ogent-armory-conversations--property-regexp (name)
  "Return a regexp matching Org drawer property NAME."
  (format "^[ \t]*:%s:[ \t]*.*$" (regexp-quote name)))

(defun ogent-armory-conversations--insert-property-drawer (properties)
  "Insert a property drawer containing PROPERTIES at point."
  (insert ":PROPERTIES:\n")
  (dolist (property properties)
    (insert (ogent-armory-conversations--property-line property) "\n"))
  (insert ":END:\n"))

(defun ogent-armory-conversations--update-property-drawer
    (drawer-start drawer-end properties)
  "Update PROPERTIES between DRAWER-START and DRAWER-END."
  (dolist (property properties)
    (let ((line (ogent-armory-conversations--property-line property))
          (regexp (ogent-armory-conversations--property-regexp
                   (car property))))
      (goto-char drawer-start)
      (if (re-search-forward regexp drawer-end t)
          (let ((old-length (- (match-end 0) (match-beginning 0))))
            (replace-match line t t)
            (setq drawer-end (+ drawer-end (- (length line) old-length))))
        (goto-char drawer-end)
        (insert line "\n")
        (setq drawer-end (+ drawer-end (length line) 1))))))

(defvar ogent-armory-conversations--held-indexes nil
  "Canonical index paths locked by the current conversation operation.")

(defun ogent-armory-conversations--call-with-lock
    (directory conversation-id function &optional allow-missing)
  "Call FUNCTION under the index lock for CONVERSATION-ID in DIRECTORY.
Reuse a lock held by an enclosing operation such as run startup.
Unless ALLOW-MISSING is non-nil, return nil without creating a lock
directory when the conversation index file does not exist."
  (let ((file (file-truename
               (ogent-armory-conversation-file directory conversation-id))))
    (when (or allow-missing (file-regular-p file))
      (if (member file ogent-armory-conversations--held-indexes)
          (funcall function)
        (ogent-file-call-with-lock
         file
         (lambda ()
           (let ((ogent-armory-conversations--held-indexes
                  (cons file ogent-armory-conversations--held-indexes)))
             (funcall function))))))))

(defun ogent-armory-conversations--update-index-properties
    (directory conversation-id properties)
  "Update CONVERSATION-ID PROPERTIES under DIRECTORY."
  (let ((file (ogent-armory-conversation-file directory conversation-id)))
    (when (file-exists-p file)
      (with-temp-buffer
        (ogent-armory--insert-file file)
        (goto-char (point-min))
        (unless (re-search-forward "^\\*+[ \t]+.+$" nil t)
          (user-error "No Org heading found in %s" file))
        (forward-line 1)
        (if (looking-at-p "[ \t]*:PROPERTIES:[ \t]*$")
            (let ((drawer-start (point))
                  (drawer-end (save-excursion
                                (and (re-search-forward
                                      "^[ \t]*:END:[ \t]*$" nil t)
                                     (line-beginning-position)))))
              (unless drawer-end
                (user-error "No Org property drawer end found in %s" file))
              (ogent-armory-conversations--update-property-drawer
               drawer-start drawer-end properties))
          (ogent-armory-conversations--insert-property-drawer properties))
        (ogent-armory-conversations--write-atomically file)))))

(defun ogent-armory-conversation-update-properties
    (directory conversation-id properties)
  "Update CONVERSATION-ID PROPERTIES under DIRECTORY.
PROPERTIES is an alist of Org property names to values."
  (ogent-armory-conversations--call-with-lock
   directory conversation-id
   (lambda ()
     (ogent-armory-conversations--update-index-properties
      directory conversation-id properties))))

(defun ogent-armory-conversations--next-turn-number
    (directory conversation-id role)
  "Return the next turn number under DIRECTORY for CONVERSATION-ID and ROLE."
  (let* ((turns (ogent-armory-conversation-read-turns
                 directory conversation-id))
         (max-turn (if turns
                       (apply #'max (mapcar (lambda (turn)
                                              (plist-get turn :turn))
                                            turns))
                     0)))
    (if (and (equal role "agent")
             (seq-find (lambda (turn)
                         (and (= (plist-get turn :turn) max-turn)
                              (equal (plist-get turn :role) "user")))
                       turns)
             (not (seq-find (lambda (turn)
                              (and (= (plist-get turn :turn) max-turn)
                                   (equal (plist-get turn :role) "agent")))
                            turns)))
        max-turn
      (1+ max-turn))))

(defun ogent-armory-conversations--start-run (root id start)
  "Call START with the next user turn for conversation ID under ROOT.
Hold the index lock while START checks for overlap and writes the turn."
  (ogent-armory-conversations--call-with-lock
   root id
   (lambda ()
     (funcall start
              (ogent-armory-conversations--next-turn-number root id "user")))
   t))

(defun ogent-armory-conversations--nested-turn-content (content)
  "Return CONTENT with Org headings nested beneath the turn heading."
  (let (in-org-block)
    (string-join
     (mapcar
      (lambda (line)
        (let ((case-fold-search t))
          (cond
           ((and (not in-org-block)
                 (string-match-p "\\`[ \t]*#\\+begin_[^ \t\n\r]+" line))
            (setq in-org-block t)
            line)
           ((and in-org-block
                 (string-match-p "\\`[ \t]*#\\+end_[^ \t\n\r]+[ \t]*\\'" line))
            (setq in-org-block nil)
            line)
           ((and in-org-block
                 (string-match-p "\\`\\*+\\(?:[ \t]\\|$\\)" line))
            (concat "," line))
           ((and (not in-org-block)
                 (string-match-p "\\`\\*+\\(?:[ \t]\\|$\\)" line))
            (concat "*" line))
           (t line))))
      (split-string (or content "") "\n"))
     "\n")))

(defun ogent-armory-conversation-append-turn
    (directory conversation-id role content &rest options)
  "Append a ROLE turn with CONTENT to CONVERSATION-ID under DIRECTORY.
Pass OPTIONS to `ogent-armory-conversations--append-turn'."
  (ogent-armory-conversations--call-with-lock
   directory conversation-id
   (lambda ()
     (apply #'ogent-armory-conversations--append-turn
            directory conversation-id role content options))))

(cl-defun ogent-armory-conversations--append-turn
    (directory conversation-id role content
               &key turn id ts session-id tokens awaiting-input pending
               exit-code error mentioned-paths attachment-paths artifacts skills)
  "Append a ROLE turn with CONTENT to CONVERSATION-ID under DIRECTORY."
  (unless (file-regular-p (ogent-armory-conversation-file directory conversation-id))
    (cl-return-from ogent-armory-conversations--append-turn nil))
  (let* ((role (downcase role))
         (turn (or turn
                   (ogent-armory-conversations--next-turn-number
                    directory conversation-id role)))
         (id (or id (format "%s-%03d-%s" conversation-id turn role)))
         (ts (or ts (format-time-string "%Y-%m-%dT%H:%M:%SZ" nil t)))
         (file (ogent-armory-conversations--turn-file
                directory conversation-id turn role)))
    (ogent-armory-conversations--write-atomically
     file
     (concat
      (format "#+title: %s turn %d\n\n" (capitalize role) turn)
      (format "* %s turn %d\n" (capitalize role) turn)
      (ogent-armory--format-properties
       `(("OGENT_TURN" . t)
         ("OGENT_CONVERSATION_ID" . ,conversation-id)
         ("OGENT_TURN_ID" . ,id)
         ("OGENT_TURN_NUMBER" . ,turn)
         ("OGENT_ROLE" . ,role)
         ("OGENT_TS" . ,ts)
         ("OGENT_SESSION_ID" . ,session-id)
         ("OGENT_TOKENS_INPUT" . ,(plist-get tokens :input))
         ("OGENT_TOKENS_OUTPUT" . ,(plist-get tokens :output))
         ("OGENT_TOKENS_CACHE" . ,(plist-get tokens :cache))
         ("OGENT_AWAITING_INPUT" . ,awaiting-input)
         ("OGENT_PENDING" . ,pending)
         ("OGENT_EXIT_CODE" . ,exit-code)
         ("OGENT_ERROR" . ,error)
         ("OGENT_MENTIONED_PATHS" . ,mentioned-paths)
         ("OGENT_ATTACHMENTS" . ,attachment-paths)
         ("OGENT_SKILLS" . ,skills)
         ("OGENT_ARTIFACTS" . ,artifacts)))
      "\n"
      (string-trim-right
       (ogent-armory-conversations--nested-turn-content content))
      "\n"))
    (ogent-armory-conversations--update-index-properties
     directory conversation-id
     `(("OGENT_LAST_ACTIVITY_AT" . ,ts)
       ("OGENT_AWAITING_INPUT" . ,awaiting-input)))
    file))

(defun ogent-armory-conversations--read-turn-file (file fallback)
  "Read turn FILE using FALLBACK metadata."
  (with-temp-buffer
    (ogent-armory--insert-file file)
    (ogent-armory--org-mode)
    (let ((fallback-turn (plist-get fallback :turn))
          (fallback-role (plist-get fallback :role)))
      (ogent-armory--first-heading-title)
      (list
       :id (or (ogent-armory--blank-to-nil
                (org-entry-get nil "OGENT_TURN_ID"))
               (format "%s-%s" fallback-turn fallback-role))
       :conversation-id (ogent-armory--blank-to-nil
                         (org-entry-get nil "OGENT_CONVERSATION_ID"))
       :turn (or (ogent-armory-conversations--number-property
                  (org-entry-get nil "OGENT_TURN_NUMBER"))
                 fallback-turn)
       :role (or (ogent-armory--blank-to-nil
                  (org-entry-get nil "OGENT_ROLE"))
                 fallback-role)
       :ts (ogent-armory--blank-to-nil
            (org-entry-get nil "OGENT_TS"))
       :session-id (ogent-armory--blank-to-nil
                    (org-entry-get nil "OGENT_SESSION_ID"))
       :tokens (let ((input (ogent-armory-conversations--number-property
                             (org-entry-get nil "OGENT_TOKENS_INPUT")))
                     (output (ogent-armory-conversations--number-property
                              (org-entry-get nil "OGENT_TOKENS_OUTPUT")))
                     (cache (ogent-armory-conversations--number-property
                             (org-entry-get nil "OGENT_TOKENS_CACHE"))))
                 (when (or input output cache)
                   (list :input input :output output :cache cache)))
       :awaiting-input (ogent-armory--truth-value
                        (org-entry-get nil "OGENT_AWAITING_INPUT"))
       :pending (ogent-armory--truth-value
                 (org-entry-get nil "OGENT_PENDING"))
       :exit-code (ogent-armory-conversations--number-property
                   (org-entry-get nil "OGENT_EXIT_CODE"))
       :error (ogent-armory--blank-to-nil
               (org-entry-get nil "OGENT_ERROR"))
       :mentioned-paths (ogent-armory-conversations--list-property
                         (org-entry-get nil "OGENT_MENTIONED_PATHS"))
       :attachment-paths (ogent-armory-conversations--list-property
                          (org-entry-get nil "OGENT_ATTACHMENTS"))
       :skills (ogent-armory-conversations--list-property
                (org-entry-get nil "OGENT_SKILLS"))
       :artifacts (ogent-armory-conversations--list-property
                   (org-entry-get nil "OGENT_ARTIFACTS"))
       :content (ogent-armory--heading-body)
       :path file))))

(defun ogent-armory-conversation-read-turns (directory conversation-id)
  "Return turn records for CONVERSATION-ID under DIRECTORY."
  (let ((turns-dir (ogent-armory-conversation-turns-directory
                    directory conversation-id))
        turns)
    (when (file-directory-p turns-dir)
      (dolist (file (directory-files turns-dir t "\\.org\\'"))
        (when-let* ((fallback (ogent-armory-conversations--parse-turn-file-name
                               (file-name-nondirectory file))))
          (push (ogent-armory-conversations--read-turn-file file fallback)
                turns))))
    (seq-sort
     (lambda (left right)
       (let ((left-turn (plist-get left :turn))
             (right-turn (plist-get right :turn)))
         (if (= left-turn right-turn)
             (< (ogent-armory-conversations--role-sort-value
                 (plist-get left :role))
                (ogent-armory-conversations--role-sort-value
                 (plist-get right :role)))
           (< left-turn right-turn))))
     turns)))

(defun ogent-armory-conversation-append-event
    (directory conversation-id type &rest options)
  "Append event TYPE to CONVERSATION-ID under DIRECTORY.
Pass OPTIONS to `ogent-armory-conversations--append-event'."
  (ogent-armory-conversations--call-with-lock
   directory conversation-id
   (lambda ()
     (apply #'ogent-armory-conversations--append-event
            directory conversation-id type options))))

(cl-defun ogent-armory-conversations--append-event
    (directory conversation-id type &key seq ts payload)
  "Append event TYPE to CONVERSATION-ID under DIRECTORY."
  (unless (file-regular-p (ogent-armory-conversation-file directory conversation-id))
    (cl-return-from ogent-armory-conversations--append-event nil))
  (let* ((events-file (ogent-armory-conversation-events-file
                       directory conversation-id))
         (events (ogent-armory-conversation-read-events
                  directory conversation-id))
         (seq (or seq
                  (1+ (if events
                          (apply #'max (mapcar (lambda (event)
                                                 (or (plist-get event :seq) 0))
                                               events))
                        0))))
         (ts (or ts (format-time-string "%Y-%m-%dT%H:%M:%SZ" nil t))))
    (with-temp-buffer
      (if (file-exists-p events-file)
          (ogent-armory--insert-file events-file)
        (insert "#+title: Events\n\n* Events\n"))
      (goto-char (point-max))
      (unless (bolp)
        (insert "\n"))
      (insert
       (format "** %06d %s\n" seq type)
       (ogent-armory--format-properties
        `(("OGENT_EVENT" . t)
          ("OGENT_EVENT_SEQ" . ,seq)
          ("OGENT_EVENT_TYPE" . ,type)
          ("OGENT_EVENT_TIME" . ,ts)
          ("OGENT_EVENT_TASK" . ,conversation-id)))
       "\n")
      (when payload
        (insert (string-trim-right payload) "\n"))
      (ogent-armory-conversations--write-atomically events-file))
    events-file))

(defun ogent-armory-conversation-read-events (directory conversation-id)
  "Return event records for CONVERSATION-ID under DIRECTORY."
  (let ((events-file (ogent-armory-conversation-events-file
                      directory conversation-id))
        events)
    (when (file-readable-p events-file)
      (with-temp-buffer
        (ogent-armory--insert-file events-file)
        (ogent-armory--org-mode)
        (goto-char (point-min))
        (while (re-search-forward org-heading-regexp nil t)
          (org-back-to-heading t)
          (when (org-entry-get nil "OGENT_EVENT")
            (push
             (list
              :seq (ogent-armory-conversations--number-property
                    (org-entry-get nil "OGENT_EVENT_SEQ"))
              :type (ogent-armory--blank-to-nil
                     (org-entry-get nil "OGENT_EVENT_TYPE"))
              :ts (ogent-armory--blank-to-nil
                   (org-entry-get nil "OGENT_EVENT_TIME"))
              :task (ogent-armory--blank-to-nil
                     (org-entry-get nil "OGENT_EVENT_TASK"))
              :payload (ogent-armory--heading-body)
              :path events-file)
             events))
          (outline-next-heading))))
    (seq-sort-by (lambda (event)
                   (or (plist-get event :seq) 0))
                 #'<
                 events)))

(defun ogent-armory-conversations--armory-block-body (text)
  "Return the final Armory metadata block from TEXT."
  (let ((case-fold-search t)
        found)
    (with-temp-buffer
      (insert (or text ""))
      (goto-char (point-min))
      (while (re-search-forward
              "\\(?:^```armory[ \t]*\n\\|^#\\+begin_armory[ \t]*\n\\)"
              nil t)
        (let ((begin (point)))
          (when (re-search-forward
                 "\\(?:^```[ \t]*$\\|^#\\+end_armory[ \t]*$\\)"
                 nil t)
            (setq found (string-trim
                         (buffer-substring-no-properties
                          begin
                          (match-beginning 0))))))))
    found))

(defun ogent-armory-conversations--artifact-value-valid-p (value)
  "Return non-nil when VALUE names a real artifact path."
  (let ((trimmed (string-trim (or value ""))))
    (and (not (string-empty-p trimmed))
         (not (member (downcase trimmed)
                      '("none" "nil" "n/a" "na")))
         (not (string-match-p "relative/path/to" trimmed)))))

(defun ogent-armory-conversations--ask-user (text)
  "Return the first ask-user marker body in TEXT."
  (when (string-match
         "<ask_user>\\(?:.\\|\n\\)*?</ask_user>"
         (or text ""))
    (let ((match (match-string 0 text)))
      (string-trim
       (replace-regexp-in-string
        "\\`<ask_user>\\|</ask_user>\\'" "" match)))))

(defun ogent-armory-conversation-parse-output (text)
  "Parse Armory metadata and ask-user markers from TEXT."
  (let ((ask-user (ogent-armory-conversations--ask-user text))
        (block (ogent-armory-conversations--armory-block-body text))
        summary
        context-summary
        artifacts)
    (when block
      (dolist (line (split-string block "\n" t))
        (when (string-match "\\`\\([[:upper:]_]+\\):[ \t]*\\(.*\\)\\'" line)
          (let ((key (match-string 1 line))
                (value (string-trim (match-string 2 line))))
            (pcase key
              ("SUMMARY" (setq summary value))
              ("CONTEXT" (setq context-summary value))
              ("ARTIFACT"
               (when (ogent-armory-conversations--artifact-value-valid-p
                      value)
                 (push value artifacts))))))))
    (list :summary summary
          :context-summary context-summary
          :artifact-paths (nreverse artifacts)
          :awaiting-input (not (null ask-user))
          :ask-user ask-user)))

(defun ogent-armory-conversation-detail (directory conversation-id)
  "Return detailed CONVERSATION-ID including turn and event data under DIRECTORY."
  (let ((conversation (ogent-armory-conversation-read
                       directory conversation-id)))
    (append conversation
            (list :turns (ogent-armory-conversation-read-turns
                          directory conversation-id)
                  :events (ogent-armory-conversation-read-events
                           directory conversation-id)))))

(defun ogent-armory-conversations--turn-label (turn)
  "Return a compact label for TURN."
  (format "%03d %s %s"
          (or (plist-get turn :turn) 0)
          (upcase (or (plist-get turn :role) "turn"))
          (or (plist-get turn :ts) "")))

(defun ogent-armory-conversation-replay-prompt
    (directory conversation-id instruction)
  "Return a replay prompt under DIRECTORY for CONVERSATION-ID.
Include INSTRUCTION as the next user request."
  (let* ((detail (ogent-armory-conversation-detail directory conversation-id))
         (turns (plist-get detail :turns)))
    (string-join
     (delq
      nil
      (list
       "Continue this existing Org Armory conversation."
       (format "Conversation: %s"
               (or (plist-get detail :title) conversation-id))
       (format "Status: %s" (or (plist-get detail :status) "idle"))
       (when-let* ((summary (ogent-armory--blank-to-nil
                             (plist-get detail :context-summary))))
         (format "Context summary:\n%s" summary))
       (when turns
         (concat
          "Prior turns:\n"
          (string-join
           (mapcar
            (lambda (turn)
              (format "[%s]\n%s"
                      (ogent-armory-conversations--turn-label turn)
                      (string-trim (or (plist-get turn :content) ""))))
            turns)
           "\n\n")))
       (format "New user instruction:\n%s" instruction)))
     "\n\n")))

(defun ogent-armory-conversations--compact-summary (detail)
  "Return a deterministic compact summary for DETAIL."
  (let* ((turns (last (plist-get detail :turns) 6))
         (turn-summary
          (string-join
           (mapcar
            (lambda (turn)
              (let ((content (string-trim
                              (or (plist-get turn :content) ""))))
                (format "- %s: %s"
                        (ogent-armory-conversations--turn-label turn)
                        (truncate-string-to-width content 240 nil nil t))))
            turns)
           "\n")))
    (string-join
     (delq
      nil
      (list
       (format "Conversation %s is %s."
               (or (plist-get detail :title) (plist-get detail :id))
               (or (plist-get detail :status) "idle"))
       (when-let* ((summary (ogent-armory--blank-to-nil
                             (plist-get detail :summary))))
         (format "Latest summary: %s" summary))
       (when (ogent-armory--blank-to-nil turn-summary)
         (format "Recent turns:\n%s" turn-summary))))
     "\n\n")))

(defun ogent-armory-conversations--with-rollback
    (directory id function &optional allow-missing)
  "Run FUNCTION under the lock for conversation ID in DIRECTORY.
Restore all changed records on failure.  Pass ALLOW-MISSING to the lock."
  (let ((root (file-name-as-directory
               (ogent-armory-conversation-directory directory id))))
    (ogent-armory-conversations--call-with-lock
     directory id
     (lambda ()
       (ogent-file-call-with-rollback
        (lambda (checkpoint)
          (let ((ogent-armory-conversations--checkpoint
                 (lambda (file)
                   (when (string-prefix-p root file)
                     (funcall checkpoint file)))))
            (funcall function)))))
     allow-missing)))

(defun ogent-armory-conversation-compact-record
    (directory conversation-id &optional summary)
  "Store SUMMARY or a generated digest for CONVERSATION-ID under DIRECTORY."
  (ogent-armory-conversations--with-rollback
   directory conversation-id
   (lambda ()
     (ogent-armory-conversations--compact directory conversation-id summary))))

(defun ogent-armory-conversations--compact (directory conversation-id summary)
  "Write SUMMARY, turn and event for CONVERSATION-ID under DIRECTORY."
  (let* ((detail (ogent-armory-conversation-detail directory conversation-id))
         (digest (or (ogent-armory--blank-to-nil summary)
                     (ogent-armory-conversations--compact-summary detail)))
         (ts (format-time-string "%Y-%m-%dT%H:%M:%SZ" nil t)))
    (ogent-armory-conversation-append-turn
     directory conversation-id "system"
     (concat "Context digest:\n\n" digest)
     :ts ts
     :awaiting-input (plist-get detail :awaiting-input))
    (ogent-armory-conversation-update-properties
     directory conversation-id
     `(("OGENT_CONTEXT_SUMMARY" . ,digest)
       ("OGENT_LAST_ACTIVITY_AT" . ,ts)))
    (ogent-armory-conversation-append-event
     directory conversation-id "conversation.compacted"
     :ts ts
     :payload "context digest refreshed")
    digest))

(defun ogent-armory-conversation-migrate-session
    (directory session-file &optional agent-slug)
  "Migrate legacy SESSION-FILE under DIRECTORY for optional AGENT-SLUG.
Return the existing index unchanged if the conversation already exists."
  (let* ((detail (ogent-armory-session-detail session-file agent-slug))
         (id (plist-get detail :id))
         (file (ogent-armory-conversation-file directory id)))
    (ogent-armory-conversations--with-rollback
     directory id
     (lambda ()
       (if (file-exists-p file)
           file
         (ogent-armory-conversations--migrate directory session-file detail)))
     t)))

(defun ogent-armory-conversations--migrate (directory session-file detail)
  "Create a conversation under DIRECTORY from SESSION-FILE and its DETAIL."
  (let* ((id (plist-get detail :id))
         (finished (plist-get detail :finished))
         (status (ogent-armory-conversations--legacy-status
                  (plist-get detail :status)))
         (file (ogent-armory-conversation-create
                directory
                (list
                 :id id
                 :agent (plist-get detail :agent)
                 :title (plist-get detail :name)
                 :trigger (or (plist-get detail :trigger)
                              (if (plist-get detail :job-id) "job" "manual"))
                 :task-worktree (plist-get detail :task-worktree)
                 :status status
                 :started finished
                 :completed finished
                 :last-activity finished
                 :provider (plist-get detail :provider)
                 :model (plist-get detail :model)
                 :job-id (plist-get detail :job-id)
                 :exit-code (plist-get detail :exit-status)
                 :artifact-paths (plist-get detail :app-paths)))))
    (when-let* ((prompt (ogent-armory--blank-to-nil
                         (plist-get detail :prompt))))
      (ogent-armory-conversation-append-turn
       directory id "user" prompt
       :ts finished))
    (when-let* ((output (ogent-armory--blank-to-nil
                         (plist-get detail :output))))
      (ogent-armory-conversation-append-turn
       directory id "agent" output
       :ts finished
       :exit-code (plist-get detail :exit-status)
       :error (plist-get detail :error)
       :artifacts (plist-get detail :app-paths)))
    (ogent-armory-conversation-append-event
     directory id "legacy.migrated"
     :ts (or finished (format-time-string "%Y-%m-%dT%H:%M:%SZ" nil t))
     :payload (file-relative-name session-file directory))
    file))

(provide 'ogent-armory-conversations)

;;; ogent-armory-conversations.el ends here
