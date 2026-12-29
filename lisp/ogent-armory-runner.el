;;; ogent-armory-runner.el --- Run Org armory agents via local CLIs -*- lexical-binding: t; -*-

;;; Commentary:
;; Runs Armory agents through locally authenticated coding CLIs.  The runner
;; plans commands from Org persona and job records, starts the process, and
;; stores the resulting transcript in the canonical Org conversation store.

;;; Code:

(require 'cl-lib)
(require 'json)
(require 'org)
(require 'subr-x)
(require 'ogent-armory)
(require 'ogent-armory-adapter)
(require 'ogent-armory-conversations)
(require 'ogent-armory-settings)
(require 'ogent-issues-br)

(declare-function ogent-armory-actions-parse "ogent-armory-actions" (text))
(declare-function ogent-armory-actions-validate "ogent-armory-actions")
(declare-function ogent-armory-actions--merge "ogent-armory-actions"
                  (directory conversation-id actions))
(declare-function make-term "term"
                  (name program &optional startfile &rest switches))
(declare-function ogent-armory-native-start "ogent-armory-native" (plan))
(declare-function ogent-armory-native-running-p "ogent-armory-native"
                  (directory conversation-id))
(declare-function ogent-armory-native-stop "ogent-armory-native")

(defgroup ogent-armory-runner nil
  "Run Org Armory agents through subscription-authenticated CLIs."
  :group 'ogent-armory
  :prefix "ogent-armory-runner-")

(defcustom ogent-armory-codex-executable "codex"
  "Executable used for Codex CLI agents."
  :type 'string
  :group 'ogent-armory-runner)

(defcustom ogent-armory-claude-executable "claude"
  "Executable used for Claude Code agents."
  :type 'string
  :group 'ogent-armory-runner)

(defcustom ogent-armory-gemini-executable "gemini"
  "Executable used for Gemini CLI agents."
  :type 'string
  :group 'ogent-armory-runner)

(defcustom ogent-armory-cursor-executable "cursor-agent"
  "Executable used for Cursor Agent CLI agents."
  :type 'string
  :group 'ogent-armory-runner)

(defcustom ogent-armory-opencode-executable "opencode"
  "Executable used for OpenCode agents."
  :type 'string
  :group 'ogent-armory-runner)

(defcustom ogent-armory-pi-executable "pi"
  "Executable used for Pi CLI agents."
  :type 'string
  :group 'ogent-armory-runner)

(defcustom ogent-armory-grok-executable "grok"
  "Executable used for Grok CLI agents."
  :type 'string
  :group 'ogent-armory-runner)

(defcustom ogent-armory-copilot-executable "copilot"
  "Executable used for GitHub Copilot CLI agents."
  :type 'string
  :group 'ogent-armory-runner)

(defcustom ogent-armory-runner-confirm-before-run t
  "When non-nil, ask before starting a CLI agent from an interactive command."
  :type 'boolean
  :group 'ogent-armory-runner)

(defcustom ogent-armory-runner-response-contract
  (string-join
   '("Armory response contract:"
     "Output grammar:"
     "- Return one Org subtree body that can be inserted below an existing level-one turn heading."
     "- Start visible sections at level ** or deeper. Never emit a single-star Org heading."
     "- Use Org markup and syntax, not Markdown # headings or [label](url) links."
     "- Use Org lists, TODO items, tables, links, and named src blocks where they improve navigation."
     "- Use #+begin_src and #+end_src for code or logs. Do not use Markdown triple-backtick fences."
     "- Use Org file links for durable artifacts, for example [[file:notes/plan.org][plan]]."
     "- Keep preambles out. Begin with the first useful Org heading or list item."
     "Common failures to avoid:"
     "- Do not emit raw JSON outside Armory protocol blocks."
     "- Do not put the answer in a Markdown code fence."
     "- Do not write naked file paths when an Org file link is clearer."
     "- Do not copy the example content below.")
   "\n")
  "Shared Armory response grammar appended to runner prompts."
  :type 'string
  :group 'ogent-armory-runner)

(defcustom ogent-armory-runner-response-templates
  '((implementation .
                    "Implementation response shape:
** Changed
- ...
** Verification
- ...
** Notes
- ...")
    (review .
            "Review response shape:
** Findings
- ...
** Risks
- ...
** Tests
- ...")
    (research .
              "Research response shape:
** Answer
- ...
** Sources
- ...
** Open Questions
- ...")
    (planning .
              "Planning response shape:
** Decision
- ...
** Tradeoffs
- ...
** Milestones
- ...")
    (general .
             "General response shape:
** Summary
- ...
** Details
- ...
** Next Actions
- ..."))
  "Response shape templates keyed by Armory run type."
  :type '(alist :key-type symbol :value-type string)
  :group 'ogent-armory-runner)

(defcustom ogent-armory-runner-codex-sandbox "workspace-write"
  "Sandbox mode passed to `codex exec'."
  :type '(choice (const "read-only")
                 (const "workspace-write")
                 (const "danger-full-access"))
  :group 'ogent-armory-runner)

(defcustom ogent-armory-runner-ensure-beads-redirect t
  "Ensure beads worktree redirects before starting agent runs.
When non-nil and a run's workspace lives inside a linked git
worktree, write the `.beads/redirect' pointer (see
`ogent-issues-br-ensure-worktree-redirect') so the agent's br
commands operate on the main checkout's database instead of forking
a divergent per-worktree copy."
  :type 'boolean
  :group 'ogent-armory-runner)

(defcustom ogent-armory-runner-codex-approval "on-request"
  "Approval policy passed to the Codex CLI."
  :type '(choice (const "untrusted")
                 (const "on-request")
                 (const "never"))
  :group 'ogent-armory-runner)

(defcustom ogent-armory-runner-codex-skip-git-repo-check t
  "When non-nil, pass `--skip-git-repo-check' to `codex exec'."
  :type 'boolean
  :group 'ogent-armory-runner)

(defcustom ogent-armory-runner-claude-permission-mode "dontAsk"
  "Permission mode passed to Claude Code background runs."
  :type '(choice (const "default")
                 (const "plan")
                 (const "acceptEdits")
                 (const "auto")
                 (const "bypassPermissions")
                 (const "dontAsk"))
  :group 'ogent-armory-runner)

(defvar ogent-armory-runner--processes nil
  "Active Armory runner processes.")

(defvar ogent-armory-runner-finished-hook nil
  "Hook called with the completed plan and exit status after persistence.
Both native and CLI runs use the same completion boundary.")

(defun ogent-armory-runner-running-p (agent-slug)
  "Return non-nil when AGENT-SLUG has a live Armory runner process."
  (cl-some
   (lambda (process)
     (let* ((plan (process-get process 'ogent-armory-plan))
            (agent (plist-get plan :agent)))
       (and (process-live-p process)
            (equal (plist-get agent :slug) agent-slug))))
   ogent-armory-runner--processes))

(defun ogent-armory-runner--blank-to-nil (value)
  "Return nil when VALUE is nil or blank."
  (when (and value (not (string-blank-p value)))
    value))

(defun ogent-armory-runner-normalize-provider (provider)
  "Return canonical provider symbol for PROVIDER."
  (ogent-armory-adapter-normalize-provider provider))

(defun ogent-armory-runner--workspace (root agent)
  "Return the workspace path for AGENT under ROOT."
  (let ((workspace (ogent-armory-runner--blank-to-nil
                    (plist-get agent :workspace))))
    (file-name-as-directory
     (file-truename
      (cond
       ((or (null workspace) (equal workspace "/")) root)
       ((file-name-absolute-p workspace) workspace)
       (t (expand-file-name workspace root)))))))

(defun ogent-armory-runner--effective (agent job key)
  "Return KEY from JOB when present, otherwise from AGENT."
  (or (and job (ogent-armory-runner--blank-to-nil (plist-get job key)))
      (ogent-armory-runner--blank-to-nil (plist-get agent key))))

(defun ogent-armory-runner--setting (settings key)
  "Return nonblank KEY from SETTINGS."
  (ogent-armory-runner--blank-to-nil (plist-get settings key)))

(defun ogent-armory-runner--runtime-symbol (value)
  "Return VALUE as a runtime mode symbol, or nil when VALUE is blank."
  (when-let ((text (ogent-armory-runner--blank-to-nil
                    (and value (format "%s" value)))))
    (intern text)))

(defun ogent-armory-runner--claude-permission-mode (agent)
  "Return the safe Claude Code permission mode for AGENT."
  (let ((mode (or (ogent-armory-runner--blank-to-nil
                   (plist-get agent :permission-mode))
                  (ogent-armory-runner--blank-to-nil
                   ogent-armory-runner-claude-permission-mode))))
    (if (or (null mode) (equal mode "default"))
        "dontAsk"
      mode)))

(defun ogent-armory-runner--format-context-value (label value)
  "Return a Armory run context line for LABEL and VALUE."
  (when-let ((text (ogent-armory-runner--blank-to-nil
                    (and value (format "%s" value)))))
    (format "- %s: %s" label text)))

(defun ogent-armory-runner--run-context-contract (context)
  "Return prompt text describing Armory runtime CONTEXT."
  (string-join
   (delq
    nil
    (list
     "Armory run context:"
     (ogent-armory-runner--format-context-value
      "Armory root" (plist-get context :root))
     (ogent-armory-runner--format-context-value
      "Workspace" (plist-get context :workspace))
     (ogent-armory-runner--format-context-value
      "Provider" (plist-get context :provider))
     (ogent-armory-runner--format-context-value
      "Model" (plist-get context :model))
     (ogent-armory-runner--format-context-value
      "Effort" (plist-get context :effort))
     (ogent-armory-runner--format-context-value
      "Runtime" (plist-get context :runtime-mode))))
   "\n"))

(defun ogent-armory-runner--response-kind (agent job instruction)
  "Return the response template kind for AGENT, JOB, and INSTRUCTION."
  (let* ((tags (append (plist-get agent :tags)
                       (and job (plist-get job :tags))))
         (text (downcase
                (string-join
                 (delq
                  nil
                  (append
                   (list (plist-get agent :role)
                         (plist-get agent :body)
                         (and job (plist-get job :id))
                         (and job (plist-get job :name))
                         (and job (plist-get job :body))
                         instruction)
                   tags))
                 " "))))
    (cond
     ((string-match-p
       "implement\\|build\\|fix\\|patch\\|refactor\\|ship\\|edit\\|code\\|change"
       text)
      'implementation)
     ((string-match-p
       "review\\|audit\\|critique\\|verify\\|validation\\|test\\|risk\\|qa"
       text)
      'review)
     ((string-match-p
       "research\\|investigate\\|source\\|study\\|compare\\|survey"
       text)
      'research)
     ((string-match-p
       "plan\\|design\\|spec\\|roadmap\\|milestone\\|tradeoff\\|decision"
       text)
      'planning)
     (t 'general))))

(defun ogent-armory-runner--response-template (agent job instruction)
  "Return the selected response template for AGENT, JOB, and INSTRUCTION."
  (or (cdr (assq (ogent-armory-runner--response-kind
                  agent job instruction)
                 ogent-armory-runner-response-templates))
      (cdr (assq 'general ogent-armory-runner-response-templates))))

(defun ogent-armory-runner--response-example ()
  "Return a compact good Armory response example."
  (string-join
   '("Example Armory response:"
     "** Summary"
     "- Shipped the focused change and kept the durable record readable."
     "** Findings"
     "- [[file:lisp/ogent-armory-runner.el][runner]] now emits a stricter Org response contract."
     "** Verification"
     "- =make test= passed for the touched Armory suites."
     "#+begin_armory"
     "SUMMARY: Tightened Armory output shape."
     "CONTEXT: Future runs should read cleanly in the conversation buffer."
     "ARTIFACT: lisp/ogent-armory-runner.el"
     "#+end_armory")
   "\n"))

(defun ogent-armory-runner--machine-footer-contract ()
  "Return the machine-readable Armory footer contract."
  (string-join
   '("Machine footer:"
     "- Put exactly one Armory metadata block at the very end of the response."
     "- The visible answer should stand alone without this footer."
     "- The metadata block may contain multiple ARTIFACT lines."
     "- Use ARTIFACT: none when no artifact exists."
     "#+begin_armory"
     "SUMMARY: one short sentence"
     "CONTEXT: optional durable memory note, or none"
     "ARTIFACT: relative/path/to/file.org"
     "#+end_armory")
   "\n"))

(defun ogent-armory-runner--action-contract (agent)
  "Return action proposal instructions for dispatch-capable AGENT."
  (when (plist-get agent :can-dispatch)
    (string-join
     '("Action proposal contract:"
       "- When clear follow-up work belongs to another agent, add an optional Armory actions block before the machine footer."
       "- Keep action prompts Org-ready and specific."
       "- Omit this block when there is no useful delegated work."
       "#+begin_armory-actions"
       "["
       "  {\"type\":\"launch-task\",\"target-agent\":\"agent-slug\",\"title\":\"Short title\",\"prompt\":\"Org-ready prompt\"}"
       "]"
       "#+end_armory-actions")
     "\n")))

(defun ogent-armory-runner--self-check-contract ()
  "Return the final response self-check."
  (string-join
   '("Before sending, verify:"
     "- The response can be inserted under a level-one Org turn heading without changing the tree shape."
     "- Visible sections begin at level ** or deeper."
     "- File references use Org links in the visible answer."
     "- The final block is one #+begin_armory metadata footer."
     "- Any <ask_user>...</ask_user> marker is present only when user input is mandatory.")
   "\n"))

(defun ogent-armory-runner--response-contract (agent job instruction context)
  "Return the Armory response contract for AGENT and JOB.
Use INSTRUCTION and CONTEXT to build the runner prompt."
  (string-join
   (delq
    nil
    (list
     (ogent-armory-runner--run-context-contract context)
     (ogent-armory-runner--blank-to-nil
      ogent-armory-runner-response-contract)
     (ogent-armory-runner--response-template agent job instruction)
     (ogent-armory-runner--response-example)
     (ogent-armory-runner--action-contract agent)
     (ogent-armory-runner--machine-footer-contract)
     (ogent-armory-runner--self-check-contract)))
   "\n\n"))

(defun ogent-armory-runner--session-file (root agent-slug &optional job-id)
  "Return a fresh session file under ROOT for AGENT-SLUG and JOB-ID."
  (let* ((timestamp (format-time-string "%Y%m%dT%H%M%S"))
         (name (if job-id
                   (format "%s-%s.org" timestamp job-id)
                 (format "%s-run.org" timestamp)))
         (file (expand-file-name
                name
                (expand-file-name "sessions"
                                  (ogent-armory-agent-directory
                                   root agent-slug)))))
    (make-directory (file-name-directory file) t)
    file))

(defvar ogent-armory-runner--conversation-counter (random #x1000000)
  "Randomly seeded counter for conversation ids in this Emacs process.")

(defun ogent-armory-runner--conversation-id (&optional job-id)
  "Return a fresh canonical conversation id for optional JOB-ID."
  (format "%s-%s-%06x"
          (format-time-string "%Y%m%dT%H%M%S")
          (or job-id "run")
          (logand #xffffff
                  (cl-incf ogent-armory-runner--conversation-counter))))

(defun ogent-armory-runner--prompt (agent &optional job instruction context)
  "Return a CLI prompt from AGENT, optional JOB, INSTRUCTION, and CONTEXT."
  (string-join
   (delq
    nil
    (list
     (format "You are the Org Armory agent named %s."
             (or (plist-get agent :name) (plist-get agent :slug) "agent"))
     (when-let ((role (ogent-armory-runner--blank-to-nil
                       (plist-get agent :role))))
       (format "Role: %s" role))
     (when-let ((body (ogent-armory-runner--blank-to-nil
                       (plist-get agent :body))))
       (format "Persona instructions:\n%s" body))
     (when job
       (format "Run this Armory job: %s."
               (or (plist-get job :name) (plist-get job :id))))
     (when-let ((job-body (and job
                               (ogent-armory-runner--blank-to-nil
                                (plist-get job :body)))))
       (format "Job instructions:\n%s" job-body))
     (when-let ((user-instruction
                 (ogent-armory-runner--blank-to-nil instruction)))
       (format "User instruction:\n%s" user-instruction))
     (ogent-armory-runner--response-contract
      agent job instruction context)))
   "\n\n"))

(defun ogent-armory-runner--session-id-from-output (output error-output)
  "Return the adapter session id advertised in OUTPUT or ERROR-OUTPUT.
Scan for `session id', `session-id', or `session_id' key/value shapes
as printed by local coding CLIs.  Return nil when no id is present."
  (let ((case-fold-search t)
        (pattern (concat "\\bsession[ _-]id\\b[\"']?[ \t]*[:=][ \t]*[\"']?"
                         "\\([0-9A-Za-z][0-9A-Za-z-]\\{7,\\}\\)")))
    (or (when (and output (string-match pattern output))
          (match-string 1 output))
        (when (and error-output (string-match pattern error-output))
          (match-string 1 error-output)))))

(defun ogent-armory-runner--stored-session-id (root conversation-id adapter-id)
  "Return the adapter session id recorded for CONVERSATION-ID under ROOT.
Only return an id that was recorded by ADAPTER-ID; resuming another
adapter's session would replay the wrong provider state.  Return nil
when the conversation does not exist or holds no session id."
  (let ((file (and conversation-id
                   (ogent-armory-conversation-file root conversation-id))))
    (when (and file (file-exists-p file))
      (with-temp-buffer
        (insert-file-contents file)
        (goto-char (point-min))
        (let (stored-adapter session-id)
          (save-excursion
            (when (re-search-forward
                   "^[ \t]*:OGENT_ADAPTER:[ \t]*\\(\\S-+\\)[ \t]*$" nil t)
              (setq stored-adapter (match-string 1))))
          (when (re-search-forward
                 "^[ \t]*:OGENT_ADAPTER_SESSION_ID:[ \t]*\\(\\S-+\\)[ \t]*$"
                 nil t)
            (setq session-id (match-string 1)))
          (when (and session-id
                     (or (null stored-adapter)
                         (equal stored-adapter adapter-id)))
            session-id))))))

(defun ogent-armory-runner--task-worktree (record)
  "Return the required task worktree of RECORD, or nil for ordinary entries."
  (let ((path (plist-get record :task-worktree)))
    (when (or path (equal (plist-get record :trigger) "org-todo"))
      (unless (and path (file-name-absolute-p path) (not (file-remote-p path))
                   (not (file-symlink-p (directory-file-name path)))
                   (file-regular-p (expand-file-name ".git" path)))
        (user-error "Task worktree is unavailable: %s" (or path "no recorded path")))
      (file-name-as-directory path))))

(cl-defun ogent-armory-runner-plan
    (directory agent-slug
               &key job-id instruction conversation-id conversation-title
               turn-content trigger last-resume-result runtime-mode mentions
               skills pending-attachment-id attachment-paths provider model
               effort adapter-id workspace parent-task triggering-agent spawn-depth
               scheduled-at scheduled-key)
  "Return a process plan for AGENT-SLUG under DIRECTORY.
JOB-ID selects a recurring job.  INSTRUCTION supplies an ad hoc prompt.
Use CONVERSATION-ID for a new or existing conversation when supplied."
  (let* ((candidate (ogent-armory--directory directory))
         (root (file-truename
                (ogent-armory--directory
                 (or (ogent-armory-find-root candidate)
                     candidate))))
         (agent (ogent-armory-resolve-agent
                 root agent-slug :include-visible t))
         (settings (ogent-armory-settings-read root))
         (job (when job-id
                (ogent-armory-validate-job
                 (ogent-armory-read-job root agent-slug job-id))))
         (adapter (if adapter-id
                      (ogent-armory-adapter-require adapter-id)
                    (ogent-armory-adapter-resolve-provider
                     (or (ogent-armory-runner--blank-to-nil provider)
                         (ogent-armory-runner--effective agent job :adapter)
                         (ogent-armory-runner--effective agent job :provider)
                         (ogent-armory-runner--setting
                          settings :default-provider)
                         (ogent-armory-runner--blank-to-nil
                          (plist-get agent :provider))))))
         (provider-symbol (plist-get adapter :provider-symbol))
         (conversation
          (when (and conversation-id
                     (file-exists-p (ogent-armory-conversation-file root conversation-id)))
            (ogent-armory-conversation-read root conversation-id)))
         (task-worktree
          (or (ogent-armory-runner--task-worktree conversation)
              (when (equal trigger "org-todo")
                (ogent-armory-runner--task-worktree
                 (list :trigger trigger :task-worktree workspace)))))
         (workspace (or task-worktree
                        (and workspace (file-name-as-directory (expand-file-name workspace)))
                        (ogent-armory-runner--workspace
                         root
                         (if (and job (plist-get job :workspace))
                             (plist-put (copy-sequence agent)
                                        :workspace (plist-get job :workspace))
                           agent))))
         (model (or (ogent-armory-runner--blank-to-nil model)
                    (ogent-armory-runner--effective agent job :model)
                    (ogent-armory-runner--setting
                     settings :default-model)))
         (effort (or (ogent-armory-runner--blank-to-nil effort)
                     (ogent-armory-runner--effective agent job :effort)
                     (ogent-armory-runner--setting
                      settings :default-effort)))
         (permission-mode (ogent-armory-runner--claude-permission-mode
                           agent))
         (runtime-mode (or (ogent-armory-runner--runtime-symbol
                            runtime-mode)
                           (ogent-armory-runner--runtime-symbol
                            (ogent-armory-runner--effective
                             agent job :runtime-mode))
                           (ogent-armory-runner--runtime-symbol
                            (ogent-armory-runner--setting
                             settings :default-runtime))
                           'native))
         (prompt (ogent-armory-runner--prompt
                  agent
                  job
                  instruction
                  (list :root root
                        :workspace workspace
                        :provider provider-symbol
                        :model model
                        :effort effort
                        :runtime-mode runtime-mode)))
         (conversation-id (or conversation-id
                              (ogent-armory-runner--conversation-id job-id)))
         (resume-session-id
          (when (plist-get adapter :supports-session-resume)
            (ogent-armory-runner--stored-session-id
             root conversation-id (plist-get adapter :id))))
         (invocation
          (ogent-armory-adapter-build-invocation
           adapter
           (list :root root
                 :workspace workspace
                 :agent agent
                 :job job
                 :prompt prompt
                 :model model
                 :effort effort
                 :permission-mode permission-mode
                 :runtime-mode runtime-mode
                 :resume-session-id resume-session-id))))
    (unless (file-directory-p workspace)
      (user-error "Armory agent workspace not found: %s" workspace))
    (append
     (list :provider provider-symbol
           :adapter adapter
           :adapter-id (plist-get adapter :id)
           :program (plist-get invocation :program)
           :args (plist-get invocation :args)
           :prompt prompt
           :stdin (plist-get invocation :stdin)
           :root root
           :workspace workspace
           :task-worktree task-worktree
           :agent agent
           :job job
           :conversation-id conversation-id
           :resume-session-id resume-session-id
           :conversation-title conversation-title
           :turn-content turn-content
           :trigger (if task-worktree "org-todo" trigger)
           :model model
           :effort effort
           :runtime-mode (plist-get invocation :runtime-mode)
           :mentions mentions
           :skills skills
           :skill-mounts (ogent-armory-adapter-skill-mounts adapter skills)
           :pending-attachment-id pending-attachment-id
           :attachment-paths attachment-paths
           :parent-task parent-task
           :triggering-agent triggering-agent
           :spawn-depth spawn-depth
           :scheduled-at scheduled-at
           :scheduled-key scheduled-key
           :last-resume-result last-resume-result))))

(defun ogent-armory-runner--org-src-text (text)
  "Return TEXT escaped for insertion in an Org src block."
  (let ((escaped
         (mapconcat
          (lambda (line)
            (let ((case-fold-search t))
              (if (string-match-p "\\`[ \t]*#\\+end_src\\_>" line)
                  (concat "," line)
                line)))
          (split-string (or text "") "\n")
          "\n")))
    (cond
     ((string-empty-p escaped) "")
     ((string-suffix-p "\n" escaped) escaped)
     (t (concat escaped "\n")))))

(defun ogent-armory-runner--command-preview (plan)
  "Return a shell-like command preview for PLAN."
  (let* ((program (plist-get plan :program))
         (provider (plist-get plan :provider))
         (args (copy-sequence (plist-get plan :args))))
    (when (and (eq provider 'claude) args)
      (setcar (last args) "<prompt>"))
    (string-join (mapcar #'shell-quote-argument (cons program args)) " ")))

(defun ogent-armory-runner--app-paths-from-output (root output error-output)
  "Return app directories under ROOT mentioned in OUTPUT or ERROR-OUTPUT."
  (let ((text (concat (or output "") "\n" (or error-output "")))
        (true-root (file-name-as-directory (file-truename root)))
        (case-fold-search t)
        paths)
    (with-temp-buffer
      (insert text)
      (goto-char (point-min))
      (while (re-search-forward "\\([^[:space:]\n\r\"'()<>]+index\\.html\\)" nil t)
        (let* ((candidate (match-string 1))
               (file (file-truename
                      (if (file-name-absolute-p candidate)
                          candidate
                        (expand-file-name candidate root)))))
          (when (and (file-exists-p file)
                     (file-in-directory-p file true-root))
            (push (directory-file-name
                   (file-relative-name (file-name-directory file) true-root))
                  paths)))))
    (delete-dups (nreverse paths))))

(defun ogent-armory-runner--buffer-output (process)
  "Return generated stdout from PROCESS."
  (when (buffer-live-p (process-buffer process))
    (with-current-buffer (process-buffer process)
      (buffer-substring-no-properties
       (let ((start (process-get process 'ogent-armory-output-start)))
         (cond
          ((integerp start) start)
          ((markerp start) (marker-position start))
          (t (point-min))))
       (point-max)))))

(defun ogent-armory-runner--format-session (plan output error-output exit-status)
  "Return an Org session transcript for PLAN, OUTPUT, ERROR-OUTPUT, EXIT-STATUS."
  (let* ((agent (plist-get plan :agent))
         (job (plist-get plan :job))
         (provider (plist-get plan :provider))
         (status (if (zerop exit-status) "DONE" "FAILED"))
         (title (format "%s %s"
                        (or (plist-get agent :name) (plist-get agent :slug))
                        (or (plist-get job :name) "Run"))))
    (concat
     (format "#+title: %s\n\n" title)
     (format "* %s %s\n" status title)
     (ogent-armory--format-properties
      `(("OGENT_SESSION" . t)
        ("OGENT_AGENT" . ,(plist-get agent :slug))
        ("OGENT_PROVIDER" . ,provider)
        ("OGENT_MODEL" . ,(or (plist-get plan :model) ""))
        ("OGENT_EFFORT" . ,(or (plist-get plan :effort) ""))
        ("OGENT_JOB_ID" . ,(or (plist-get job :id) ""))
        ("OGENT_EXIT_STATUS" . ,exit-status)
        ("OGENT_DURATION" . ,(or (plist-get plan :duration) ""))
        ("OGENT_WORKSPACE" . ,(plist-get plan :workspace))
        ("OGENT_APP_PATHS" . ,(ogent-armory-runner--app-paths-from-output
                               (plist-get plan :root)
                               output
                               error-output))
        ("OGENT_FINISHED" . ,(format-time-string "%Y-%m-%dT%H:%M:%S%z"))))
     "\n** Prompt\n"
     "#+begin_src text\n"
     (ogent-armory-runner--org-src-text (plist-get plan :prompt))
     "#+end_src\n\n"
     "** Output\n"
     "#+begin_src text\n"
     (ogent-armory-runner--org-src-text output)
     "#+end_src\n"
     (when (ogent-armory-runner--blank-to-nil error-output)
       (concat "\n** "
               (if (zerop exit-status) "Runtime Trace" "Error")
               "\n#+begin_src text\n"
               (ogent-armory-runner--org-src-text error-output)
               "#+end_src\n")))))

(defun ogent-armory-runner--write-session (plan output error-output exit-status)
  "Write PLAN transcript with OUTPUT, ERROR-OUTPUT, and EXIT-STATUS."
  (let ((file (plist-get plan :session-file)))
    (ogent-armory--write-file
     file
     (ogent-armory-runner--format-session
      plan output error-output exit-status))
    file))

(defun ogent-armory-runner--conversation-title (plan)
  "Return a user-facing conversation title for PLAN."
  (or (plist-get plan :conversation-title)
      (let ((agent (plist-get plan :agent))
            (job (plist-get plan :job)))
        (format "%s %s"
                (or (plist-get agent :name) (plist-get agent :slug))
                (or (plist-get job :name) "Run")))))

(defun ogent-armory-runner--iso-now ()
  "Return the current time as an ISO-like local timestamp."
  (format-time-string "%Y-%m-%dT%H:%M:%S%z"))

(defun ogent-armory-runner--live-process (directory conversation-id)
  "Return the live process for CONVERSATION-ID under DIRECTORY, if any."
  (let ((root (file-truename (ogent-armory--directory directory))))
    (seq-find
     (lambda (process)
       (let ((plan (process-get process 'ogent-armory-plan)))
         (and (process-live-p process)
              (equal (plist-get plan :conversation-id) conversation-id)
              (equal (file-truename (ogent-armory--directory (plist-get plan :root)))
                     root))))
     ogent-armory-runner--processes)))

(defun ogent-armory-runner-conversation-live-p (root id)
  "Return non-nil if conversation ID under ROOT has a live run."
  (or (ogent-armory-runner--live-process root id)
      (and (fboundp 'ogent-armory-native-running-p)
           (ogent-armory-native-running-p root id))))

(defun ogent-armory-runner--create-conversation (plan started)
  "Reserve a user turn and start the conversation for PLAN at STARTED."
  (let ((root (plist-get plan :root))
        (id (plist-get plan :conversation-id)))
    (ogent-armory-conversations--start-run
     root id
     (lambda (turn)
       ;; A previous Emacs session may have left the index marked running.
       (when (ogent-armory-runner-conversation-live-p root id)
         (user-error "Conversation already running: %s" id))
       (plist-put plan :turn-number turn)
       (ogent-armory-runner--write-start plan started)))))

(defun ogent-armory-runner--write-start (plan started)
  "Write the running conversation for PLAN at STARTED under its lock."
  (let* ((root (plist-get plan :root))
         (agent (plist-get plan :agent))
         (job (plist-get plan :job))
         (conversation-id (plist-get plan :conversation-id))
         (file (ogent-armory-conversation-file root conversation-id))
         (existing (file-exists-p file))
         (attachments (if-let ((pending-id
                                (plist-get plan :pending-attachment-id)))
                          (ogent-armory-conversation-finalize-attachments
                           root pending-id conversation-id)
                        (plist-get plan :attachment-paths)))
         (trigger (or (plist-get plan :trigger)
                      (if job "job" "manual"))))
    (plist-put plan :attachment-paths attachments)
    (if existing
        (ogent-armory-conversation-update-properties
         root conversation-id
         `(("OGENT_STATUS" . "running")
           ("OGENT_LAST_ACTIVITY_AT" . ,started)
           ("OGENT_STARTED_AT" . ,started)
           ("OGENT_COMPLETED_AT" . "")
           ("OGENT_EXIT_CODE" . "")
           ("OGENT_DURATION" . "")
           ("OGENT_TRIGGER" . ,trigger)
           ("OGENT_TASK_WORKTREE" . ,(plist-get plan :task-worktree))
           ("OGENT_ADAPTER" . ,(plist-get plan :adapter-id))
           ("OGENT_RUNTIME_MODE" .
            ,(symbol-name (or (plist-get plan :runtime-mode) 'native)))
           ("OGENT_MODEL" . ,(plist-get plan :model))
           ("OGENT_EFFORT" . ,(plist-get plan :effort))
           ("OGENT_MENTIONS" . ,(plist-get plan :mentions))
           ("OGENT_SKILLS" . ,(plist-get plan :skills))
           ("OGENT_ATTACHMENTS" . ,attachments)
           ,@(when-let ((time (plist-get plan :scheduled-at)))
               `(("OGENT_SCHEDULED_AT" . ,time)))
           ,@(when-let ((key (plist-get plan :scheduled-key)))
               `(("OGENT_SCHEDULED_KEY" . ,key)))
           ("OGENT_PARENT_TASK" . ,(plist-get plan :parent-task))
           ("OGENT_TRIGGERING_AGENT" . ,(plist-get plan :triggering-agent))
           ("OGENT_SPAWN_DEPTH" . ,(plist-get plan :spawn-depth))
           ("OGENT_LAST_RESUME_RESULT" .
            ,(plist-get plan :last-resume-result))))
      (setq file
            (ogent-armory-conversation-create
             root
             (list
              :id conversation-id
              :agent (plist-get agent :slug)
              :title (ogent-armory-runner--conversation-title plan)
              :trigger trigger
              :task-worktree (plist-get plan :task-worktree)
              :status "running"
              :started started
              :last-activity started
              :provider (plist-get plan :provider)
              :adapter (plist-get plan :adapter-id)
              :model (plist-get plan :model)
              :effort (plist-get plan :effort)
              :job-id (plist-get job :id)
              :job-name (plist-get job :name)
              :scheduled-at (plist-get plan :scheduled-at)
              :scheduled-key (plist-get plan :scheduled-key)
              :mentioned-paths (plist-get plan :mentions)
              :skills (plist-get plan :skills)
              :attachment-paths attachments
              :parent-task (plist-get plan :parent-task)
              :triggering-agent (plist-get plan :triggering-agent)
              :spawn-depth (plist-get plan :spawn-depth)
              :runtime-mode (symbol-name
                             (or (plist-get plan :runtime-mode) 'native))))))
    (condition-case err
        (progn
          (ogent-armory-conversation-append-turn
           root conversation-id "user"
           (or (plist-get plan :turn-content)
               (plist-get plan :prompt))
           :turn (plist-get plan :turn-number)
           :ts started
           :mentioned-paths (plist-get plan :mentions)
           :attachment-paths attachments
           :skills (plist-get plan :skills))
          (ogent-armory-conversation-append-event
           root conversation-id
           (if existing "conversation.continued" "task.started")
           :ts started
           :payload (format "trigger=%s" trigger))
          file)
      ((error quit)
       (ogent-armory-conversation-update-properties
        root conversation-id
        `(("OGENT_STATUS" . "failed")
          ("OGENT_COMPLETED_AT" . ,(ogent-armory-runner--iso-now))
          ("OGENT_EXIT_CODE" . 1)))
       (signal (car err) (cdr err))))))

(defun ogent-armory-runner--final-status (plan exit-status parsed)
  "Return canonical final status for PLAN, EXIT-STATUS, and PARSED metadata."
  (cond
   ((plist-get plan :cancelled) "cancelled")
   ((not (zerop exit-status)) "failed")
   ((plist-get parsed :awaiting-input) "awaiting-input")
   (t "done")))

(defun ogent-armory-runner--finalize-conversation
    (plan output error-output exit-status)
  "Finalize PLAN conversation with OUTPUT, ERROR-OUTPUT, and EXIT-STATUS."
  (let ((file (ogent-armory-conversation-file
               (plist-get plan :root) (plist-get plan :conversation-id))))
    (when (file-regular-p file)
      (ogent-armory-runner--write-result plan output error-output exit-status))
    (unless (plist-get plan :finished-notified)
      (plist-put plan :finished-notified t)
      (run-hook-with-args 'ogent-armory-runner-finished-hook plan exit-status))
    (and (file-regular-p file) file)))

(defun ogent-armory-runner--write-result (plan output error-output exit-status)
  "Store PLAN's OUTPUT, ERROR-OUTPUT and EXIT-STATUS in its conversation."
  (let* ((root (plist-get plan :root))
         (conversation-id (plist-get plan :conversation-id))
         (finished (ogent-armory-runner--iso-now))
         (parsed (ogent-armory-conversation-parse-output output))
         (app-paths (ogent-armory-runner--app-paths-from-output
                     root output error-output))
         (artifact-paths (delete-dups
                          (append (copy-sequence
                                   (plist-get parsed :artifact-paths))
                                  app-paths)))
         (status (ogent-armory-runner--final-status plan exit-status parsed))
         (error-info (unless (zerop exit-status)
                       (ogent-armory-adapter-classify-error
                        (plist-get plan :adapter)
                        error-output
                        exit-status)))
         (session-id (ogent-armory-runner--session-id-from-output
                      output error-output)))
    (ogent-armory-conversation-append-turn
     root conversation-id "agent" output
     :turn (plist-get plan :turn-number)
     :ts finished
     :session-id session-id
     :exit-code exit-status
     :error (unless (zerop exit-status) error-output)
     :awaiting-input (plist-get parsed :awaiting-input)
     :artifacts artifact-paths)
    (ogent-armory-conversation-update-properties
     root conversation-id
     `(("OGENT_STATUS" . ,status)
       ("OGENT_COMPLETED_AT" . ,finished)
       ("OGENT_LAST_ACTIVITY_AT" . ,finished)
       ("OGENT_EXIT_CODE" . ,exit-status)
       ("OGENT_DURATION" . ,(or (plist-get plan :duration) ""))
       ("OGENT_ARTIFACTS" . ,artifact-paths)
       ("OGENT_SUMMARY" . ,(plist-get parsed :summary))
       ("OGENT_CONTEXT_SUMMARY" . ,(plist-get parsed :context-summary))
       ("OGENT_AWAITING_INPUT" . ,(plist-get parsed :awaiting-input))
       ("OGENT_ERROR_KIND" . ,(plist-get error-info :kind))
       ("OGENT_ERROR_HINT" . ,(plist-get error-info :message))
       ,@(when session-id
           `(("OGENT_ADAPTER_SESSION_ID" . ,session-id)))))
    (ogent-armory-conversation-append-event
     root conversation-id "task.updated"
     :ts finished
     :payload (format "status=%s" status))))

(defun ogent-armory-runner--capture-actions (plan output exit-status)
  "Capture proposals from OUTPUT for a lead PLAN with zero EXIT-STATUS.
Return newly validated proposals or nil.  Only the local action store
can supply approval and dispatch state."
  (condition-case err
      (when (and (eq exit-status 0)
                 (ogent-armory-agent-lead-p (plist-get plan :agent)))
        (require 'ogent-armory-actions)
        (when-let ((actions (ogent-armory-actions-parse output)))
          (let ((validated (ogent-armory-actions-validate
                            (plist-get plan :root)
                            actions
                            :triggering-agent
                            (plist-get (plist-get plan :agent) :slug))))
            (when-let ((added (ogent-armory-actions--merge
                               (plist-get plan :root)
                               (plist-get plan :conversation-id)
                               validated)))
              (message "ogent: %d lead action(s) pending approval; M-x ogent-armory-actions"
                       (length added))
              added))))
    (error
     (message "ogent: failed to capture lead action proposals: %s"
              (error-message-string err))
     nil)))

(defun ogent-armory-runner--terminal-runtime-blocker ()
  "Return a reason string when term.el cannot host a run, else nil."
  (cond
   (noninteractive "Emacs is running in batch mode")
   ((not (require 'term nil t)) "term.el is unavailable")
   ((not (and (frame-live-p (selected-frame))
              (or (display-graphic-p)
                  (eq (framep (selected-frame)) t))))
    "no usable frame can host a terminal buffer")))

(defun ogent-armory-runner--runtime-dispatch (plan)
  "Return the spawn method for PLAN as the symbol `term' or `pipe'.
When PLAN requests the terminal runtime but term.el cannot host it,
log an explicit fallback message and return `pipe'."
  (if (not (eq (plist-get plan :runtime-mode) 'terminal))
      'pipe
    (let ((blocker (ogent-armory-runner--terminal-runtime-blocker)))
      (if (null blocker)
          'term
        (message
         "ogent: terminal runtime requested for %s, but %s; falling back to pipe"
         (or (plist-get (plist-get plan :agent) :slug)
             (plist-get plan :program))
         blocker)
        'pipe))))

(defun ogent-armory-runner--output-buffer (plan)
  "Allocate a fresh output buffer for PLAN with stars around its name."
  ;; make-term wraps its process name in stars, so put any suffix inside.
  (let* ((slug (plist-get (plist-get plan :agent) :slug))
         (base (format "ogent-armory-agent:%s" slug))
         (name (format "*%s*" base))
         (number 1))
    (while (get-buffer name)
      (setq name (format "*%s<%d>*" base (cl-incf number))))
    (generate-new-buffer name)))

(defun ogent-armory-runner--start-terminal-process (plan buffer sentinel)
  "Start PLAN inside BUFFER via term.el and return the process.
Install SENTINEL on the process.  The terminal merges stderr into
the buffer's output stream."
  (require 'term)
  (with-current-buffer buffer
    (setq default-directory (plist-get plan :workspace)))
  (let* ((name (substring (buffer-name buffer) 1 -1))
         (term-buffer (apply #'make-term
                             name
                             (plist-get plan :program)
                             nil
                             (plist-get plan :args)))
         (proc (get-buffer-process term-buffer)))
    (set-process-sentinel proc sentinel)
    proc))

(defun ogent-armory-runner--start-pipe-process (plan buffer stderr-buffer sentinel)
  "Start PLAN as a pipe process into BUFFER and return the process.
Attach STDERR-BUFFER for stderr capture and install SENTINEL."
  (make-process
   :name "ogent-armory-agent"
   :buffer buffer
   :stderr stderr-buffer
   :command (cons (plist-get plan :program) (plist-get plan :args))
   :connection-type 'pipe
   :sentinel sentinel))

(defun ogent-armory-runner--spawn-process (plan buffer stderr-buffer sentinel)
  "Start PLAN into BUFFER with SENTINEL and return the process.
Dispatch on the plan's runtime mode: `terminal' runs via term.el when
a frame can host it, everything else uses a pipe process with
STDERR-BUFFER attached."
  (pcase (ogent-armory-runner--runtime-dispatch plan)
    ('term
     (ogent-armory-runner--start-terminal-process plan buffer sentinel))
    (_
     (ogent-armory-runner--start-pipe-process
      plan buffer stderr-buffer sentinel))))

(defun ogent-armory-runner-start (plan)
  "Start PLAN and return its process.
A plan on the in-process gptel adapter never spawns a subprocess: it
is dispatched to `ogent-armory-native-start', which returns the
native run state plist instead of a process."
  (when-let ((worktree (ogent-armory-runner--task-worktree plan)))
    (unless (equal worktree (plist-get plan :workspace))
      (user-error "Task workspace changed before dispatch")))
  (if (equal (plist-get (plist-get plan :adapter) :adapter-type)
             "gptel_native")
      (progn
        (require 'ogent-armory-native)
        (ogent-armory-native-start plan))
    (let* ((program (plist-get plan :program))
           (stdin (plist-get plan :stdin))
           (workspace (plist-get plan :workspace))
           buffer stderr-buffer output-start
           (started-at (float-time))
           (started (ogent-armory-runner--iso-now))
           proc)
      (unless (executable-find program)
        (user-error "Armory runner executable not found: %s" program))
      (when ogent-armory-runner-ensure-beads-redirect
        (ogent-issues-br-ensure-worktree-redirect workspace))
      (let ((conversation-file
             (ogent-armory-runner--create-conversation plan started)))
        (plist-put plan :conversation-file conversation-file))
      (condition-case err
          (progn
            (setq buffer (ogent-armory-runner--output-buffer plan)
                  stderr-buffer (generate-new-buffer " *ogent-armory-agent-stderr*"))
            (with-current-buffer buffer
              (insert (format "$ %s\n\n" (ogent-armory-runner--command-preview plan)))
              (setq output-start (point)))
            (let ((default-directory workspace)
                  (sentinel
                   (lambda (process event)
                     (unless (process-live-p process)
                       (setq ogent-armory-runner--processes
                             (delq process ogent-armory-runner--processes))
                       (let* ((exit-status (process-exit-status process))
                              (output (ogent-armory-runner--buffer-output process))
                              (error-output
                               (when (buffer-live-p stderr-buffer)
                                 (prog1 (string-trim
                                         (with-current-buffer stderr-buffer
                                           (buffer-string)))
                                   (kill-buffer stderr-buffer))))
                              (conversation-file
                               (progn
                                 (plist-put plan
                                            :duration
                                            (format "%.2fs"
                                                    (- (float-time) started-at)))
                                 (ogent-armory-runner--finalize-conversation
                                  plan output error-output exit-status))))
                         (ogent-armory-runner--capture-actions
                          plan output exit-status)
                         (process-put process 'ogent-armory-conversation-file
                                      conversation-file)
                         (process-put process 'ogent-armory-conversation-id
                                      (plist-get plan :conversation-id))
                         (message "Armory agent finished: %s (%s)"
                                  conversation-file
                                  (string-trim event)))))))
              (setq proc (ogent-armory-runner--spawn-process
                          plan buffer stderr-buffer sentinel)))
            (set-process-query-on-exit-flag proc nil)
            (process-put proc 'ogent-armory-plan plan)
            (process-put proc 'ogent-armory-output-start output-start)
            (process-put proc 'ogent-armory-conversation-id
                         (plist-get plan :conversation-id))
            (process-put proc 'ogent-armory-conversation-file
                         (plist-get plan :conversation-file))
            (push proc ogent-armory-runner--processes)
            (when stdin
              (process-send-string proc stdin)
              (process-send-eof proc))
            proc)
        ((error quit)
         (when proc
           (setq ogent-armory-runner--processes
                 (delq proc ogent-armory-runner--processes))
           (set-process-sentinel proc #'ignore)
           (when (process-live-p proc) (delete-process proc)))
         (when (buffer-live-p buffer) (kill-buffer buffer))
         (when (buffer-live-p stderr-buffer) (kill-buffer stderr-buffer))
         (unless (plist-get plan :finished-notified)
           (ogent-armory-runner--finalize-conversation
            plan "" (error-message-string err) 1))
         (signal (car err) (cdr err)))))))

(defun ogent-armory-runner-display-process (process)
  "Display PROCESS output buffer and return PROCESS."
  (when (and (processp process)
             (buffer-live-p (process-buffer process)))
    (pop-to-buffer (process-buffer process))
    (goto-char (point-max))
    (message "Armory agent started: %s"
             (or (process-get process 'ogent-armory-conversation-id)
                 (process-name process))))
  process)

(defun ogent-armory-runner-stop-conversation (directory conversation-id)
  "Stop the live process for CONVERSATION-ID under DIRECTORY.
Return non-nil when a process was found."
  (let ((process (ogent-armory-runner--live-process directory conversation-id)))
    (if (not process)
        (when (fboundp 'ogent-armory-native-stop)
          (ogent-armory-native-stop directory conversation-id))
      (let ((plan (process-get process 'ogent-armory-plan)))
        (plist-put plan :cancelled t)
        (process-put process 'ogent-armory-plan plan))
      (delete-process process)
      t)))

(defun ogent-armory-runner--read-agent (root)
  "Read an agent slug from ROOT."
  (completing-read "Agent: " (ogent-armory-list-agents root) nil t))

(defun ogent-armory-runner--read-job (root agent-slug)
  "Read a job id for AGENT-SLUG under ROOT."
  (completing-read
   "Job: "
   (mapcar (lambda (job) (plist-get job :id))
           (ogent-armory-list-jobs root agent-slug))
   nil t))

(defun ogent-armory-runner--confirm (plan)
  "Return non-nil when PLAN may start."
  (or (not ogent-armory-runner-confirm-before-run)
      (yes-or-no-p
       (format "Run %s agent %s in %s and send prompt text to the CLI provider? "
               (plist-get plan :provider)
               (plist-get (plist-get plan :agent) :slug)
               (abbreviate-file-name (plist-get plan :workspace))))))

;;;###autoload
(defun ogent-armory-run-agent (directory agent-slug instruction)
  "Run AGENT-SLUG under DIRECTORY with INSTRUCTION."
  (interactive
   (let* ((root (or (ogent-armory-find-root)
                    (read-directory-name "Armory root: ")))
          (agent (ogent-armory-runner--read-agent root)))
     (list root agent (read-string "Instruction: "))))
  (let ((plan (ogent-armory-runner-plan
               directory agent-slug :instruction instruction)))
    (when (ogent-armory-runner--confirm plan)
      (let ((process (ogent-armory-runner-start plan)))
        (when (called-interactively-p 'interactive)
          (ogent-armory-runner-display-process process))
        process))))

;;;###autoload
(defun ogent-armory-run-job (directory agent-slug job-id)
  "Run JOB-ID for AGENT-SLUG under DIRECTORY."
  (interactive
   (let* ((root (or (ogent-armory-find-root)
                    (read-directory-name "Armory root: ")))
          (agent (ogent-armory-runner--read-agent root))
          (job (ogent-armory-runner--read-job root agent)))
     (list root agent job)))
  (let ((plan (ogent-armory-runner-plan
               directory agent-slug :job-id job-id)))
    (when (ogent-armory-runner--confirm plan)
      (let ((process (ogent-armory-runner-start plan)))
        (when (called-interactively-p 'interactive)
          (ogent-armory-runner-display-process process))
        process))))

(defun ogent-armory-runner-auth-status (provider)
  "Return local subscription auth status for PROVIDER."
  (pcase (ogent-armory-runner-normalize-provider provider)
    ('codex
     (let* ((program ogent-armory-codex-executable)
            (buffer (generate-new-buffer " *ogent-codex-auth*"))
            (exit (when (executable-find program)
                    (call-process program nil buffer nil "login" "status")))
            (output (when (buffer-live-p buffer)
                      (prog1 (string-trim
                              (with-current-buffer buffer (buffer-string)))
                        (kill-buffer buffer)))))
       (list :provider 'codex
             :logged-in (and (integerp exit) (zerop exit))
             :method output
             :raw output)))
    ('claude
     (let* ((program ogent-armory-claude-executable)
            (buffer (generate-new-buffer " *ogent-claude-auth*"))
            (exit (when (executable-find program)
                    (call-process program nil buffer nil "auth" "status")))
            (output (when (buffer-live-p buffer)
                      (prog1 (string-trim
                              (with-current-buffer buffer (buffer-string)))
                        (kill-buffer buffer))))
            (parsed (when (and output (not (string-empty-p output)))
                      (condition-case nil
                          (let ((json-object-type 'plist)
                                (json-array-type 'list)
                                (json-key-type 'keyword))
                            (json-read-from-string output))
                        (error nil)))))
       (list :provider 'claude
             :logged-in (and (integerp exit)
                             (zerop exit)
                             (plist-get parsed :loggedIn))
             :method (plist-get parsed :authMethod)
             :subscription (plist-get parsed :subscriptionType)
             :raw output)))
    (_ (list :provider provider :logged-in nil :raw "unsupported provider"))))

(provide 'ogent-armory-runner)

;;; ogent-armory-runner.el ends here
