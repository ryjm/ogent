;;; ogent-armory-actions.el --- Armory action proposals -*- lexical-binding: t; -*-

;;; Commentary:
;; Parse, validate, approve, and dispatch actions proposed by lead agents.

;;; Code:

(require 'cl-lib)
(require 'json)
(require 'org)
(require 'org-src)
(require 'seq)
(require 'subr-x)
(require 'tabulated-list)
(require 'ogent-armory)
(require 'ogent-armory-evil)
(require 'ogent-armory-conversations)
(require 'ogent-armory-runner)
(require 'ogent-armory-schedule)
(require 'ogent-file)
(require 'ogent-ui-layout)
(require 'ogent-ui-section)

(defgroup ogent-armory-actions nil
  "Approval gate for Armory agent action proposals."
  :group 'ogent-armory
  :prefix "ogent-armory-actions-")

(defvar ogent-armory-actions-mode-map
  (let ((map (make-sparse-keymap)))
    (define-key map "a" #'ogent-armory-actions-approve-at-point)
    (define-key map (kbd "C-c a") #'ogent-armory-actions-approve-at-point)
    (define-key map "r" #'ogent-armory-actions-reject-at-point)
    (define-key map (kbd "C-c r") #'ogent-armory-actions-reject-at-point)
    (define-key map "A" #'ogent-armory-actions-approve-buffer)
    (define-key map (kbd "C-c A") #'ogent-armory-actions-approve-buffer)
    (define-key map "R" #'ogent-armory-actions-reject-buffer)
    (define-key map (kbd "C-c R") #'ogent-armory-actions-reject-buffer)
    (define-key map "d" #'ogent-armory-actions-dispatch-buffer)
    (define-key map (kbd "C-c d") #'ogent-armory-actions-dispatch-buffer)
    (define-key map "g" #'ogent-armory-actions-refresh)
    (define-key map (kbd "C-c g") #'ogent-armory-actions-refresh)
    (define-key map "q" #'quit-window)
    (define-key map (kbd "RET") #'ogent-armory-actions-details)
    (define-key map (kbd "<return>") #'ogent-armory-actions-details)
    (define-key map "D" #'ogent-armory-actions-toggle-details)
    map)
  "Keymap for `ogent-armory-actions-mode'.")

(defvar-local ogent-armory-actions--root nil
  "Armory root for the current actions buffer.")

(defvar-local ogent-armory-actions--conversation-id nil
  "Conversation id for the current actions buffer.")

(defvar-local ogent-armory-actions--details nil
  "Non-nil means show all action comparison columns.")

(defvar-local ogent-armory-actions--width nil
  "Window width used for the last action layout.")

(defvar ogent-armory-proposal-mode-map
  (let ((map (make-sparse-keymap)))
    (define-key map "q" #'quit-window)
    map)
  "Keymap for `ogent-armory-proposal-mode'.")

(define-derived-mode ogent-armory-proposal-mode org-mode "Armory-Proposal"
  "Read the full proposal before returning to its approval list."
  (ogent-ui-layout-configure)
  (setq-local buffer-read-only t)
  (setq-local header-line-format
              '(:eval (ogent-ui-layout-header "Proposal" nil '(("q" . "back"))))))

(defun ogent-armory-actions--layout ()
  "Choose approval columns for the current window."
  (setq ogent-armory-actions--width (ogent-ui-layout-width))
  (setq-local tabulated-list-format
              (if (or ogent-armory-actions--details
                      (>= ogent-armory-actions--width 100))
                  [("Status" 12 t) ("Type" 15 t) ("Agent" 14 t)
                   ("Title" 28 t) ("Errors" 0 t)]
                [("Status" 12 t) ("Agent" 14 t) ("Proposal" 0 t)]))
  (when (and tabulated-list-sort-key
             (not (assoc (car tabulated-list-sort-key)
                         (append tabulated-list-format nil))))
    (setq tabulated-list-sort-key nil))
  (tabulated-list-init-header))

(defun ogent-armory-actions--resize (window)
  "Reflow approvals displayed in WINDOW after resizing."
  (when (window-live-p window)
    (with-current-buffer (window-buffer window)
      (when (and ogent-armory-actions--root
                 (not (equal ogent-armory-actions--width
                             (ogent-ui-layout-width))))
        (ogent-armory-actions-refresh)))))

(defun ogent-armory-actions-toggle-details ()
  "Toggle full and compact approval columns."
  (interactive)
  (setq ogent-armory-actions--details (not ogent-armory-actions--details))
  (ogent-armory-actions-refresh))

(define-derived-mode ogent-armory-actions-mode tabulated-list-mode
  "Armory-Actions"
  "Major mode for Armory action proposal approval."
  :group 'ogent-armory-actions
  (setq-local tabulated-list-padding 2)
  (setq-local revert-buffer-function #'ogent-armory-actions-refresh)
  (setq-local tabulated-list-use-header-line nil)
  (ogent-ui-layout-configure)
  (setq-local truncate-lines t)
  (setq-local header-line-format
              '(:eval (ogent-section-header-line
                       "Approvals" ogent-armory-actions--conversation-id
                       '("RET" . "details") '("a/r" . "approve/reject")
                       '("d" . "dispatch") '("g" . "refresh"))))
  (add-hook 'window-size-change-functions #'ogent-armory-actions--resize nil t)
  (ogent-armory-actions--layout))

(defun ogent-armory-actions-file (directory conversation-id)
  "Return the actions file for CONVERSATION-ID under DIRECTORY."
  (expand-file-name "actions.org"
                    (ogent-armory-conversation-directory
                     directory conversation-id)))

(defun ogent-armory-actions--iso-now ()
  "Return the current time as an ISO-like local timestamp."
  (format-time-string "%Y-%m-%dT%H:%M:%S%z"))

(defun ogent-armory-actions--parts (text)
  "Return pipe-delimited TEXT parts."
  (mapcar #'string-trim (split-string text "[ \t]*|[ \t]*" t)))

(defun ogent-armory-actions--type (value)
  "Return canonical action type for VALUE."
  (let ((text (downcase
               (replace-regexp-in-string "_" "-"
                                         (format "%s" value)))))
    (pcase text
      ((or "launch-task" "launchtask") 'launch-task)
      ((or "schedule-job" "schedulejob") 'schedule-job)
      ((or "schedule-task" "scheduletask") 'schedule-task)
      (_ (intern text)))))

(defun ogent-armory-actions--value (record &rest keys)
  "Return the first value found in RECORD for KEYS."
  (catch 'value
    (dolist (key keys)
      (when (plist-member record key)
        (throw 'value (plist-get record key))))
    nil))

(defun ogent-armory-actions--string-value (record &rest keys)
  "Return a string value from RECORD for KEYS."
  (when-let ((value (apply #'ogent-armory-actions--value record keys)))
    (format "%s" value)))

(defun ogent-armory-actions--canonical (action)
  "Return only proposal fields from ACTION and require fresh approval."
  (let* ((type (ogent-armory-actions--type
                (ogent-armory-actions--value action :type 'type "type")))
         (target (ogent-armory-actions--string-value
                  action :target-agent :agent 'target-agent 'agent "agent"))
         (title (ogent-armory-actions--string-value
                 action :title :name 'title 'name "title" "name"))
         (prompt (ogent-armory-actions--string-value
                  action :prompt 'prompt "prompt"))
         (cron (ogent-armory-actions--string-value
                action :cron 'cron "cron"))
         (datetime (ogent-armory-actions--string-value
                    action :datetime :run-at 'datetime 'run-at
                    "datetime" "run_at")))
    (list :id (or (ogent-armory-actions--string-value
                   action :id 'id "id")
                  (secure-hash
                   'sha1
                   (format "%s|%s|%s|%s|%s|%s"
                           type target title prompt cron datetime)))
          :type type
          :target-agent target
          :title title
          :prompt prompt
          :cron cron
          :datetime datetime
          :status "pending"
          :provider (ogent-armory-actions--string-value
                     action :provider 'provider "provider")
          :adapter (ogent-armory-actions--string-value
                    action :adapter :adapter-id 'adapter 'adapter-id
                    "adapter" "adapter_id")
          :model (ogent-armory-actions--string-value
                  action :model 'model "model")
          :effort (ogent-armory-actions--string-value
                   action :effort 'effort "effort")
          :runtime-mode (ogent-armory-actions--string-value
                         action :runtime-mode :runtime 'runtime-mode
                         'runtime "runtime_mode" "runtime"))))

(defun ogent-armory-actions--line-action (kind payload)
  "Return a proposal action for KIND and line PAYLOAD."
  (let ((parts (ogent-armory-actions--parts payload)))
    (pcase kind
      ("LAUNCH_TASK"
       (when (>= (length parts) 3)
         (ogent-armory-actions--canonical
          (list :type 'launch-task
                :target-agent (nth 0 parts)
                :title (nth 1 parts)
                :prompt (string-join (nthcdr 2 parts) " | ")))))
      ("SCHEDULE_JOB"
       (when (>= (length parts) 4)
         (ogent-armory-actions--canonical
          (list :type 'schedule-job
                :target-agent (nth 0 parts)
                :title (nth 1 parts)
                :cron (nth 2 parts)
                :prompt (string-join (nthcdr 3 parts) " | ")))))
      ("SCHEDULE_TASK"
       (when (>= (length parts) 4)
         (ogent-armory-actions--canonical
          (list :type 'schedule-task
                :target-agent (nth 0 parts)
                :datetime (nth 1 parts)
                :title (nth 2 parts)
                :prompt (string-join (nthcdr 3 parts) " | "))))))))

(defun ogent-armory-actions--json-actions (text)
  "Return proposal actions from JSON TEXT."
  (condition-case nil
      (let ((parsed (json-parse-string
                     text
                     :object-type 'plist
                     :array-type 'list
                     :null-object nil
                     :false-object nil)))
        (mapcar #'ogent-armory-actions--canonical
                (if (and (listp parsed)
                         (keywordp (car parsed)))
                    (list parsed)
                  parsed)))
    (error nil)))

(defun ogent-armory-actions--block-actions (text)
  "Return proposal actions from Armory JSON blocks in TEXT."
  (let (actions)
    (with-temp-buffer
      (insert (or text ""))
      (goto-char (point-min))
      (let ((case-fold-search t))
        (while (re-search-forward
                "^#\\+begin_\\(?:armory-actions\\|src json.*armory-actions\\).*$"
                nil t)
          (let ((begin (line-beginning-position 2)))
            (when (re-search-forward
                   "^#\\+end_\\(?:armory-actions\\|src\\).*$" nil t)
              (setq actions
                    (append actions
                            (ogent-armory-actions--json-actions
                             (buffer-substring-no-properties
                              begin
                              (line-beginning-position))))))))))
    actions))

(defun ogent-armory-actions--proposal-key (action)
  "Return the identifying fields of ACTION independent of its supplied id."
  (list (plist-get action :type)
        (plist-get action :target-agent)
        (plist-get action :title)
        (string-trim (or (plist-get action :prompt) ""))
        (ogent-armory--blank-to-nil (plist-get action :cron))
        (ogent-armory--blank-to-nil (plist-get action :datetime))))

(defun ogent-armory-actions-dedupe (actions)
  "Return the first occurrence of each distinct proposal in ACTIONS."
  (let ((seen (make-hash-table :test 'equal))
        deduped)
    (dolist (action actions)
      (let ((key (ogent-armory-actions--proposal-key action)))
        (unless (gethash key seen)
          (puthash key t seen)
          (push action deduped))))
    (nreverse deduped)))

(defun ogent-armory-actions-parse (text)
  "Parse action proposals from TEXT."
  (let ((actions (ogent-armory-actions--block-actions text)))
    (with-temp-buffer
      (insert (or text ""))
      (goto-char (point-min))
      (while (re-search-forward
              "^\\(LAUNCH_TASK\\|SCHEDULE_JOB\\|SCHEDULE_TASK\\):[ \t]*\\(.+\\)$"
              nil t)
        (when-let ((action (ogent-armory-actions--line-action
                            (match-string 1)
                            (match-string 2))))
          (push action actions))))
    (ogent-armory-actions-dedupe (nreverse actions))))

(defun ogent-armory-actions--inherit-runtime (action source-agent)
  "Return ACTION with runtime fields inherited from SOURCE-AGENT."
  (let ((record (copy-sequence action)))
    (dolist (pair '((:provider . :provider)
                    (:adapter . :adapter)
                    (:model . :model)
                    (:effort . :effort)
                    (:runtime-mode . :runtime-mode)))
      (unless (ogent-armory--blank-to-nil (plist-get record (car pair)))
        (setq record
              (plist-put record
                         (car pair)
                         (plist-get source-agent (cdr pair))))))
    record))

(cl-defun ogent-armory-actions-validate
    (directory actions &key triggering-agent)
  "Validate ACTIONS under DIRECTORY.
TRIGGERING-AGENT supplies runtime inheritance and self-launch checks."
  (let* ((root (ogent-armory--directory directory))
         (source-agent (when triggering-agent
                         (condition-case nil
                             (ogent-armory-resolve-agent
                              root triggering-agent :include-visible t)
                           (user-error nil)))))
    (mapcar
     (lambda (action)
       (let* ((record (if source-agent
                          (ogent-armory-actions--inherit-runtime
                           action source-agent)
                        (copy-sequence action)))
              (target (plist-get record :target-agent))
              errors
              warnings)
         (unless (ogent-armory--blank-to-nil target)
           (push "Target agent is required" errors))
         (when target
           (condition-case nil
               (plist-put record :target-agent-record
                          (ogent-armory-resolve-agent
                           root target :include-visible t))
             (user-error
              (push (format "Target agent not found: %s" target) errors))))
         (when (and triggering-agent target
                    (equal triggering-agent target))
           (push "Self-launch proposal" warnings))
         (unless (ogent-armory--blank-to-nil (plist-get record :title))
           (push "Title is required" errors))
         (unless (ogent-armory--blank-to-nil (plist-get record :prompt))
           (push "Prompt is required" errors))
         (when (eq (plist-get record :type) 'schedule-job)
           (unless (ogent-armory--cron-expression-p
                    (or (plist-get record :cron) ""))
             (push (format "Cron must have five fields: %s"
                           (or (plist-get record :cron) ""))
                   errors)))
         (when (eq (plist-get record :type) 'schedule-task)
           (unless (ogent-armory--blank-to-nil
                    (plist-get record :datetime))
             (push "Scheduled task datetime is required" errors)))
         (setq record (plist-put record :triggering-agent triggering-agent))
         (setq record (plist-put record :errors (nreverse errors)))
         (setq record (plist-put record :warnings (nreverse warnings)))
         (setq record (plist-put record :valid (null errors)))
         record))
     (ogent-armory-actions-dedupe
      (mapcar #'ogent-armory-actions--canonical actions)))))

(defun ogent-armory-actions--format-action (action)
  "Return ACTION as an Org heading."
  (concat
   (format "* %s %s\n"
           (upcase (or (plist-get action :status) "pending"))
           (ogent-armory--property-value
            (or (plist-get action :title) (plist-get action :id))))
   (ogent-armory--format-properties
    `(("OGENT_ACTION" . t)
      ("OGENT_ACTION_ID" . ,(plist-get action :id))
      ("OGENT_ACTION_TYPE" . ,(plist-get action :type))
      ("OGENT_ACTION_STATUS" . ,(plist-get action :status))
      ("OGENT_TARGET_AGENT" . ,(plist-get action :target-agent))
      ("OGENT_TRIGGERING_AGENT" . ,(plist-get action :triggering-agent))
      ("OGENT_TITLE" . ,(plist-get action :title))
      ("OGENT_CRON" . ,(plist-get action :cron))
      ("OGENT_DATETIME" . ,(plist-get action :datetime))
      ("OGENT_PROVIDER" . ,(plist-get action :provider))
      ("OGENT_ADAPTER" . ,(plist-get action :adapter))
      ("OGENT_MODEL" . ,(plist-get action :model))
      ("OGENT_EFFORT" . ,(plist-get action :effort))
      ("OGENT_RUNTIME_MODE" . ,(plist-get action :runtime-mode))
      ("OGENT_VALID" . ,(plist-get action :valid))
      ("OGENT_ERRORS" . ,(plist-get action :errors))
      ("OGENT_WARNINGS" . ,(plist-get action :warnings))
      ("OGENT_DISPATCHED_ID" . ,(plist-get action :dispatched-id))))
   "\n"
   (org-escape-code-in-string (string-trim (or (plist-get action :prompt) "")))
   "\n\n"))

(defun ogent-armory-actions-read (directory conversation-id)
  "Read action proposals under CONVERSATION-ID in DIRECTORY."
  (let ((file (ogent-armory-actions-file directory conversation-id))
        actions)
    (when (file-exists-p file)
      (with-temp-buffer
        (insert-file-contents file)
        (ogent-armory--org-mode)
        (org-map-entries
         (lambda ()
           (when (org-entry-get nil "OGENT_ACTION")
             (push
              (list :id (org-entry-get nil "OGENT_ACTION_ID")
                    :type (ogent-armory-actions--type
                           (org-entry-get nil "OGENT_ACTION_TYPE"))
                    :status (or (org-entry-get nil "OGENT_ACTION_STATUS")
                                "pending")
                    :target-agent (org-entry-get nil "OGENT_TARGET_AGENT")
                    :triggering-agent (org-entry-get nil "OGENT_TRIGGERING_AGENT")
                    :title (org-entry-get nil "OGENT_TITLE")
                    :cron (ogent-armory--blank-to-nil
                           (org-entry-get nil "OGENT_CRON"))
                    :datetime (ogent-armory--blank-to-nil
                               (org-entry-get nil "OGENT_DATETIME"))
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
                    :valid (ogent-armory--truth-value
                            (org-entry-get nil "OGENT_VALID"))
                    :errors (ogent-armory--tags-from-string
                             (org-entry-get nil "OGENT_ERRORS"))
                    :warnings (ogent-armory--tags-from-string
                               (org-entry-get nil "OGENT_WARNINGS"))
                    :dispatched-id (ogent-armory--blank-to-nil
                                    (org-entry-get nil "OGENT_DISPATCHED_ID"))
                    :prompt (org-unescape-code-in-string (ogent-armory--heading-body)))
              actions))))
        (nreverse actions)))))

(defun ogent-armory-actions--claimed-p (action)
  "Return non-nil if ACTION has already entered dispatch."
  (or (plist-get action :dispatched-id)
      (member (plist-get action :status)
              '("claimed" "launching" "launched" "dispatched" "failed"))))

(defun ogent-armory-actions--update (root conversation-id transform)
  "Apply TRANSFORM to the latest actions for CONVERSATION-ID under ROOT.
Retry brief lock contention and release the lock before launching a tool.
Return the existing list from TRANSFORM to skip writing."
  (let ((file (ogent-armory-actions-file root conversation-id)))
    (ogent-file-call-with-lock
     file
     (lambda ()
       (let* ((current (ogent-armory-actions-read root conversation-id))
              (updated (funcall transform current)))
         (unless (eq current updated)
           (ogent-armory-conversations--write-atomically
            file
            (concat (format "#+title: Actions for %s\n\n" conversation-id)
                    (mapconcat #'ogent-armory-actions--format-action
                               updated "")))))))))

(defun ogent-armory-actions--merge (directory conversation-id actions)
  "Merge ACTIONS into CONVERSATION-ID in DIRECTORY and return new records."
  (let (added)
    (ogent-armory-actions--update
     directory conversation-id
     (lambda (current)
       (let ((records (mapcar #'copy-sequence current))
             (ids (make-hash-table :test 'equal))
             (keys (make-hash-table :test 'equal))
             changed)
         (dolist (record records)
           (puthash (plist-get record :id) record ids)
           (puthash (ogent-armory-actions--proposal-key record) t keys))
         (dolist (action actions)
           (let* ((id (plist-get action :id))
                  (key (ogent-armory-actions--proposal-key action))
                  (stored (gethash id ids))
                  (status (plist-get action :status)))
             (cond
              ;; Only local reviews can change a stored proposal.  Lead
              ;; output always arrives with pending status.
              ((and stored (equal key (ogent-armory-actions--proposal-key stored)))
               (when (and (member status '("approved" "rejected"))
                          (not (ogent-armory-actions--claimed-p stored))
                          (not (equal status (plist-get stored :status))))
                 (setf (plist-get stored :status) status)
                 (setq changed t)))
              ((not (gethash key keys))
               (let ((record (copy-sequence action))
                     (candidate id)
                     (suffix 1))
                 (while (gethash candidate ids)
                   (setq candidate (format "%s-%d" id (cl-incf suffix))))
                 (setf (plist-get record :id) candidate)
                 (puthash candidate record ids)
                 (puthash key t keys)
                 (push record added))))))
         (setq added (nreverse added))
         (if (or changed added) (append records added) current))))
    (when added
      (ogent-armory-conversation-update-properties
       directory conversation-id
       `(("OGENT_ACTIONS_PROPOSED_AT" . ,(ogent-armory-actions--iso-now)))))
    added))

(defun ogent-armory-actions-store (directory conversation-id actions)
  "Store ACTIONS under CONVERSATION-ID in DIRECTORY and return the file."
  (ogent-armory-actions--merge directory conversation-id actions)
  (ogent-armory-actions-file directory conversation-id))

(defun ogent-armory-actions--set-status (actions status)
  "Return ACTIONS with STATUS."
  (mapcar (lambda (action)
            (if (ogent-armory-actions--claimed-p action)
                action
              (plist-put (copy-sequence action) :status status)))
          actions))

(defun ogent-armory-actions-approve-all (actions)
  "Return valid ACTIONS marked approved, preserving dispatched actions."
  (mapcar (lambda (action)
            (if (and (plist-get action :valid)
                     (not (ogent-armory-actions--claimed-p action)))
                (plist-put (copy-sequence action) :status "approved")
              action))
          actions))

(defun ogent-armory-actions-reject-all (actions)
  "Return ACTIONS marked rejected."
  (ogent-armory-actions--set-status actions "rejected"))

(defun ogent-armory-actions--runtime-symbol (value)
  "Return VALUE as a runtime symbol."
  (when (ogent-armory--blank-to-nil value)
    (intern (format "%s" value))))

(defun ogent-armory-actions--launch (root conversation-id action triggering-agent)
  "Launch ACTION for TRIGGERING-AGENT under ROOT from CONVERSATION-ID."
  (let* ((runtime-mode (ogent-armory-actions--runtime-symbol
                        (plist-get action :runtime-mode)))
         (plan (ogent-armory-runner-plan
                root
                (plist-get action :target-agent)
                :conversation-id (plist-get action :dispatched-id)
                :instruction (plist-get action :prompt)
                :turn-content (plist-get action :prompt)
                :conversation-title (plist-get action :title)
                :trigger "agent"
                :provider (plist-get action :provider)
                :adapter-id (plist-get action :adapter)
                :model (plist-get action :model)
                :effort (plist-get action :effort)
                :runtime-mode runtime-mode
                :parent-task conversation-id
                :triggering-agent triggering-agent
                :spawn-depth 1)))
    (ogent-armory-runner-start plan)))

(defun ogent-armory-actions--job-id (root action)
  "Return an unused job id under ROOT for ACTION."
  (let* ((agent (ogent-armory--slug (plist-get action :target-agent) "agent"))
         (base (ogent-armory--slug (plist-get action :title) "job"))
         (id base)
         (suffix 1))
    (while (let ((file (ogent-armory-job-file root agent id)))
             (or (file-exists-p file) (file-symlink-p file)))
      (setq id (format "%s-%d" base (cl-incf suffix))))
    id))

(defun ogent-armory-actions--schedule-job (root conversation-id action)
  "Create a job from ACTION under ROOT and CONVERSATION-ID."
  (let* ((agent (ogent-armory--slug (plist-get action :target-agent) "agent"))
         (id (if-let ((claimed (plist-get action :dispatched-id)))
                 (ogent-armory--slug claimed "job")
               (ogent-armory-actions--job-id root action)))
         (file (ogent-armory-job-file root agent id)))
    ;; Another conversation may have claimed the same name in the meantime.
    (ogent-file-call-with-lock
     file
     (lambda ()
       (when (or (file-exists-p file) (file-symlink-p file))
         (user-error "Armory job already exists: %s" file))
       (ogent-armory-write-job
        root agent
        (list :id id
              :name (plist-get action :title)
              :cron (plist-get action :cron)
              :enabled t
              :provider (plist-get action :provider)
              :model (plist-get action :model)
              :owner-task conversation-id)
        (plist-get action :prompt))))))

(defun ogent-armory-actions--schedule-task (root conversation-id action triggering-agent)
  "Create a scheduled conversation from ACTION under ROOT for CONVERSATION-ID.
TRIGGERING-AGENT is the dispatching agent."
  (let* ((id (plist-get action :dispatched-id))
         (target (plist-get action :target-agent))
         (datetime (plist-get action :datetime))
         (schedule-key (ogent-armory-schedule-key
                        target
                        'task
                        (plist-get action :id)
                        (ogent-armory-schedule-parse-time datetime) root))
         (_file (ogent-armory-conversation-create
                 root
                 (list :id id
                       :agent target
                       :title (plist-get action :title)
                       :trigger "agent"
                       :status "idle"
                       :scheduled-at datetime
                       :scheduled-key schedule-key
                       :provider (plist-get action :provider)
                       :model (plist-get action :model)
                       :effort (plist-get action :effort)
                       :parent-task conversation-id
                       :triggering-agent triggering-agent
                       :spawn-depth 1))))
    (ogent-armory-conversation-append-turn
     root id "user" (plist-get action :prompt)
     :ts (ogent-armory-actions--iso-now))))

(defun ogent-armory-actions--transition (root conversation-id action status)
  "Move ACTION to STATUS under ROOT and CONVERSATION-ID if still current.
Return the persisted action, or nil if another dispatch took it first."
  (let (updated)
    (ogent-armory-actions--update
     root conversation-id
     (lambda (current)
       (let ((stored (cl-find (plist-get action :id) current
                              :key (lambda (item) (plist-get item :id))
                              :test #'equal)))
         (if (not (and stored (plist-get stored :valid)
                       (equal (plist-get stored :status) (plist-get action :status))
                       (equal (plist-get stored :dispatched-id)
                              (plist-get action :dispatched-id))))
             current
           (setq updated (copy-sequence stored))
           (setf (plist-get updated :status) status)
           (when (equal status "launching")
             (setf (plist-get updated :dispatched-id)
                   (if (eq (plist-get stored :type) 'schedule-job)
                       (ogent-armory-actions--job-id root stored)
                     (ogent-armory-runner--conversation-id))))
           (cl-substitute updated stored current :test #'eq)))))
    updated))

(cl-defun ogent-armory-actions-dispatch
    (directory conversation-id actions &key triggering-agent)
  "Dispatch approved ACTIONS under DIRECTORY for CONVERSATION-ID.
Use TRIGGERING-AGENT or the conversation agent as the source."
  (let* ((root (ogent-armory--directory directory))
         (conversation (ogent-armory-conversation-read root conversation-id))
         (source (or triggering-agent (plist-get conversation :agent))))
    ;; Direct callers may pass a newly approved batch without storing it first.
    (ogent-armory-actions--update root conversation-id
                                  (lambda (current) (or current actions)))
    (dolist (action actions)
      (when-let* (((plist-get action :valid))
                  ((equal (plist-get action :status) "approved"))
                  ((not (ogent-armory-actions--claimed-p action)))
                  (claim (ogent-armory-actions--transition
                          root conversation-id action "launching")))
        (condition-case err
            (pcase (plist-get claim :type)
              ('launch-task
               (ogent-armory-actions--launch root conversation-id claim source))
              ('schedule-job
               (ogent-armory-actions--schedule-job root conversation-id claim))
              ('schedule-task
               (ogent-armory-actions--schedule-task root conversation-id claim source))
              (_ (user-error "Unsupported Armory action: %s" (plist-get claim :type))))
          (error
           (ignore-errors
             (ogent-armory-actions--transition
              root conversation-id claim "failed"))
           (signal (car err) (cdr err))))
        (ogent-armory-actions--transition root conversation-id claim "dispatched")))
    (ogent-armory-actions-read root conversation-id)))

(defun ogent-armory-actions--entries ()
  "Return tabulated action entries for the current buffer."
  (mapcar
   (lambda (action)
     (let* ((valid (plist-get action :valid))
            (status (if (or valid (equal (plist-get action :status) "rejected"))
                        (or (plist-get action :status) "pending") "invalid"))
            (label (propertize status 'face
                               (cond ((not valid) 'ogent-theme-error)
                                     ((equal status "approved") 'ogent-theme-success)
                                     (t 'ogent-theme-muted))))
            (agent (or (plist-get action :target-agent) ""))
            (title (or (plist-get action :title) "")))
       (list (plist-get action :id)
             (if (= (length tabulated-list-format) 3)
                 (vector label agent title)
               (vector label (symbol-name (plist-get action :type)) agent title
                       (string-join (plist-get action :errors) ", "))))))
   (ogent-armory-actions-read
    ogent-armory-actions--root
    ogent-armory-actions--conversation-id)))

;;;###autoload
(defun ogent-armory-actions (&optional directory conversation-id)
  "Open action approvals for CONVERSATION-ID under DIRECTORY."
  (interactive
   (let* ((root (or (ogent-armory-find-root)
                    (read-directory-name "Armory root: ")))
          (conversation (completing-read
                         "Conversation: "
                         (mapcar (lambda (record)
                                   (plist-get record :id))
                                 (ogent-armory-conversation-list root))
                         nil t)))
     (list root conversation)))
  (let* ((root (ogent-armory--directory directory))
         (buffer (get-buffer-create
                  (format "*ogent-armory-actions:%s*" conversation-id))))
    (with-current-buffer buffer
      (ogent-armory-actions-mode)
      (setq ogent-armory-actions--root root)
      (setq ogent-armory-actions--conversation-id conversation-id)
      (setq tabulated-list-entries #'ogent-armory-actions--entries)
      (ogent-armory-actions-refresh))
    (pop-to-buffer buffer)
    buffer))

(defun ogent-armory-actions-refresh (&rest _)
  "Refresh the current actions buffer."
  (interactive)
  (ogent-armory-actions--layout)
  (tabulated-list-print t)
  (when (= (buffer-size) 0)
    (let ((inhibit-read-only t))
      (insert "No proposals yet. Return to the conversation with q.\n"))))

(defun ogent-armory-actions-details ()
  "Display the full proposal at point without approving or dispatching it."
  (interactive)
  (let* ((id (or (tabulated-list-get-id)
                 (user-error "No Armory action at point")))
         (action (seq-find
                  (lambda (record) (equal (plist-get record :id) id))
                  (ogent-armory-actions-read
                   ogent-armory-actions--root ogent-armory-actions--conversation-id)))
         (buffer (get-buffer-create "*ogent-armory-proposal*")))
    (with-current-buffer buffer
      (let ((inhibit-read-only t))
        (erase-buffer)
        (ogent-armory-proposal-mode)
        (insert "#+title: " (or (plist-get action :title) "Proposal") "\n\n")
        (dolist (field '(:id :type :status :target-agent :cron :datetime
                             :provider :model :effort :runtime-mode))
          (when-let ((value (plist-get action field)))
            (insert (format "%s: %s\n" (substring (symbol-name field) 1) value))))
        (insert "\n* Review\n"
                (if (plist-get action :valid)
                    "Valid proposal. Approval records your decision; dispatch performs the action.\n"
                  (concat "Invalid proposal. Fix the errors before approval:\n"
                          (string-join (plist-get action :errors) "\n") "\n")))
        (insert "\n* Instruction\n" (or (plist-get action :prompt) "(none)") "\n")
        (goto-char (point-min))))
    (pop-to-buffer buffer)))

(defun ogent-armory-actions--update-buffer-status (status)
  "Set the current buffer action at point to STATUS."
  (let* ((id (or (tabulated-list-get-id)
                 (user-error "No Armory action at point")))
         (actions (ogent-armory-actions-read
                   ogent-armory-actions--root
                   ogent-armory-actions--conversation-id))
         (selected (seq-find (lambda (action) (equal (plist-get action :id) id)) actions))
         (_guard (progn
                   (when (ogent-armory-actions--claimed-p selected)
                     (user-error "This proposal has already entered dispatch"))
                   (when (equal status "approved")
                     (unless (plist-get selected :valid)
                       (user-error "Invalid proposal; press RET to review its errors")))))
         (updated (mapcar
                   (lambda (action)
                     (if (equal (plist-get action :id) id)
                         (plist-put (copy-sequence action) :status status)
                       action))
                   actions)))
    (ogent-armory-actions-store
     ogent-armory-actions--root
     ogent-armory-actions--conversation-id
     updated)
    (ogent-armory-actions-refresh)))

(defun ogent-armory-actions-approve-at-point ()
  "Approve the Armory action at point."
  (interactive)
  (ogent-armory-actions--update-buffer-status "approved"))

(defun ogent-armory-actions-reject-at-point ()
  "Reject the Armory action at point."
  (interactive)
  (ogent-armory-actions--update-buffer-status "rejected"))

(defun ogent-armory-actions-approve-buffer ()
  "Approve all Armory actions in this buffer."
  (interactive)
  (ogent-armory-actions-store
   ogent-armory-actions--root
   ogent-armory-actions--conversation-id
   (ogent-armory-actions-approve-all
    (ogent-armory-actions-read
     ogent-armory-actions--root
     ogent-armory-actions--conversation-id)))
  (ogent-armory-actions-refresh))

(defun ogent-armory-actions-reject-buffer ()
  "Reject all Armory actions in this buffer."
  (interactive)
  (ogent-armory-actions-store
   ogent-armory-actions--root
   ogent-armory-actions--conversation-id
   (ogent-armory-actions-reject-all
    (ogent-armory-actions-read
     ogent-armory-actions--root
     ogent-armory-actions--conversation-id)))
  (ogent-armory-actions-refresh))

(defun ogent-armory-actions-dispatch-buffer ()
  "Dispatch approved actions in this buffer."
  (interactive)
  (unwind-protect
      (ogent-armory-actions-dispatch
       ogent-armory-actions--root
       ogent-armory-actions--conversation-id
       (ogent-armory-actions-read
        ogent-armory-actions--root
        ogent-armory-actions--conversation-id))
    (ogent-armory-actions-refresh)))

(defun ogent-armory-actions--evil-local-keys ()
  "Install local Evil keys for Armory actions."
  (ogent-armory-evil-install-local-bindings ogent-armory-actions-mode-map))

(defun ogent-armory-actions--setup-evil ()
  "Set up Evil integration for Armory actions."
  (ogent-armory-evil-setup-mode
   'ogent-armory-actions-mode
   ogent-armory-actions-mode-map
   'ogent-armory-actions-mode-hook
   #'ogent-armory-actions--evil-local-keys))

(with-eval-after-load 'evil
  (ogent-armory-actions--setup-evil)
  (ogent-evil-display-mode-setup 'ogent-armory-proposal-mode
                                 ogent-armory-proposal-mode-map
                                 'ogent-armory-proposal-mode-hook))

(provide 'ogent-armory-actions)

;;; ogent-armory-actions.el ends here
