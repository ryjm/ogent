;;; ogent-armory-schedule.el --- Armory schedule and agenda views -*- lexical-binding: t; -*-

;;; Commentary:
;; Expands Armory job cron metadata, agent heartbeats, one-shot scheduled
;; tasks, and scheduled conversations into deterministic events.  The same
;; event data backs the schedule UI and Org agenda bridge.

;;; Code:

(require 'cl-lib)
(require 'org)
(require 'org-agenda)
(require 'seq)
(require 'subr-x)
(require 'tabulated-list)
(require 'time-date)
(require 'ogent-armory)
(require 'ogent-armory-evil)
(require 'ogent-armory-conversations)
(require 'ogent-armory-runner)

(defgroup ogent-armory-schedule nil
  "Armory schedule views and agenda integration."
  :group 'ogent-armory)

(defcustom ogent-armory-schedule-buffer-name-format "*ogent-armory-schedule:%s*"
  "Format string used for Armory schedule buffer names."
  :type 'string
  :group 'ogent-armory-schedule)

(defvar-local ogent-armory-schedule--root nil
  "Armory root shown by the current schedule buffer.")

(defvar-local ogent-armory-schedule--view 'week
  "Current schedule view, one of `day', `week', or `month'.")

(defvar-local ogent-armory-schedule--date nil
  "Anchor date for the current schedule buffer.")

(defvar-local ogent-armory-schedule--now nil
  "Current time reference for the current schedule buffer.")

(defvar-local ogent-armory-schedule--range nil
  "Current schedule time range as a plist.")

(defvar-local ogent-armory-schedule--events nil
  "Events displayed by the current schedule buffer.")

(defun ogent-armory-schedule-parse-time (value)
  "Return VALUE as an Emacs time value."
  (cond
   ((null value) nil)
   ((or (integerp value) (floatp value) (consp value)) value)
   ((stringp value)
    (date-to-time value))
   (t (user-error "Unsupported Armory schedule time: %S" value))))

(defun ogent-armory-schedule--minute-time (time)
  "Return TIME with seconds cleared."
  (let ((decoded (decode-time time)))
    (encode-time 0
                 (nth 1 decoded)
                 (nth 2 decoded)
                 (nth 3 decoded)
                 (nth 4 decoded)
                 (nth 5 decoded)
                 (nth 8 decoded))))

(defun ogent-armory-schedule--minute-iso (time)
  "Return TIME formatted as a stable local minute string."
  (format-time-string "%Y-%m-%dT%H:%M"
                      (ogent-armory-schedule--minute-time time)))

(defun ogent-armory-schedule--root-key (root key)
  "Qualify a legacy or stored occurrence KEY with its current ROOT."
  (concat (directory-file-name (file-truename root)) "::"
          (string-join (last (split-string key "::") 4) "::")))

(defun ogent-armory-schedule-key
    (agent source-type source-id time &optional root)
  "Return a key for AGENT, SOURCE-TYPE, SOURCE-ID and TIME under ROOT.
Omit ROOT only to reproduce a legacy key."
  (let ((key (format "%s::%s::%s::%s" agent source-type (or source-id "--")
                     (ogent-armory-schedule--minute-iso time))))
    (if root (ogent-armory-schedule--root-key root key) key)))

(defun ogent-armory-schedule--time< (left right)
  "Return non-nil when LEFT is before RIGHT."
  (time-less-p (ogent-armory-schedule-parse-time left)
               (ogent-armory-schedule-parse-time right)))

(defun ogent-armory-schedule--time<= (left right)
  "Return non-nil when LEFT is before or equal to RIGHT."
  (not (ogent-armory-schedule--time< right left)))

(defun ogent-armory-schedule--range-contains-p (time start end)
  "Return non-nil when TIME is inside the half-open START END range."
  (and (ogent-armory-schedule--time<= start time)
       (ogent-armory-schedule--time< time end)))

(defun ogent-armory-schedule--day-start (time)
  "Return local midnight for TIME."
  (let ((decoded (decode-time time)))
    (encode-time 0 0 0
                 (nth 3 decoded)
                 (nth 4 decoded)
                 (nth 5 decoded)
                 (nth 8 decoded))))

(defun ogent-armory-schedule--add-days (time days)
  "Return TIME moved by DAYS days."
  (time-add time (days-to-time days)))

(defun ogent-armory-schedule--week-start (time)
  "Return the Monday local midnight for the week containing TIME."
  (let* ((start (ogent-armory-schedule--day-start time))
         (weekday (nth 6 (decode-time start)))
         (offset (mod (1- weekday) 7)))
    (ogent-armory-schedule--add-days start (- offset))))

(defun ogent-armory-schedule--month-start (time)
  "Return local midnight on the first day of TIME's month."
  (let ((decoded (decode-time time)))
    (encode-time 0 0 0 1 (nth 4 decoded) (nth 5 decoded) (nth 8 decoded))))

(defun ogent-armory-schedule--month-end (time)
  "Return local midnight on the first day after TIME's month."
  (let* ((decoded (decode-time time))
         (month (nth 4 decoded))
         (year (nth 5 decoded)))
    (if (= month 12)
        (encode-time 0 0 0 1 1 (1+ year) (nth 8 decoded))
      (encode-time 0 0 0 1 (1+ month) year (nth 8 decoded)))))

(defun ogent-armory-schedule--range (date view)
  "Return the schedule range for DATE and VIEW."
  (let* ((time (or (ogent-armory-schedule-parse-time date)
                   (current-time)))
         (view (or view 'week)))
    (pcase view
      ('day
       (let ((start (ogent-armory-schedule--day-start time)))
         (list :start start
               :end (ogent-armory-schedule--add-days start 1))))
      ('week
       (let ((start (ogent-armory-schedule--week-start time)))
         (list :start start
               :end (ogent-armory-schedule--add-days start 7))))
      ('month
       (let ((start (ogent-armory-schedule--month-start time)))
         (list :start start
               :end (ogent-armory-schedule--month-end start))))
      (_
       (user-error "Unknown Armory schedule view: %s" view)))))

(defun ogent-armory-schedule--cron-match-p (fields time)
  "Return non-nil when parsed cron FIELDS match TIME."
  (let* ((decoded (decode-time time))
         (minute (nth 1 decoded))
         (hour (nth 2 decoded))
         (day (nth 3 decoded))
         (month (nth 4 decoded))
         (weekday (nth 6 decoded)))
    (and (member minute (nth 0 fields))
         (member hour (nth 1 fields))
         (member day (nth 2 fields))
         (member month (nth 3 fields))
         (member weekday (nth 4 fields)))))

(defun ogent-armory-schedule--cron-times (cron start end)
  "Return run times for CRON inside START and END."
  (let ((fields (ogent-armory--cron-expression-fields cron))
        (cursor (ogent-armory-schedule--minute-time start))
        times)
    (when fields
      (while (ogent-armory-schedule--time< cursor end)
        (when (and (ogent-armory-schedule--time<= start cursor)
                   (ogent-armory-schedule--cron-match-p fields cursor))
          (push cursor times))
        (setq cursor (time-add cursor (seconds-to-time 60)))))
    (nreverse times)))

(cl-defun ogent-armory-schedule--event
    (&key root agent source-type source-id title time path job owner-task)
  "Return one Armory schedule event for ROOT and AGENT.
Use SOURCE-TYPE, SOURCE-ID, TITLE, TIME, PATH, JOB, and OWNER-TASK
as event metadata."
  (let* ((minute (ogent-armory-schedule--minute-iso time))
         (key (ogent-armory-schedule-key
               agent source-type source-id time root)))
    (list :root root
          :agent agent
          :source-type source-type
          :source-id source-id
          :title title
          :time (ogent-armory-schedule--minute-time time)
          :minute-iso minute
          :schedule-key key
          :path path
          :job job
          :owner-task owner-task)))

(defun ogent-armory-schedule--agent-enabled-p (agent)
  "Return non-nil when AGENT can receive scheduled work."
  (and (plist-get agent :active) (not (plist-get agent :archived))))

(defun ogent-armory-schedule--active-target-p (root slug)
  "Return non-nil when SLUG resolves to an enabled agent under ROOT."
  (and slug
       (condition-case nil
           (ogent-armory-schedule--agent-enabled-p
            (ogent-armory-resolve-agent root slug :include-visible t))
         (user-error nil))))

(defun ogent-armory-schedule--job-enabled-p (job)
  "Return non-nil when JOB is enabled for schedule expansion."
  (and (plist-get job :enabled)
       (not (plist-get job :archived))))

(defun ogent-armory-schedule--job-events (root agent job start end)
  "Return schedule events for JOB owned by AGENT under ROOT."
  (let* ((agent-slug (plist-get agent :slug))
         (job-id (plist-get job :id))
         (title (or (plist-get job :name) job-id))
         (path (ogent-armory-job-file root agent-slug job-id))
         events)
    (when (and (ogent-armory-schedule--agent-enabled-p agent)
               (ogent-armory-schedule--job-enabled-p job))
      (cl-flet ((add-event (type time)
                  (push (ogent-armory-schedule--event
                         :root root :agent agent-slug
                         :source-type type :source-id job-id
                         :title title :time time :path path :job job
                         :owner-task (plist-get job :owner-task))
                        events)))
        (when-let* ((cron (ogent-armory--blank-to-nil (plist-get job :cron))))
          (dolist (time (ogent-armory-schedule--cron-times cron start end))
            (add-event 'job time)))
        (when-let* ((run-after (ogent-armory--blank-to-nil
                                (plist-get job :run-after))))
          (let ((time (ogent-armory-schedule-parse-time run-after)))
            (when (ogent-armory-schedule--range-contains-p time start end)
              (add-event 'task time))))))
    (nreverse events)))

(defun ogent-armory-schedule--heartbeat-events (root agent start end)
  "Return heartbeat schedule events for AGENT under ROOT."
  (let ((agent-slug (plist-get agent :slug))
        (heartbeat (ogent-armory--blank-to-nil
                    (plist-get agent :heartbeat)))
        events)
    (when (and heartbeat
               (ogent-armory-schedule--agent-enabled-p agent)
               (ogent-armory--cron-expression-p heartbeat))
      (dolist (time (ogent-armory-schedule--cron-times heartbeat start end))
        (push (ogent-armory-schedule--event
               :root root
               :agent agent-slug
               :source-type 'heartbeat
               :source-id nil
               :title (format "%s heartbeat"
                              (or (plist-get agent :name) agent-slug))
               :time time
               :path (plist-get agent :path))
              events)))
    (nreverse events)))

(defun ogent-armory-schedule--conversation-map (roots)
  "Return a hash table mapping schedule keys to conversations under ROOTS."
  (let ((table (make-hash-table :test 'equal)))
    (dolist (root (if (listp roots) roots (list roots)))
      (dolist (conversation (ogent-armory-conversation-list root))
        (when-let* ((key (plist-get conversation :scheduled-key)))
          (puthash (ogent-armory-schedule--root-key root key)
                   conversation table))))
    table))

(defun ogent-armory-schedule--queued-p (conversation)
  "Return non-nil when CONVERSATION awaits its first scheduled run."
  (and (plist-get conversation :scheduled-at)
       (equal (plist-get conversation :status) "idle")
       (not (or (plist-get conversation :started)
                (plist-get conversation :completed)
                (plist-get conversation :archived)
                (plist-get conversation :awaiting-input)))))

(defun ogent-armory-schedule--state (event conversation now)
  "Return EVENT state using CONVERSATION and NOW."
  (cond
   ((ogent-armory-schedule--queued-p conversation)
    (if (ogent-armory-schedule--time<=
         (plist-get conversation :scheduled-at) now)
        'missed
      'upcoming))
   (conversation
    (intern (or (plist-get conversation :status) "done")))
   ((ogent-armory-schedule--time< (plist-get event :time) now)
    'missed)
   (t 'upcoming)))

(defun ogent-armory-schedule--link-event (event conversation-table now)
  "Return EVENT annotated with CONVERSATION-TABLE linkage and state.
Use NOW to classify missed events."
  (let* ((conversation (gethash (plist-get event :schedule-key)
                                conversation-table))
         (state (ogent-armory-schedule--state event conversation now)))
    (append
     event
     (list :state state
           :conversation-id (plist-get conversation :id)
           :conversation-path (plist-get conversation :path)
           :conversation conversation))))

(defun ogent-armory-schedule--key-source (key fallback-id)
  "Return source metadata parsed from schedule KEY.
FALLBACK-ID is used when KEY does not have the stable Armory shape."
  (let ((parts (and key (last (split-string key "::") 4))))
    (if (= (length parts) 4)
        (list :source-type (intern (nth 1 parts))
              :source-id (nth 2 parts))
      (list :source-type 'manual
            :source-id fallback-id))))

(defun ogent-armory-schedule--manual-events (roots start end generated now)
  "Return scheduled manual events from ROOTS between START and END.
Use GENERATED and NOW to suppress duplicates and classify events."
  (let ((seen (make-hash-table :test 'equal))
        events)
    (dolist (event generated)
      (puthash (plist-get event :schedule-key) t seen))
    (dolist (root (if (listp roots) roots (list roots)))
      (dolist (conversation (ogent-armory-conversation-list root))
        (when-let* ((scheduled-at (plist-get conversation :scheduled-at)))
          (let* ((time (ogent-armory-schedule-parse-time scheduled-at))
                 (stored (plist-get conversation :scheduled-key))
                 (key (if stored
                          (ogent-armory-schedule--root-key root stored)
                        (ogent-armory-schedule-key
                         (or (plist-get conversation :agent) "manual")
                         'manual (plist-get conversation :id) time root)))
                 (source (ogent-armory-schedule--key-source
                          key
                          (plist-get conversation :id))))
            (when (and (not (gethash key seen))
                       (ogent-armory-schedule--range-contains-p time start end)
                       (or (not (ogent-armory-schedule--queued-p conversation))
                           (ogent-armory-schedule--active-target-p
                            root (plist-get conversation :agent))))
              (puthash key t seen)
              (push (append
                     (list :root root
                           :agent (plist-get conversation :agent)
                           :source-type (plist-get source :source-type)
                           :source-id (plist-get source :source-id)
                           :title (or (plist-get conversation :title)
                                      (plist-get conversation :id))
                           :time (ogent-armory-schedule--minute-time time)
                           :minute-iso
                           (ogent-armory-schedule--minute-iso time)
                           :schedule-key key
                           :state (ogent-armory-schedule--state
                                   (list :time time)
                                   conversation
                                   now)
                           :conversation-id (plist-get conversation :id)
                           :conversation-path (plist-get conversation :path)
                           :conversation conversation
                           :path (plist-get conversation :path)))
                    events))))))
    (nreverse events)))

(defun ogent-armory-schedule--local-agent-p (agent)
  "Return non-nil when AGENT jobs are stored in a Armory agents directory."
  (memq (plist-get agent :scope) '(armory visible)))

;;;###autoload
(cl-defun ogent-armory-schedule-events
    (directory start end &key now (include-visible t))
  "Return schedule events under DIRECTORY from START until END.
Use NOW for missed-run detection and INCLUDE-VISIBLE for visible child Armories."
  (let* ((candidate (ogent-armory--directory directory))
         (root (directory-file-name
                (file-truename
                 (ogent-armory--directory
                  (or (ogent-armory-find-root candidate)
                      candidate)))))
         (start (ogent-armory-schedule-parse-time start))
         (end (ogent-armory-schedule-parse-time end))
         (now (or (ogent-armory-schedule-parse-time now)
                  (current-time)))
         (conversation-roots (if include-visible
                                 (ogent-armory-visible-armories root)
                               (list root)))
         events)
    (dolist (agent (ogent-armory-agent-records
                    root
                    :include-visible include-visible))
      (let ((source-root (or (plist-get agent :source-root) root)))
        (setq events
              (append events
                      (ogent-armory-schedule--heartbeat-events
                       source-root agent start end)))
        (when (ogent-armory-schedule--local-agent-p agent)
          (dolist (job (ogent-armory-list-jobs
                        source-root
                        (plist-get agent :slug)))
            (setq events
                  (append events
                          (ogent-armory-schedule--job-events
                           source-root agent job start end)))))))
    (let* ((conversation-table
            (ogent-armory-schedule--conversation-map conversation-roots))
           (linked (mapcar (lambda (event)
                             (ogent-armory-schedule--link-event
                              event
                              conversation-table
                              now))
                           events)))
      (seq-sort-by
       (lambda (event)
         (plist-get event :minute-iso))
       #'string<
       (append linked
               (ogent-armory-schedule--manual-events
                conversation-roots start end linked now))))))

(cl-defun ogent-armory-agenda-files (directory &key (include-visible t))
  "Return Org agenda files for DIRECTORY according to INCLUDE-VISIBLE."
  (let* ((candidate (ogent-armory--directory directory))
         (root (directory-file-name
                (file-truename
                 (ogent-armory--directory
                  (or (ogent-armory-find-root candidate)
                      candidate)))))
         (roots (if include-visible
                    (ogent-armory-visible-armories root)
                  (list root)))
         files)
    (dolist (armory-root roots)
      (setq files (append files (ogent-armory-org-files armory-root))))
    (seq-sort #'string<
              (delete-dups
               (seq-filter #'file-readable-p
                           (mapcar #'expand-file-name files))))))

(defmacro ogent-armory-with-agenda-files (directory &rest body)
  "Run BODY with `org-agenda-files' bound to Armory files under DIRECTORY."
  (declare (indent 1) (debug t))
  `(let ((org-agenda-files (ogent-armory-agenda-files ,directory)))
     ,@body))

;;;###autoload
(defun ogent-armory-agenda (&optional directory)
  "Open Org agenda over Armory files under DIRECTORY.
The Armory file set is also installed buffer-locally in the agenda
buffer so refresh commands such as `org-agenda-redo' keep the
Armory scope instead of falling back to the global
`org-agenda-files'."
  (interactive
   (list (or (ogent-armory-find-root)
             (read-directory-name "Armory root: "))))
  (let* ((root (or directory default-directory))
         (files (ogent-armory-agenda-files root)))
    (let ((org-agenda-files files))
      (call-interactively #'org-agenda))
    (when-let* ((buf (if (boundp 'org-agenda-buffer) org-agenda-buffer
                       (get-buffer org-agenda-buffer-name)))
                ((buffer-live-p buf)))
      (with-current-buffer buf
        (setq-local org-agenda-files files)))))

;;; Control-plane agenda

(declare-function ogent-armory-actions--claimed-p "ogent-armory-actions" (action))
(declare-function ogent-armory-actions--update "ogent-armory-actions"
                  (root conversation-id transform))

(defcustom ogent-armory-agenda-control-plane-key "A"
  "Dispatch key for the Armory control-plane agenda custom command."
  :type 'string
  :group 'ogent-armory-schedule)

(defvar-local ogent-armory-agenda--root nil
  "Armory root scoped buffer-locally to a control-plane agenda buffer.")

(defun ogent-armory-agenda-control-plane-command ()
  "Return the control-plane `org-agenda-custom-commands' entry.
Compose three blocks over the Armory agenda scope: currently
RUNNING runs, FAILED runs needing retry, and pending action
proposals awaiting approval, matched through their
`OGENT_ACTION_STATUS' property drawers."
  (list ogent-armory-agenda-control-plane-key
        "Armory control plane"
        '((todo "RUNNING"
                ((org-agenda-overriding-header "Running Armory runs")))
          (todo "FAILED"
                ((org-agenda-overriding-header
                  "Failed Armory runs (r to retry)")))
          (tags "OGENT_ACTION_STATUS=\"pending\""
                ((org-agenda-overriding-header
                  "Pending Armory actions (a to approve)"))))
        nil))

(defun ogent-armory-agenda--marker ()
  "Return the source Org marker for the agenda line at point."
  (or (org-get-at-bol 'org-marker)
      (org-get-at-bol 'org-hd-marker)
      (user-error "No Org agenda entry at point")))

(defun ogent-armory-agenda--entry ()
  "Return a plist describing the Armory entry behind the agenda line at point.
Read the headline's TODO state and OGENT_* properties from the
property drawer behind the line's Org marker."
  (let* ((marker (ogent-armory-agenda--marker))
         (buffer (marker-buffer marker)))
    (unless (buffer-live-p buffer)
      (user-error "Buffer for the agenda entry at point is gone"))
    (with-current-buffer buffer
      (org-with-wide-buffer
       (goto-char marker)
       (org-back-to-heading t)
       (list :file (buffer-file-name)
             :todo (org-get-todo-state)
             :agent (ogent-armory--blank-to-nil
                     (org-entry-get nil "OGENT_AGENT"))
             :job-id (ogent-armory--blank-to-nil
                      (org-entry-get nil "OGENT_JOB_ID"))
             :conversation-id (ogent-armory--blank-to-nil
                               (org-entry-get nil "OGENT_CONVERSATION_ID"))
             :action-id (ogent-armory--blank-to-nil
                         (org-entry-get nil "OGENT_ACTION_ID")))))))

(defun ogent-armory-agenda--resolve-root (file)
  "Return the Armory root for the current agenda buffer or FILE."
  (or ogent-armory-agenda--root
      (and file (ogent-armory-find-root (file-name-directory file)))
      (user-error "No Armory root for the agenda entry at point")))

(defun ogent-armory-agenda--dispatch-run (entry)
  "Dispatch ENTRY's agent job to `ogent-armory-run-job'."
  (let ((agent (plist-get entry :agent))
        (job-id (plist-get entry :job-id)))
    (unless (and agent job-id)
      (user-error "No runnable Armory job at point"))
    (ogent-armory-run-job
     (ogent-armory-agenda--resolve-root (plist-get entry :file))
     agent job-id)))

(defun ogent-armory-agenda-run ()
  "Run the Armory job behind the agenda headline at point.
Resolve the agent and job id from the headline's property drawer."
  (interactive)
  (ogent-armory-agenda--dispatch-run (ogent-armory-agenda--entry)))

(defun ogent-armory-agenda-retry ()
  "Retry the FAILED Armory run behind the agenda headline at point.
Signal an error unless the headline's TODO state is FAILED, then
dispatch the same job run as `ogent-armory-agenda-run'."
  (interactive)
  (let ((entry (ogent-armory-agenda--entry)))
    (unless (equal (plist-get entry :todo) "FAILED")
      (user-error "Entry at point is not a FAILED run"))
    (ogent-armory-agenda--dispatch-run entry)))

(defun ogent-armory-agenda-approve ()
  "Approve the pending Armory action behind the agenda headline at point.
Resolve the action id from the headline's property drawer, derive
the owning conversation from the actions file path, and check the
stored proposal while holding the actions file lock."
  (interactive)
  (let* ((entry (ogent-armory-agenda--entry))
         (action-id (or (plist-get entry :action-id)
                        (user-error "No Armory action at point")))
         (file (or (plist-get entry :file)
                   (user-error "Armory action at point has no file")))
         (conversation-id (file-name-nondirectory
                           (directory-file-name (file-name-directory file))))
         (root (ogent-armory-agenda--resolve-root file)))
    (require 'ogent-armory-actions)
    (ogent-armory-actions--update
     root conversation-id
     (lambda (actions)
       (let ((action (seq-find (lambda (item)
                                 (equal (plist-get item :id) action-id))
                               actions)))
         (unless (and (equal (plist-get action :status) "pending")
                      (plist-get action :valid)
                      (not (ogent-armory-actions--claimed-p action)))
           (user-error "Action %s is not a valid pending proposal" action-id))
         (cl-substitute (plist-put (copy-sequence action) :status "approved")
                        action actions :test #'eq))))
    (message "ogent: approved action %s" action-id)))

(defvar ogent-armory-agenda-actions-mode-map
  (let ((map (make-sparse-keymap)))
    (define-key map "R" #'ogent-armory-agenda-run)
    (define-key map (kbd "C-c R") #'ogent-armory-agenda-run)
    (define-key map "r" #'ogent-armory-agenda-retry)
    (define-key map (kbd "C-c r") #'ogent-armory-agenda-retry)
    (define-key map "a" #'ogent-armory-agenda-approve)
    (define-key map (kbd "C-c a") #'ogent-armory-agenda-approve)
    map)
  "Keymap for `ogent-armory-agenda-actions-mode'.")

(define-minor-mode ogent-armory-agenda-actions-mode
  "Bind Armory run, retry, and approve keys in a control-plane agenda.
`ogent-armory-agenda-control-plane' enables this mode buffer-locally
in the agenda buffer it builds, so `org-agenda-mode-map' stays
untouched and no global `org-agenda-mode-hook' entry or flag
handshake is needed; this mirrors how `ogent-armory-agenda' already
installs its file scope buffer-locally.  Refreshing the agenda still
works through \\`g'; \\`r' is rebound to retry in this view.

\\{ogent-armory-agenda-actions-mode-map}"
  :lighter " OgentCP"
  :keymap ogent-armory-agenda-actions-mode-map
  :group 'ogent-armory-schedule)

;;;###autoload
(defun ogent-armory-agenda-control-plane (&optional directory)
  "Open the composite Armory control-plane agenda for DIRECTORY.
Compose RUNNING runs, FAILED runs needing retry, and pending
actions awaiting approval into one Org agenda.  The custom command
entry is only let-bound (dynamically scoped) around the
`org-agenda' dispatch; afterward the Armory file scope and
`ogent-armory-agenda-actions-mode' are installed buffer-locally in
the resulting agenda buffer.  Neither `org-agenda-custom-commands'
nor `org-agenda-files' is mutated globally, and refresh commands
keep the Armory scope through the buffer-local file list."
  (interactive
   (list (or (ogent-armory-find-root)
             (read-directory-name "Armory root: "))))
  (let* ((root (or directory default-directory))
         (files (ogent-armory-agenda-files root)))
    (let ((org-agenda-files files)
          (org-agenda-custom-commands
           (cons (ogent-armory-agenda-control-plane-command)
                 org-agenda-custom-commands)))
      (org-agenda nil ogent-armory-agenda-control-plane-key))
    (when-let* ((buf (if (boundp 'org-agenda-buffer) org-agenda-buffer
                       (get-buffer org-agenda-buffer-name)))
                ((buffer-live-p buf)))
      (with-current-buffer buf
        (setq-local org-agenda-files files)
        (setq-local ogent-armory-agenda--root root)
        (ogent-armory-agenda-actions-mode 1)))))

(defun ogent-armory-schedule--state-label (state)
  "Return a display label for schedule STATE."
  (if (eq state 'awaiting-input) "awaiting" (format "%s" state)))

(defun ogent-armory-schedule--entry (event)
  "Return a tabulated-list entry for EVENT."
  (list
   event
   (vector
    (format-time-string "%Y-%m-%d %H:%M" (plist-get event :time))
    (ogent-armory-schedule--state-label (plist-get event :state))
    (symbol-name (plist-get event :source-type))
    (or (plist-get event :agent) "")
    (or (plist-get event :title) "")
    (or (plist-get event :schedule-key) ""))))

(defun ogent-armory-schedule--entries ()
  "Return schedule entries for the current buffer."
  (mapcar #'ogent-armory-schedule--entry ogent-armory-schedule--events))

(defun ogent-armory-schedule--range-label ()
  "Return a concise label for the current schedule range."
  (let ((start (plist-get ogent-armory-schedule--range :start))
        (end (plist-get ogent-armory-schedule--range :end)))
    (format "%s %s to %s"
            (capitalize (symbol-name ogent-armory-schedule--view))
            (format-time-string "%Y-%m-%d" start)
            (format-time-string "%Y-%m-%d" end))))

(defun ogent-armory-schedule--render ()
  "Render the current Armory schedule buffer."
  (let* ((range (ogent-armory-schedule--range
                 ogent-armory-schedule--date
                 ogent-armory-schedule--view))
         (start (plist-get range :start))
         (end (plist-get range :end)))
    (setq ogent-armory-schedule--range range)
    (setq ogent-armory-schedule--events
          (ogent-armory-schedule-events
           ogent-armory-schedule--root
           start
           end
           :now (or ogent-armory-schedule--now (current-time))))
    (setq tabulated-list-entries #'ogent-armory-schedule--entries)
    (setq header-line-format
          (concat " Armory schedule: "
                  (ogent-armory-schedule--range-label)
                  "   C-c d day   C-c w week   C-c m month   C-c r run missed   RET open"))
    (tabulated-list-print t)))

(defvar ogent-armory-schedule-mode-map
  (let ((map (make-sparse-keymap)))
    (define-key map (kbd "RET") #'ogent-armory-schedule-open)
    (define-key map (kbd "<return>") #'ogent-armory-schedule-open)
    (define-key map (kbd "<kp-enter>") #'ogent-armory-schedule-open)
    (define-key map "R" #'ogent-armory-schedule-run-missed)
    (define-key map (kbd "C-c r") #'ogent-armory-schedule-run-missed)
    (define-key map "d" #'ogent-armory-schedule-day-view)
    (define-key map (kbd "C-c d") #'ogent-armory-schedule-day-view)
    (define-key map "w" #'ogent-armory-schedule-week-view)
    (define-key map (kbd "C-c w") #'ogent-armory-schedule-week-view)
    (define-key map "m" #'ogent-armory-schedule-month-view)
    (define-key map (kbd "C-c m") #'ogent-armory-schedule-month-view)
    (define-key map "g" #'ogent-armory-schedule-refresh)
    (define-key map (kbd "C-c g") #'ogent-armory-schedule-refresh)
    (define-key map "q" #'quit-window)
    map)
  "Keymap for `ogent-armory-schedule-mode'.")

(define-derived-mode ogent-armory-schedule-mode tabulated-list-mode
  "Armory-Schedule"
  "Major mode for Armory schedule events."
  :group 'ogent-armory-schedule
  (setq-local tabulated-list-format
              [("When" 17 t)
               ("State" 10 t)
               ("Source" 10 t)
               ("Agent" 14 t)
               ("Title" 30 t)
               ("Key" 0 t)])
  (setq-local tabulated-list-padding 2)
  (setq-local revert-buffer-function #'ogent-armory-schedule-refresh)
  (tabulated-list-init-header))

(defun ogent-armory-schedule--item ()
  "Return the schedule event at point."
  (or (tabulated-list-get-id)
      (user-error "No Armory schedule event at point")))

(defun ogent-armory-schedule-open ()
  "Open the conversation or source record for the schedule event at point."
  (interactive)
  (let* ((item (ogent-armory-schedule--item))
         (path (or (plist-get item :conversation-path)
                   (plist-get item :path))))
    (unless (and path (file-exists-p path))
      (user-error "No Armory schedule source at point"))
    (find-file path)))

(defun ogent-armory-schedule--check-target (event)
  "Refuse EVENT if its agent or queued conversation is no longer eligible."
  (let ((root (plist-get event :root))
        (agent (plist-get event :agent))
        (conversation (plist-get event :conversation)))
    (unless (ogent-armory-schedule--active-target-p root agent)
      (user-error "No active Armory agent for %s" agent))
    (when conversation
      (unless (and (ogent-armory-schedule--queued-p conversation)
                   (equal agent (plist-get conversation :agent))
                   (equal conversation
                          (ogent-armory-conversation-read
                           root (plist-get conversation :id))))
        (user-error "Scheduled conversation changed, refresh the schedule")))))

(defun ogent-armory-schedule--instruction (root id)
  "Return the pending user instruction for conversation ID under ROOT."
  (let ((turn (car (last (ogent-armory-conversation-read-turns root id)))))
    (or (and (equal (plist-get turn :role) "user")
             (ogent-armory--blank-to-nil (plist-get turn :content)))
        (user-error "No pending user instruction for conversation %s" id))))

(defun ogent-armory-schedule--run-event (event)
  "Run EVENT now with its scheduled key attached to the conversation."
  (ogent-armory-schedule--check-target event)
  (let* ((root (plist-get event :root))
         (agent (plist-get event :agent))
         (source-type (plist-get event :source-type))
         (conversation (plist-get event :conversation))
         (id (plist-get conversation :id))
         ;; A scheduled action's source id names the proposal, not a job.
         (job-id (unless id (plist-get (plist-get event :job) :id)))
         (instruction
          (cond
           (id (ogent-armory-schedule--instruction root id))
           ((not job-id)
            (format "Run the scheduled %s slot for %s at %s."
                    source-type agent (plist-get event :minute-iso)))))
         (plan (ogent-armory-runner-plan
                root
                agent
                :job-id job-id
                :instruction instruction
                :conversation-id id
                :turn-content (and id instruction)
                :trigger (or (plist-get conversation :trigger)
                             (symbol-name source-type))
                :conversation-title (plist-get event :title)
                :provider (plist-get conversation :provider)
                :model (plist-get conversation :model)
                :effort (plist-get conversation :effort)
                :parent-task (plist-get conversation :parent-task)
                :triggering-agent (plist-get conversation :triggering-agent)
                :spawn-depth (plist-get conversation :spawn-depth)
                :scheduled-at (or (plist-get conversation :scheduled-at)
                                  (plist-get event :minute-iso))
                :scheduled-key (plist-get event :schedule-key))))
    (when (ogent-armory-runner--confirm plan)
      (ogent-armory-schedule--check-target event)
      (ogent-armory-runner-start plan))))

;;; Scheduler

(defcustom ogent-armory-scheduler-roots nil
  "Armory root directories watched by `ogent-armory-scheduler-mode'."
  :type '(repeat directory)
  :group 'ogent-armory-schedule)

(defcustom ogent-armory-scheduler-interval 60
  "Seconds between Armory scheduler ticks."
  :type 'integer
  :group 'ogent-armory-schedule)

(defcustom ogent-armory-scheduler-auto-run t
  "When non-nil, run due Armory schedule events automatically.
When nil, each scheduler tick only announces due events via
`message' and leaves them for the manual run-missed flow in the
schedule buffer."
  :type 'boolean
  :group 'ogent-armory-schedule)

(defcustom ogent-armory-scheduler-catchup-window 300
  "Seconds of backlog the scheduler fires automatically per tick.
Events due earlier than this many seconds before the tick are left
for the manual run-missed flow, so waking from a long suspend does
not launch the whole missed backlog at once."
  :type 'integer
  :group 'ogent-armory-schedule)

(defvar ogent-armory-scheduler--timer nil
  "Repeating timer driving `ogent-armory-scheduler-tick'.")

(defvar ogent-armory-scheduler--last-tick nil
  "Time of the previous scheduler tick, or nil before the arming tick.")

(defvar ogent-armory-scheduler--fired (make-hash-table :test 'equal)
  "Schedule keys already fired by the scheduler in this session.")

(defun ogent-armory-scheduler--due-events (root window-start now)
  "Return unfired missed ROOT events between WINDOW-START and NOW."
  (seq-filter
   (lambda (event)
     (and (eq (plist-get event :state) 'missed)
          (not (gethash (plist-get event :schedule-key)
                        ogent-armory-scheduler--fired))))
   ;; Advance the exclusive bound by one picosecond to include NOW.
   (ogent-armory-schedule-events
    root window-start (time-add now '(0 0 0 1)) :now now)))

(defun ogent-armory-scheduler--fire (event)
  "Fire one due schedule EVENT, honoring the auto-run gate."
  (let ((key (plist-get event :schedule-key)))
    (puthash key t ogent-armory-scheduler--fired)
    (if ogent-armory-scheduler-auto-run
        (let ((ogent-armory-runner-confirm-before-run nil))
          (ogent-armory-schedule--run-event event))
      (message "ogent scheduler: %s due (auto-run disabled)" key))))

(defun ogent-armory-scheduler-tick (&optional now)
  "Fire Armory schedule events that came due since the previous tick.
NOW defaults to the current time.  The first tick after enabling
`ogent-armory-scheduler-mode' only arms the tick window and fires
nothing.  Events older than `ogent-armory-scheduler-catchup-window'
seconds at NOW are skipped.  Return the list of events processed."
  (let ((now (or now (current-time))))
    (if (null ogent-armory-scheduler--last-tick)
        (progn
          (setq ogent-armory-scheduler--last-tick now)
          nil)
      (let* ((floor-time (time-subtract
                          now ogent-armory-scheduler-catchup-window))
             (window-start (if (time-less-p
                                ogent-armory-scheduler--last-tick
                                floor-time)
                               floor-time
                             ogent-armory-scheduler--last-tick))
             fired)
        (dolist (root ogent-armory-scheduler-roots)
          (when (file-directory-p root)
            (condition-case root-err
                (dolist (event (ogent-armory-scheduler--due-events
                                root window-start now))
                  (condition-case event-err
                      (progn
                        (ogent-armory-scheduler--fire event)
                        (push event fired))
                    (error
                     (message "ogent scheduler: %s failed: %s"
                              (plist-get event :schedule-key)
                              (error-message-string event-err)))))
              (error
               (message "ogent scheduler: armory %s failed: %s"
                        root (error-message-string root-err))))))
        (setq ogent-armory-scheduler--last-tick now)
        (nreverse fired)))))

;;;###autoload
(define-minor-mode ogent-armory-scheduler-mode
  "Fire due Armory schedule events from an Emacs timer loop.
Watch the Armory roots in `ogent-armory-scheduler-roots' every
`ogent-armory-scheduler-interval' seconds and run due cron jobs,
agent heartbeats, and one-shot tasks through the Armory runner.
Events older than `ogent-armory-scheduler-catchup-window' seconds
stay manual via the schedule buffer's run-missed command."
  :global t
  :group 'ogent-armory-schedule
  (when ogent-armory-scheduler--timer
    (cancel-timer ogent-armory-scheduler--timer)
    (setq ogent-armory-scheduler--timer nil))
  (when ogent-armory-scheduler-mode
    (setq ogent-armory-scheduler--last-tick nil)
    (setq ogent-armory-scheduler--timer
          (run-with-timer ogent-armory-scheduler-interval
                          ogent-armory-scheduler-interval
                          #'ogent-armory-scheduler-tick))))

(defun ogent-armory-schedule-run-missed ()
  "Run the missed Armory schedule event at point."
  (interactive)
  (let ((event (ogent-armory-schedule--item)))
    (unless (eq (plist-get event :state) 'missed)
      (user-error "The selected schedule event is not missed"))
    (ogent-armory-schedule--run-event event)))

(defun ogent-armory-schedule-refresh (&rest _)
  "Refresh the current Armory schedule buffer."
  (interactive)
  (ogent-armory-schedule--render))

(defun ogent-armory-schedule-day-view ()
  "Switch the current schedule buffer to day view."
  (interactive)
  (setq ogent-armory-schedule--view 'day)
  (ogent-armory-schedule--render))

(defun ogent-armory-schedule-week-view ()
  "Switch the current schedule buffer to week view."
  (interactive)
  (setq ogent-armory-schedule--view 'week)
  (ogent-armory-schedule--render))

(defun ogent-armory-schedule-month-view ()
  "Switch the current schedule buffer to month view."
  (interactive)
  (setq ogent-armory-schedule--view 'month)
  (ogent-armory-schedule--render))

;;;###autoload
(cl-defun ogent-armory-schedule (&optional directory &key view date now)
  "Open the Armory schedule for DIRECTORY.
VIEW may be `day', `week', or `month'.  DATE anchors the range.  NOW is used
for deterministic missed-run detection."
  (interactive
   (list (or (ogent-armory-find-root)
             (read-directory-name "Armory root: "))))
  (let* ((root (directory-file-name
                (file-truename
                 (ogent-armory--directory
                  (or (ogent-armory-find-root
                       (ogent-armory--directory
                        (or directory default-directory)))
                      directory
                      default-directory)))))
         (buffer (get-buffer-create
                  (format ogent-armory-schedule-buffer-name-format
                          (file-name-nondirectory root)))))
    (with-current-buffer buffer
      (ogent-armory-schedule-mode)
      (setq ogent-armory-schedule--root root)
      (setq ogent-armory-schedule--view (or view 'week))
      (setq ogent-armory-schedule--date (or date (current-time)))
      (setq ogent-armory-schedule--now now)
      (setq default-directory (file-name-as-directory root))
      (ogent-armory-schedule--render))
    (when (called-interactively-p 'interactive)
      (pop-to-buffer buffer))
    buffer))

(defun ogent-armory-schedule--evil-local-keys ()
  "Install local Evil keys for Armory schedule."
  (ogent-armory-evil-install-local-bindings ogent-armory-schedule-mode-map))

(defun ogent-armory-schedule--setup-evil ()
  "Set up Evil integration for Armory schedule."
  (ogent-armory-evil-setup-mode
   'ogent-armory-schedule-mode
   ogent-armory-schedule-mode-map
   'ogent-armory-schedule-mode-hook
   #'ogent-armory-schedule--evil-local-keys))

(with-eval-after-load 'evil
  (ogent-armory-schedule--setup-evil))

(provide 'ogent-armory-schedule)

;;; ogent-armory-schedule.el ends here
