;;; ogent-issues-br.el --- Beads CLI integration layer -*- lexical-binding: t; -*-

;;; Commentary:
;; Async wrapper for the `br' CLI (beads_rust issue tracker,
;; https://github.com/Dicklesworthstone/beads_rust).  Provides
;; non-blocking execution, JSON parsing, caching, and error handling.
;; This is the data access layer for ogent-issues.

;;; Code:

(require 'cl-lib)
(require 'json)
(require 'seq)
(require 'ogent-file)

(defgroup ogent-issues-br nil
  "Beads CLI integration for ogent-issues."
  :group 'ogent)

(defcustom ogent-issues-br-executable "br"
  "Name or absolute path of the br executable."
  :type 'string
  :group 'ogent-issues-br)

(defcustom ogent-issues-br-timeout 30
  "Timeout in seconds for br commands."
  :type 'integer
  :group 'ogent-issues-br)

(defcustom ogent-issues-br-cache-ttl 5
  "Cache time-to-live in seconds for list results.
Set to 0 to disable caching."
  :type 'integer
  :group 'ogent-issues-br)

;;; Internal State

(defvar ogent-issues-br--cache (make-hash-table :test 'equal)
  "Cache for br command results.
Keys are command argument lists, values are (timestamp . result) cons cells.")

(defvar ogent-issues-br--version-cache nil
  "Cached br version string.")

(defvar ogent-issues-br--processes nil
  "List of active br processes for cleanup.")

;;; Availability Checks

(defun ogent-issues-br-available-p ()
  "Return non-nil if br CLI is available in PATH or at configured location."
  (executable-find ogent-issues-br-executable))

(defun ogent-issues-br-initialized-p (&optional directory)
  "Return non-nil if beads is initialized in DIRECTORY or any parent.
DIRECTORY defaults to `default-directory'.
Walks up the directory tree looking for .beads directory."
  (not (null (ogent-issues-br-project-root directory))))

(defun ogent-issues-br-version (&optional callback)
  "Get the br CLI version.
If CALLBACK is provided, call it asynchronously with the version string.
Otherwise, return the cached version or fetch synchronously."
  (if callback
      (ogent-issues-br--run-async
       '("--version")
       (lambda (output)
         (let ((version (string-trim output)))
           (setq ogent-issues-br--version-cache version)
           (funcall callback version)))
       nil
       t)  ; raw output, not JSON
    ;; Synchronous path - use cache or fetch
    (or ogent-issues-br--version-cache
        (when (ogent-issues-br-available-p)
          (let ((output (shell-command-to-string
                         (format "%s --version" ogent-issues-br-executable))))
            (setq ogent-issues-br--version-cache (string-trim output)))))))

(defun ogent-issues-br-check-requirements ()
  "Check that br is available and initialized.
Return nil if OK, or an error message string if not."
  (cond
   ((not (ogent-issues-br-available-p))
    "br CLI not found. Install beads_rust: https://github.com/Dicklesworthstone/beads_rust")
   ((not (ogent-issues-br-initialized-p))
    (format "No beads project found (searched up from %s). Run: br init"
            (abbreviate-file-name default-directory)))
   (t nil)))

;;; Git Worktree Support
;;
;; br has no `worktree' subcommand.  Inside a linked git worktree it
;; auto-discovers the checked-out `.beads/' (or creates one) and forks
;; a fresh database from the committed JSONL, so parallel agents
;; working in sibling worktrees would claim and close issues in
;; divergent databases.  br does honor a `.beads/redirect' file
;; containing the path of another beads directory; pointing every
;; worktree at the main checkout's `.beads/' restores a single shared
;; database with atomic claims.

(defun ogent-issues-br--worktree-main-root (root)
  "Return the main checkout root when ROOT is a linked git worktree.
ROOT is a directory whose `.git' entry is a gitdir pointer file, as
created by \\='git worktree add\\='.  Return nil for primary
checkouts, submodules, and non-git directories."
  (let ((git-file (expand-file-name ".git" root)))
    (when (and (file-regular-p git-file)
               (file-readable-p git-file))
      (with-temp-buffer
        (insert-file-contents git-file)
        (goto-char (point-min))
        (when (looking-at "gitdir:[ \t]*\\(.+\\)$")
          (let* ((gitdir (string-trim (match-string 1)))
                 (gitdir (if (file-name-absolute-p gitdir)
                             gitdir
                           (expand-file-name gitdir root))))
            ;; Linked worktrees point at <main>/.git/worktrees/<name>.
            ;; Submodules point at .git/modules/<name> and must not be
            ;; treated as worktrees.
            (when (string-match "\\`\\(.+\\)/\\.git/worktrees/[^/]+/?\\'"
                                (directory-file-name gitdir))
              (match-string 1 (directory-file-name gitdir)))))))))

(defun ogent-issues-br-ensure-worktree-redirect (&optional directory)
  "Ensure br resolves the shared beads database from DIRECTORY.
When DIRECTORY (default `default-directory') is inside a linked git
worktree whose main checkout has a `.beads/' directory, write
`.beads/redirect' in the worktree root pointing at the main beads
directory, unless a redirect already exists.  Without the redirect br
forks an independent database per worktree, and parallel agents stop
seeing each other's claims.

Return the redirect file path when one exists or was created, or nil
when DIRECTORY needs no redirect (primary checkout, not in git, or
the main checkout has no beads directory)."
  (interactive)
  (let* ((dir (file-name-as-directory
               (expand-file-name (or directory default-directory))))
         (root (locate-dominating-file dir ".git"))
         (main-root (and root (ogent-issues-br--worktree-main-root root))))
    (when main-root
      (let ((main-beads (expand-file-name ".beads" main-root))
            (worktree-beads (expand-file-name ".beads" root)))
        (when (file-directory-p main-beads)
          (let ((redirect (expand-file-name "redirect" worktree-beads)))
            (unless (file-exists-p redirect)
              (make-directory worktree-beads t)
              (let ((temp (make-temp-file (concat redirect "."))))
                (unwind-protect
                    (progn
                      (write-region (concat main-beads "\n") nil temp nil 'silent)
                      (condition-case nil
                          (rename-file temp redirect)
                        (file-already-exists nil)))
                  (when (file-exists-p temp)
                    (delete-file temp)))))
            (when (called-interactively-p 'interactive)
              (message "beads worktree redirect: %s -> %s"
                       (abbreviate-file-name redirect)
                       (abbreviate-file-name main-beads)))
            redirect))))))

;;; Core Async Execution

(defun ogent-issues-br--deliver-output (callback error-callback raw-output)
  "Decode the current buffer and pass it to CALLBACK.
Report parsing failures to ERROR-CALLBACK.  Skip decoding for RAW-OUTPUT."
  (goto-char (point-min))
  (skip-chars-forward " \t\n\r")
  (let ((result
         (condition-case err
             (cond
              (raw-output (buffer-string))
              ((eobp) nil)
              (t (json-parse-buffer :object-type 'plist :array-type 'list
                                    :null-object nil :false-object nil)))
           (error
            (let ((reason (format "JSON parse error: %s (buffer: %S)"
                                  (error-message-string err)
                                  (buffer-substring-no-properties
                                   (point-min) (min (point-max) (+ (point-min) 100))))))
              (if error-callback
                  (funcall error-callback reason)
                (message "ogent-br: %s" reason)))
            :parse-failed))))
    (unless (eq result :parse-failed)
      (condition-case err
          (funcall callback result)
        (error
         (display-warning 'ogent-issues-br
                          (format "br succeeded but its callback failed: %s"
                                  (error-message-string err))))))))

(defun ogent-issues-br--owned-callback (callback root)
  "Run CALLBACK in the initiating buffer while it still belongs to ROOT."
  (when callback
    (let ((owner (current-buffer)))
      (lambda (result)
        (when (buffer-live-p owner)
          (with-current-buffer owner
            (when (equal root (ogent-issues-br-project-root))
              (funcall callback result))))))))

(defun ogent-issues-br--run-async (args callback &optional error-callback raw-output)
  "Run br with ARGS asynchronously, call CALLBACK with result.
ARGS is a list of command-line arguments (without \"br\").
CALLBACK receives the parsed JSON result (as plist) on success.
ERROR-CALLBACK receives an error message string on failure.
If RAW-OUTPUT is non-nil, pass raw string output instead of parsing JSON.

The process runs from the beads project root directory.
Returns the process object, or nil if no project root found."
  (let ((project-root (ogent-issues-br-project-root)))
    ;; Run from project root if found, otherwise current directory
    (let* ((callback (ogent-issues-br--owned-callback callback project-root))
           (error-callback (ogent-issues-br--owned-callback error-callback project-root))
           (default-directory (or project-root default-directory))
           (buffer (generate-new-buffer " *ogent-br*"))
           (stderr-buffer (generate-new-buffer " *ogent-br-stderr*"))
           (proc nil)
           (timer nil))
      
      ;; Set up timeout timer
      (setq timer
            (run-with-timer
             ogent-issues-br-timeout nil
             (lambda ()
               (when (and proc (process-live-p proc))
                 (kill-process proc)
                 (when error-callback
                   (funcall error-callback
                            (format "br command timed out after %ds"
                                    ogent-issues-br-timeout)))))))
      
      ;; Start the process from project root
      (let ((full-command (cons ogent-issues-br-executable args)))
        (setq proc
              (make-process
               :name "ogent-br"
               :buffer buffer
               :stderr stderr-buffer
               :command full-command
               :sentinel
               (lambda (process event)
                 ;; Cancel timeout timer
                 (when timer (cancel-timer timer))
                 
                 ;; Clean up process list
                 (setq ogent-issues-br--processes
                       (delq process ogent-issues-br--processes))
                 
                 (cond
                  ;; Success
                  ((string= event "finished\n")
                   (with-current-buffer (process-buffer process)
                     (ogent-issues-br--deliver-output callback error-callback raw-output))
                   ;; Clean up buffers
                   (when (buffer-live-p (process-buffer process))
                     (kill-buffer (process-buffer process)))
                   (when (buffer-live-p stderr-buffer)
                     (kill-buffer stderr-buffer)))
                  
                  ;; Process exited with error
                  ((string-match "exited abnormally" event)
                   (let ((stderr-content
                          (when (buffer-live-p stderr-buffer)
                            (with-current-buffer stderr-buffer
                              (string-trim (buffer-string))))))
                     (if error-callback
                         (funcall error-callback
                                  (or stderr-content
                                      (format "br command failed: %s" event)))
                       (message "ogent-br error: %s" (or stderr-content event))))
                   ;; Clean up buffers
                   (when (buffer-live-p (process-buffer process))
                     (kill-buffer (process-buffer process)))
                   (when (buffer-live-p stderr-buffer)
                     (kill-buffer stderr-buffer)))
                  
                  ;; Other events (killed, etc.)
                  (t
                   (when (buffer-live-p (process-buffer process))
                     (kill-buffer (process-buffer process)))
                   (when (buffer-live-p stderr-buffer)
                     (kill-buffer stderr-buffer))))))))
      
      ;; Don't prompt "Buffer has a running process" on buffer kill
      (set-process-query-on-exit-flag proc nil)
      (when-let* ((stderr-proc (get-buffer-process stderr-buffer)))
        (set-process-query-on-exit-flag stderr-proc nil))
      ;; Track process for cleanup
      (push proc ogent-issues-br--processes)
      proc)))

;;; Caching

(defun ogent-issues-br--cache-key (args)
  "Generate cache key from ARGS including project context.
The key includes the project root to ensure cache isolation between projects."
  (let ((project-root (ogent-issues-br-project-root)))
    (format "%S:%S"
            (if project-root
                (directory-file-name (expand-file-name project-root))
              "nil")
            args)))

(defun ogent-issues-br--cache-get (args)
  "Get cached result for ARGS if valid, otherwise nil."
  (when (> ogent-issues-br-cache-ttl 0)
    (let* ((key (ogent-issues-br--cache-key args))
           (entry (gethash key ogent-issues-br--cache)))
      (when entry
        (let ((timestamp (car entry))
              (result (cdr entry)))
          (if (< (float-time (time-subtract (current-time) timestamp))
                 ogent-issues-br-cache-ttl)
              result
            ;; Expired - remove from cache
            (remhash key ogent-issues-br--cache)
            nil))))))

(defun ogent-issues-br--cache-set (args result)
  "Cache RESULT for ARGS."
  (when (> ogent-issues-br-cache-ttl 0)
    (let ((key (ogent-issues-br--cache-key args)))
      (puthash key (cons (current-time) result) ogent-issues-br--cache))))

(defun ogent-issues-br-cache-invalidate ()
  "Invalidate all cached results.
Call this after any mutation (create, close, update, etc.)."
  (clrhash ogent-issues-br--cache))

(defun ogent-issues-br--coerce-single-issue (result)
  "Normalize `br show --json` RESULT to a single issue plist.
Recent br versions return a one-element array for `show`, while callers of
`ogent-issues-br-get` expect one plist."
  (cond
   ((null result) nil)
   ((and (listp result) (keywordp (car result))) result)
   ((and (listp result)
         (listp (car result))
         (keywordp (caar result)))
    (car result))
   (t result)))

(defun ogent-issues-br--issue-list (result)
  "Normalize a `list --json' RESULT to a bare list of issue plists.
Unwrap the br pagination object unless RESULT is already a list of issues."
  (if (and (consp result) (keywordp (car result)))
      (plist-get result :issues)
    result))

;;; High-Level API

(defun ogent-issues-br-list (callback &optional filters error-callback)
  "List all issues, calling CALLBACK with the result.
FILTERS is an optional plist with :status, :type, :priority keys.
ERROR-CALLBACK is called on error with an error message."
  (let ((err (ogent-issues-br-check-requirements)))
    (if err
        ;; Requirements not met - report error and return nil
        (progn
          (if error-callback
              (funcall error-callback err)
            (user-error "%s" err))
          nil)
      ;; Requirements met - proceed with list
      (let ((args (list "list" "--json")))
        ;; Add filters (append to end, not push to front)
        (when-let* ((status (plist-get filters :status)))
          (setq args (append args (list (format "--status=%s" status)))))
        (when-let* ((type (plist-get filters :type)))
          (setq args (append args (list (format "--type=%s" type)))))
        (when-let* ((priority (plist-get filters :priority)))
          (setq args (append args (list (format "--priority=%d" priority)))))
        (if-let* ((cached (ogent-issues-br--cache-get args)))
            (funcall callback (ogent-issues-br--issue-list cached))
          (ogent-issues-br--run-async
           args
           (lambda (result)
             (ogent-issues-br--cache-set args result)
             (funcall callback (ogent-issues-br--issue-list result)))
           error-callback))))))

(defun ogent-issues-br-get (id callback &optional error-callback)
  "Get issue with ID, calling CALLBACK with the result.
ERROR-CALLBACK is called on error with an error message."
  (let ((err (ogent-issues-br-check-requirements)))
    (if err
        (progn
          (if error-callback
              (funcall error-callback err)
            (user-error "%s" err))
          nil)
      (let ((args (list "show" id "--json")))
        ;; Check cache
        (let ((cached (ogent-issues-br--cache-get args)))
          (if cached
              (funcall callback (ogent-issues-br--coerce-single-issue cached))
            (ogent-issues-br--run-async
             args
             (lambda (result)
               (let ((issue (ogent-issues-br--coerce-single-issue result)))
                 (ogent-issues-br--cache-set args issue)
                 (funcall callback issue)))
             error-callback)))))))

(defun ogent-issues-br-ready (callback &optional error-callback)
  "Get ready (unblocked) issues, calling CALLBACK with the result.
ERROR-CALLBACK is called on error with an error message."
  (let ((err (ogent-issues-br-check-requirements)))
    (if err
        (progn
          (if error-callback
              (funcall error-callback err)
            (user-error "%s" err))
          nil)
      (let ((args '("ready" "--json")))
        (let ((cached (ogent-issues-br--cache-get args)))
          (if cached
              (funcall callback cached)
            (ogent-issues-br--run-async
             args
             (lambda (result)
               (ogent-issues-br--cache-set args result)
               (funcall callback result))
             error-callback)))))))

(defun ogent-issues-br-create (title callback &rest props)
  "Create a new issue with TITLE, calling CALLBACK with the result.
PROPS is a plist with optional :type, :priority, :description, :parent.
The last element of PROPS can be :error-callback followed by a function."
  (let ((err (ogent-issues-br-check-requirements))
        (error-callback (plist-get props :error-callback)))
    (if err
        (progn
          (if error-callback
              (funcall error-callback err)
            (user-error "%s" err))
          nil)
      (let ((args (list "create" "--title" title "--json")))
        ;; Add optional properties
        (when-let* ((type (plist-get props :type)))
          (setq args (append args (list "--type" type))))
        (when-let* ((priority (plist-get props :priority)))
          (setq args (append args (list "--priority" (number-to-string priority)))))
        (when-let* ((description (plist-get props :description)))
          (setq args (append args (list "--description" description))))
        (when-let* ((parent (plist-get props :parent)))
          (setq args (append args (list "--parent" parent))))
        (ogent-issues-br--run-async
         args
         (lambda (result)
           ;; Invalidate cache after mutation
           (ogent-issues-br-cache-invalidate)
           (funcall callback result))
         error-callback)))))

(defun ogent-issues-br--run-mutation (args callback error-callback)
  "Run br with ARGS as a plain-text mutation.
Invalidate the cache before calling CALLBACK on success.
Report failures through ERROR-CALLBACK when supplied."
  (if-let* ((err (ogent-issues-br-check-requirements)))
      (progn
        (if error-callback
            (funcall error-callback err)
          (user-error "%s" err))
        nil)
    (ogent-issues-br--run-async
     args
     (lambda (_result)
       (ogent-issues-br-cache-invalidate)
       (funcall callback))
     error-callback t)))

(defun ogent-issues-br-close (id reason callback &optional error-callback)
  "Close issue ID with REASON, calling CALLBACK on success.
ERROR-CALLBACK is called on error with an error message."
  (ogent-issues-br--run-mutation
   (list "close" id "--reason" reason) callback error-callback))

(defun ogent-issues-br-reopen (id callback &optional error-callback)
  "Reopen issue ID, calling CALLBACK on success.
ERROR-CALLBACK is called on error with an error message."
  (ogent-issues-br--run-mutation
   (list "reopen" id) callback error-callback))

(defun ogent-issues-br-start (id callback &optional error-callback)
  "Claim issue ID, calling CALLBACK on success.
ERROR-CALLBACK is called on error with an error message."
  (ogent-issues-br--run-mutation
   (list "update" id "--claim") callback error-callback))

(defun ogent-issues-br-comment (id text callback &optional error-callback)
  "Add comment TEXT to issue ID, calling CALLBACK on success.
ERROR-CALLBACK is called on error with an error message."
  (ogent-issues-br--run-mutation
   (list "comments" "add" id text) callback error-callback))

(defun ogent-issues-br-sync (callback &optional error-callback)
  "Run `br sync --flush-only', calling CALLBACK on success.
Exports the database to the git-friendly JSONL file; committing the
result is the caller's responsibility (br never runs git).
ERROR-CALLBACK is called on error with an error message."
  (ogent-issues-br--run-mutation
   '("sync" "--flush-only") callback error-callback))

(defconst ogent-issues-br--update-string-flags
  '((:title . "--title")
    (:status . "--status")
    (:type . "--type")
    (:assignee . "--assignee")
    (:description . "--description")
    (:design . "--design")
    (:acceptance-criteria . "--acceptance-criteria")
    (:notes . "--notes"))
  "Mapping from `ogent-issues-br-update' string props to br update flags.")

(defun ogent-issues-br--conflict (issue props expected)
  "Return the first changed field in PROPS whose ISSUE value differs from EXPECTED."
  (when (consp (car expected))
    (setq expected (cl-loop for (key . value) in expected append (list key value))))
  (cl-loop for (field old) on expected by #'cddr
           for key = (if (keywordp field) field (intern (format ":%s" field)))
           for prop = (pcase key
                        (:issue_type :type)
                        (:acceptance_criteria :acceptance-criteria)
                        (_ key))
           for source = (pcase prop
                          (:type :issue_type)
                          (:acceptance-criteria :acceptance_criteria)
                          (_ prop))
           for current = (plist-get issue source)
           when (if (eq prop :labels)
                    (and (or (plist-get props :add-labels)
                             (plist-get props :remove-labels))
                         (not (equal (sort (copy-sequence old) #'string<)
                                     (sort (copy-sequence current) #'string<))))
                  (and (plist-member props prop)
                       (if (assq prop ogent-issues-br--update-string-flags)
                           (not (equal (or old "") (or current "")))
                         (not (equal old current)))))
           return prop))

(defun ogent-issues-br-update (id callback &rest props)
  "Update issue ID with PROPS, calling CALLBACK on success.
PROPS is a plist of fields to change: :title, :status, :type,
:assignee, :description, :design, :acceptance-criteria and :notes
take strings (an explicit empty string passes through, which br
interprets as clearing the field); :priority takes a number;
:add-labels and :remove-labels take lists of label strings.
:expected accepts a plist or alist of original field values, keyed
by issue or update keywords.  Check these against a fresh read before
writing.  Use :error-callback to receive failures, including conflicts."
  (let ((args (list "update" id)))
    (pcase-dolist (`(,key . ,flag) ogent-issues-br--update-string-flags)
      (let ((value (plist-get props key)))
        (when (stringp value)
          (setq args (append args (list flag value))))))
    (let ((priority (plist-get props :priority)))
      (when (numberp priority)
        (setq args (append args (list "--priority"
                                      (number-to-string priority))))))
    (dolist (label (plist-get props :add-labels))
      (setq args (append args (list "--add-label" label))))
    (dolist (label (plist-get props :remove-labels))
      (setq args (append args (list "--remove-label" label))))
    (let ((expected (plist-get props :expected))
          (error-callback (plist-get props :error-callback))
          (directory default-directory))
      (if (null expected)
          (ogent-issues-br--run-mutation args callback error-callback)
        ;; Never validate against the cached snapshot used to open the form.
        (let ((ogent-issues-br-cache-ttl 0))
          (ogent-issues-br-get
           id
           (lambda (issue)
             (condition-case err
                 (let ((default-directory directory))
                   (unless issue
                     (error "Issue %s no longer exists" id))
                   (when-let* ((conflict (ogent-issues-br--conflict issue props expected)))
                     (error "Conflict on %s: %s changed, reload before applying"
                            id (substring (symbol-name conflict) 1)))
                   (ogent-issues-br--run-mutation args callback error-callback))
               (error
                (if error-callback
                    (funcall error-callback (error-message-string err))
                  (message "ogent: %s" (error-message-string err))))))
           error-callback))))))

(defun ogent-issues-br-dep-add (blocked-id blocker-id callback &optional error-callback)
  "Add dependency: BLOCKED-ID depends on BLOCKER-ID.
Calls CALLBACK on success, ERROR-CALLBACK on error."
  (ogent-issues-br--run-mutation
   (list "dep" "add" blocked-id blocker-id) callback error-callback))

;;; Org Agenda Projection

(declare-function org-agenda "org-agenda" (&optional arg keys restriction))
(defvar org-agenda-buffer)
(defvar org-agenda-buffer-name)
(defvar org-agenda-files)

(defcustom ogent-issues-agenda-file nil
  "File that receives the generated br-beads Org projection.
When nil, derive a per-project cache path under
`user-emacs-directory'/ogent/beads/ via `ogent-issues-br--agenda-file'.
The generated file is overwritten on every `ogent-issues-agenda'
invocation and never lives inside the project worktree."
  :type '(choice (const :tag "Derive per project" nil) file)
  :group 'ogent-issues-br)

(defun ogent-issues-br--agenda-file (&optional directory)
  "Return the Org projection file path for the beads project at DIRECTORY.
Honor `ogent-issues-agenda-file' when customized.  Otherwise derive
\"ogent/beads/<project>-<hash>.org\" under `user-emacs-directory',
where <hash> is the first eight characters of the md5 of the project
root's truename; the cache never writes into the worktree or
`.beads/'."
  (or ogent-issues-agenda-file
      (let* ((root (or (ogent-issues-br-project-root directory)
                       directory
                       default-directory))
             (truename (file-truename
                        (directory-file-name (expand-file-name root)))))
        (expand-file-name
         (format "ogent/beads/%s-%s.org"
                 (file-name-nondirectory truename)
                 (substring (md5 truename) 0 8))
         user-emacs-directory))))

(defconst ogent-issues-br--projection-keywords
  '(("open" . "TODO")
    ("in_progress" . "RUNNING")
    ("blocked" . "BLOCKED"))
  "Mapping from br issue status to Org TODO keyword.")

(defun ogent-issues-br--projection-priority (priority)
  "Return the Org priority cookie letter for br PRIORITY.
Map 0-1 to A, 2 to B, and 3 or higher (or nil) to C."
  (cond ((null priority) "C")
        ((<= priority 1) "A")
        ((= priority 2) "B")
        (t "C")))

(defun ogent-issues-br--projection-sorted (issues)
  "Return open/in_progress/blocked ISSUES in projection order.
Sort in-progress work first, then ascending priority, then id."
  (sort (seq-filter
         (lambda (issue)
           (member (plist-get issue :status)
                   '("open" "in_progress" "blocked")))
         issues)
        (lambda (a b)
          (let ((a-active (equal (plist-get a :status) "in_progress"))
                (b-active (equal (plist-get b :status) "in_progress")))
            (if (not (eq a-active b-active))
                a-active
              (let ((pa (or (plist-get a :priority) most-positive-fixnum))
                    (pb (or (plist-get b :priority) most-positive-fixnum)))
                (if (/= pa pb)
                    (< pa pb)
                  (string< (or (plist-get a :id) "")
                           (or (plist-get b :id) "")))))))))

(defun ogent-issues-br--issue-parent (issue)
  "Return the parent bead id recorded in the ISSUE plist, or nil.
br emits parent-child dependencies in two JSON shapes: the JSONL
export nests (:issue_id CHILD :depends_on_id PARENT :type
\"parent-child\") entries under :dependencies, while `br show
--json' nests (:id PARENT :dependency_type \"parent-child\")
entries and adds a top-level :parent string.  `br list --json'
carries only :dependency_count, so issues from plain list calls
yield nil.  Prefer the explicit :parent field, then the first
parent-child dependency entry."
  (let ((parent (plist-get issue :parent)))
    (if (and (stringp parent) (not (string-blank-p parent)))
        parent
      (seq-some
       (lambda (dep)
         (and (listp dep)
              (equal (or (plist-get dep :dependency_type)
                         (plist-get dep :type))
                     "parent-child")
              (let ((id (or (plist-get dep :depends_on_id)
                            (plist-get dep :id))))
                (and (stringp id)
                     (not (string-blank-p id))
                     id))))
       (plist-get issue :dependencies)))))

(defun ogent-issues-br--org-projection (issues root)
  "Return the Org-mode projection of br ISSUES for project ROOT.
Include only open, in_progress, and blocked issues as TODO headlines
with OGENT_ISSUE_ID/OGENT_ISSUE_TYPE/OGENT_BLOCKED_BY property
drawers, plus OGENT_ISSUE_PARENT for issues carrying a parent-child
dependency (see `ogent-issues-br--issue-parent'); indent description
bodies two spaces so stray structure markers stay inert."
  (with-temp-buffer
    (insert (format "#+title: br beads: %s\n" root))
    (insert "#+filetags: :ogent_beads:\n")
    (insert "#+TODO: TODO BLOCKED RUNNING | DONE\n")
    (insert "# Generated by ogent-issues-agenda; edits are overwritten.\n")
    (dolist (issue (ogent-issues-br--projection-sorted issues))
      (let ((id (or (plist-get issue :id) ""))
            (type (plist-get issue :issue_type))
            (blocked-by (plist-get issue :blocked_by))
            (description (plist-get issue :description)))
        (insert (format "\n* %s [#%s] %s: %s\n"
                        (cdr (assoc (plist-get issue :status)
                                    ogent-issues-br--projection-keywords))
                        (ogent-issues-br--projection-priority
                         (plist-get issue :priority))
                        id
                        (or (plist-get issue :title) "")))
        (insert ":PROPERTIES:\n")
        (insert (format ":OGENT_ISSUE_ID: %s\n" id))
        (when type
          (insert (format ":OGENT_ISSUE_TYPE: %s\n" type)))
        (when blocked-by
          (insert (format ":OGENT_BLOCKED_BY: %s\n"
                          (mapconcat #'identity blocked-by " "))))
        (when-let* ((parent (ogent-issues-br--issue-parent issue)))
          (insert (format ":OGENT_ISSUE_PARENT: %s\n" parent)))
        (insert ":END:\n")
        (when (and description
                   (string-match-p "[^ \t\n\r]" description))
          (dolist (line (split-string description "\n"))
            (insert "  " line "\n")))))
    (buffer-string)))

;;;###autoload
(defun ogent-issues-agenda ()
  "Display an Org agenda built from the project's br beads.
Fetch issues with `ogent-issues-br-list', regenerate the projection
file returned by `ogent-issues-br--agenda-file' (the file is
overwritten on every invocation), then open the Org agenda global
TODO view scoped to that file.  Inside the agenda buffer, `r' and
`g' re-read the projection file but do not re-run br; invoke this
command again to refresh from br.  State changes flow through
`ogent-issues', never back from the generated file."
  (interactive)
  (let ((root (ogent-issues-br-project-root))
        (file (ogent-issues-br--agenda-file)))
    (ogent-issues-br-list
     (lambda (issues)
       (require 'org-agenda)
       (make-directory (file-name-directory file) t)
       (with-temp-buffer
         (insert (ogent-issues-br--org-projection
                  issues (or root default-directory)))
         (ogent-file-write-atomically file))
       (let ((org-agenda-files (list file)))
         (org-agenda nil "t"))
       (when-let* ((buf (or (bound-and-true-p org-agenda-buffer)
                            (get-buffer org-agenda-buffer-name)))
                   ((buffer-live-p buf)))
         (with-current-buffer buf
           (setq-local org-agenda-files (list file)))))
     nil
     (lambda (err)
       (message "ogent-issues-agenda: %s" err)))))

;;; Cleanup

(defun ogent-issues-br-cleanup ()
  "Kill all active br processes and clear cache."
  (interactive)
  (dolist (proc ogent-issues-br--processes)
    (when (process-live-p proc)
      (kill-process proc)))
  (setq ogent-issues-br--processes nil)
  (ogent-issues-br-cache-invalidate)
  (message "ogent-issues-br: Cleaned up processes and cache"))

;;; Project Detection

(defun ogent-issues-br-project-root (&optional directory)
  "Find the beads project root starting from DIRECTORY.
DIRECTORY defaults to `default-directory'.
Returns the directory containing .beads, or nil if not found."
  (locate-dominating-file (or directory default-directory) ".beads"))

(defun ogent-issues-br-project-name (&optional directory)
  "Get the project name for the beads project at DIRECTORY.
Returns the directory name of the project root."
  (when-let* ((root (ogent-issues-br-project-root directory)))
    (file-name-nondirectory (directory-file-name root))))

(provide 'ogent-issues-br)

;;; ogent-issues-br.el ends here
