;;; ogent-tools.el --- Tool implementations for ogent -*- lexical-binding: t; -*-

;;; Commentary:
;; Core tool implementations for ogent's LLM function calling.
;; These tools mirror Claude Code's tool set for familiar UX.
;;
;; Tools are registered via `ogent-tool-registry' in ogent-models.el
;; and executed by gptel's tool-use FSM.

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'subr-x)
(autoload 'ogent-tool-results-read "ogent-tool-results")
(autoload 'ogent-tool-results-format "ogent-tool-results")
(autoload 'ogent-tool-results-glob "ogent-tool-results")
(autoload 'ogent-tool-process-grep "ogent-tool-process")
(autoload 'ogent-tool-process-grep-async "ogent-tool-process")
(autoload 'ogent-tool-process-bash "ogent-tool-process")
(autoload 'ogent-tool-process-bash-async "ogent-tool-process")
(autoload 'ogent-tool-process-cancel "ogent-tool-process")

;; Forward declaration for variable defined in ogent-models.el
(defvar ogent-tool-registry)

(defgroup ogent-tools nil
  "Configuration for ogent tool implementations."
  :group 'ogent)

(defcustom ogent-tools-max-file-lines 2000
  "Maximum lines to return from file read operations."
  :type 'integer
  :group 'ogent-tools)

(defcustom ogent-tools-max-output-chars 30000
  "Maximum characters to return from tool output."
  :type 'integer
  :group 'ogent-tools)

(defcustom ogent-tools-shell-timeout 120
  "Default timeout in seconds for shell commands."
  :type 'integer
  :group 'ogent-tools)

(defcustom ogent-tools-result-format 'text
  "Result format for registered model-facing tool calls.
Keep legacy text by default.  Select `json' for versioned status/data/error/next
envelopes and structured pagination arguments.  Re-register tools after changing
this option; `ogent-agent-call' always uses structured results independently."
  :type '(choice (const text) (const json))
  :group 'ogent-tools)


(defcustom ogent-tools-grep-timeout 30
  "Default timeout in seconds for grep searches."
  :type 'integer
  :group 'ogent-tools)

(defcustom ogent-tools-grep-max-count 200
  "Maximum matches per file returned by grep searches."
  :type 'integer
  :group 'ogent-tools)

(defcustom ogent-tools-project-root nil
  "Project root for relative path resolution.
If nil, uses `default-directory' or projectile/project.el root."
  :type '(choice (const nil) directory)
  :group 'ogent-tools)

(defcustom ogent-tools-stream-callback nil
  "Function called with streaming output from tools.
If set, receives (TOOL-NAME TYPE DATA) where:
  TOOL-NAME is a symbol like `bash' or `grep'
  TYPE is one of: `start', `stdout', `stderr', `progress', `done', `error'
  DATA varies by type:
    start: plist with :command, :directory
    stdout/stderr: string of output chunk
    progress: plist with :bytes, :lines, :elapsed
    done: plist with :exit-code, :duration
    error: error message string"
  :type '(choice (const nil) function)
  :group 'ogent-tools)

(defcustom ogent-tools-show-progress t
  "Whether to show progress indicators for long-running tools.
When non-nil, displays spinner and byte counts in echo area."
  :type 'boolean
  :group 'ogent-tools)

;;; Streaming Infrastructure

(defvar ogent-tools--progress-timer nil
  "Timer for updating progress display.")

(defvar ogent-tools--progress-state nil
  "Current progress state plist with :tool, :bytes, :lines, :start-time.")

(defconst ogent-tools--spinner-frames '("⠋" "⠙" "⠹" "⠸" "⠼" "⠴" "⠦" "⠧" "⠇" "⠏")
  "Frames for progress spinner animation.")

(defvar ogent-tools--spinner-index 0
  "Current spinner frame index.")

(defun ogent-tools--format-bytes (bytes)
  "Format BYTES as human-readable string."
  (cond
   ((< bytes 1024) (format "%d B" bytes))
   ((< bytes (* 1024 1024)) (format "%.1f KB" (/ bytes 1024.0)))
   (t (format "%.1f MB" (/ bytes (* 1024.0 1024.0))))))

(defun ogent-tools--progress-update ()
  "Update the progress display in echo area."
  (when (and ogent-tools-show-progress ogent-tools--progress-state)
    (let* ((tool (plist-get ogent-tools--progress-state :tool))
           (bytes (plist-get ogent-tools--progress-state :bytes))
           (lines (plist-get ogent-tools--progress-state :lines))
           (start (plist-get ogent-tools--progress-state :start-time))
           (elapsed (float-time (time-subtract (current-time) start)))
           (spinner (nth ogent-tools--spinner-index ogent-tools--spinner-frames)))
      (setq ogent-tools--spinner-index
            (mod (1+ ogent-tools--spinner-index)
                 (length ogent-tools--spinner-frames)))
      (message "%s %s: %s | %d lines | %.1fs"
               spinner tool
               (ogent-tools--format-bytes bytes)
               lines elapsed))))

(defun ogent-tools--stream-start (tool-name &optional info)
  "Signal start of streaming for TOOL-NAME with optional INFO plist."
  (setq ogent-tools--progress-state
        (list :tool tool-name
              :bytes 0
              :lines 0
              :start-time (current-time)))
  (setq ogent-tools--spinner-index 0)
  ;; Start progress timer
  (when ogent-tools-show-progress
    (when ogent-tools--progress-timer
      (cancel-timer ogent-tools--progress-timer))
    (setq ogent-tools--progress-timer
          (run-at-time 0.1 0.1 #'ogent-tools--progress-update)))
  ;; Notify callback
  (when ogent-tools-stream-callback
    (funcall ogent-tools-stream-callback tool-name 'start info)))

(defun ogent-tools--stream-output (tool-name type data)
  "Stream output DATA of TYPE for TOOL-NAME.
TYPE is `stdout' or `stderr'."
  (when ogent-tools--progress-state
    ;; Update counters
    (let ((bytes (+ (plist-get ogent-tools--progress-state :bytes)
                    (length data)))
          (lines (+ (plist-get ogent-tools--progress-state :lines)
                    (cl-count ?\n data))))
      (plist-put ogent-tools--progress-state :bytes bytes)
      (plist-put ogent-tools--progress-state :lines lines)))
  ;; Notify callback
  (when ogent-tools-stream-callback
    (funcall ogent-tools-stream-callback tool-name type data)))

(defun ogent-tools--stream-done (tool-name exit-code)
  "Signal completion of TOOL-NAME with EXIT-CODE."
  (let ((duration (when ogent-tools--progress-state
                    (float-time
                     (time-subtract (current-time)
                                    (plist-get ogent-tools--progress-state :start-time))))))
    ;; Stop progress timer
    (when ogent-tools--progress-timer
      (cancel-timer ogent-tools--progress-timer)
      (setq ogent-tools--progress-timer nil))
    ;; Final message
    (when ogent-tools-show-progress
      (message "%s completed (exit %d) in %.1fs"
               (or (plist-get ogent-tools--progress-state :tool) tool-name)
               exit-code
               (or duration 0)))
    ;; Notify callback
    (when ogent-tools-stream-callback
      (funcall ogent-tools-stream-callback tool-name 'done
               (list :exit-code exit-code :duration duration)))
    ;; Clear state
    (setq ogent-tools--progress-state nil)))

(defun ogent-tools--stream-error (tool-name message)
  "Signal error for TOOL-NAME with MESSAGE."
  ;; Stop progress timer
  (when ogent-tools--progress-timer
    (cancel-timer ogent-tools--progress-timer)
    (setq ogent-tools--progress-timer nil))
  ;; Notify callback
  (when ogent-tools-stream-callback
    (funcall ogent-tools-stream-callback tool-name 'error message))
  ;; Clear state
  (setq ogent-tools--progress-state nil))

;;; Helper Functions

(defun ogent-tools--project-root ()
  "Return the project root directory."
  (or ogent-tools-project-root
      (and (fboundp 'projectile-project-root)
           (projectile-project-root))
      (and (fboundp 'project-root)
           (when-let ((proj (project-current)))
             (project-root proj)))
      default-directory))

(defun ogent-tools--resolve-path (path)
  "Resolve PATH to absolute, expanding ~ and relative paths."
  (if (or (file-name-absolute-p path)
          (string-prefix-p "~" path))
      (expand-file-name path)
    (expand-file-name path (ogent-tools--project-root))))

(defun ogent-tools--truncate-output (output max-chars)
  "Truncate OUTPUT to MAX-CHARS, adding notice if truncated."
  (if (> (length output) max-chars)
      (concat (substring output 0 max-chars)
              "\n\n[Output truncated. Total length: "
              (number-to-string (length output)) " chars]")
    output))

;;; Async Process Helpers

(defvar ogent-tools--active-processes nil
  "Alist of (process . callback-info) for active async tool processes.")

(defun ogent-tools--drop-active-process (process)
  "Remove PROCESS from the active async process registry."
  (setq ogent-tools--active-processes
        (assq-delete-all process ogent-tools--active-processes)))

(defun ogent-tools--cancel-timer (timer)
  "Cancel TIMER when it is non-nil."
  (when timer
    (cancel-timer timer)))

(defun ogent-tools--kill-buffer-if-live (buffer)
  "Kill BUFFER when it is still live."
  (when (buffer-live-p buffer)
    (kill-buffer buffer)))

(defun ogent-tools--append-to-buffer-if-live (buffer text)
  "Append TEXT to BUFFER when BUFFER is still live."
  (when (buffer-live-p buffer)
    (with-current-buffer buffer
      (goto-char (point-max))
      (insert text))))

(defun ogent-tools--format-timeout (seconds)
  "Return SECONDS formatted for timeout messages."
  (if (integerp seconds)
      (format "%ds" seconds)
    (format "%.1fs" seconds)))

;;; Tool: Read File

(defun ogent-tool--read-file (file-path &optional offset limit format)
  "Return a numbered page of text from FILE-PATH.
OFFSET is the starting line number (1-indexed, default 1).
LIMIT is the max lines to read (default `ogent-tools-max-file-lines').
Name the next offset when more lines remain; mark truncated long lines.
When FORMAT is `plist' or `json', return structured lines and continuations."
  (if format
      (progn
        (ogent-tool-results-format nil format)
        (ogent-tool-results-format (ogent-tool-results-read file-path offset limit) format))
    (unless (and (stringp file-path) (not (string-empty-p file-path)))
      (user-error "Invalid read_file file_path; use a non-empty string or glob to find a file"))
    (let* ((path (ogent-tools--resolve-path file-path))
           (offset (or offset 1))
           (limit (or limit ogent-tools-max-file-lines)))
      (unless (and (integerp offset) (> offset 0))
	(user-error "Invalid read_file offset; use a positive line number, such as offset=1"))
      (unless (and (integerp limit) (> limit 0))
	(user-error "Invalid read_file limit; use a positive integer, such as limit=200"))
      (unless (file-exists-p path)
	(user-error "File not found: %s; use glob with path %s to locate it"
                    path (file-name-directory path)))
      (unless (file-regular-p path)
	(user-error "Invalid read_file file_path: %s is not a regular file; use glob to list files" path))
      (unless (file-readable-p path)
	(user-error "File not readable: %s; choose a readable file_path" path))
      ;; Check for binary
      (when (with-temp-buffer
              (insert-file-contents-literally path nil 0 1000)
              (goto-char (point-min))
              (search-forward "\0" nil t))
	(user-error "Binary file detected: %s; choose a text file_path or a format-aware reader" path))
      ;; Read with line numbers
      (with-temp-buffer
	(insert-file-contents path)
	(let* ((content (buffer-string))
               (lines (unless (string-empty-p content)
			(split-string content "\n")))
               (result nil)
               (line-num 1))
          (when (string-suffix-p "\n" content) (setq lines (butlast lines)))
          (when (and lines (> offset (length lines)))
            (user-error "Invalid read_file offset %d exceeds %d lines in %s; use offset=1"
			offset (length lines) path))
          (dolist (line lines)
            (when (and (>= line-num offset)
                       (< (length result) limit))
              ;; Truncate very long lines
              (let ((truncated (if (> (length line) 2000)
                                   (format "%s... [line %d truncated to 2000 characters]"
                                           (substring line 0 2000) line-num)
				 line)))
		(push (format "%6d\t%s" line-num truncated) result)))
            (cl-incf line-num))
          (let ((next (+ offset (length result)))
		(page (string-join (nreverse result) "\n")))
            (concat
             (if lines page "(empty file)")
             (when (<= next (length lines))
               (format "\n\n[More lines available. Next call: read_file(file_path=%S, offset=%d, limit=%d)]"
                       file-path next limit)))))))))

;;; Tool: Glob (File Search)

(defun ogent-tools--glob-match-p (pattern path)
  "Return non-nil when PATH matches PATTERN by complete path components."
  (let ((parts (vconcat (split-string pattern "/")))
        (names (vconcat (split-string path "/")))
        (memo (make-hash-table :test #'equal)))
    (cl-labels
        ((match (p n)
           (let* ((key (cons p n))
                  (cached (gethash key memo 'missing)))
             (if (not (eq cached 'missing)) cached
               (let ((value
                      (cond ((= p (length parts)) (= n (length names)))
                            ((equal (aref parts p) "**")
                             (or (match (1+ p) n)
                                 (and (< n (length names)) (match p (1+ n)))))
                            (t (and (< n (length names))
                                    (string-match-p (wildcard-to-regexp (aref parts p)) (aref names n))
                                    (match (1+ p) (1+ n)))))))
                 (puthash key value memo))))))
      (match 0 0))))

(defun ogent-tools--glob-files (pattern path &optional validate-path)
  "Return all regular files matching PATTERN under PATH, newest first.
Call VALIDATE-PATH on each matching path before filtering regular files."
  (let* ((case-fold-search nil)
         (dir (if path
                  (ogent-tools--resolve-path path)
                (ogent-tools--project-root)))
         (default-directory (file-name-as-directory dir))
         files)
    (unless (and (stringp pattern) (not (string-empty-p pattern)))
      (user-error "Invalid glob pattern; use a non-empty string, such as pattern=**/*.el"))
    (unless (file-directory-p dir)
      (user-error "Invalid glob path: %s is not a directory; set path to an existing directory" dir))
    (setq files
          (if (member "**" (split-string pattern "/"))
              ;; Look for wildcards in PATTERN only: PATH is literal, even
              ;; when it holds a directory named like "[slug]".
              (let* ((literal (or (file-name-directory
                                   (substring pattern 0 (string-match "[*?\\[]" pattern)))
                                  ""))
                     (base (file-name-as-directory (expand-file-name literal dir)))
                     (relative-pattern (substring pattern (length literal))))
                (unless (file-directory-p base)
                  (user-error "Invalid glob path: %s is not a directory; use an existing path" base))
                (seq-filter
                 (lambda (file) (ogent-tools--glob-match-p relative-pattern (file-relative-name file base)))
                 (directory-files-recursively base ".")))
            (file-expand-wildcards pattern t)))
    (when validate-path
      (dolist (file files) (funcall validate-path file)))
    (setq files (seq-filter #'file-regular-p files))
    ;; Sort by mtime, newest first
    (setq files
          (sort files
                (lambda (a b)
                  (let ((a-time (file-attribute-modification-time (file-attributes a)))
                        (b-time (file-attribute-modification-time (file-attributes b))))
                    (if (time-equal-p a-time b-time)
                        (string< a b)
                      (time-less-p b-time a-time))))))
    files))

(defun ogent-tool--glob (pattern &optional path format offset limit)
  "Find files matching glob PATTERN under PATH, defaulting to project root.
Return up to 100 paths, newest first, with an explicit truncation notice.
When FORMAT is `plist' or `json', return a page sorted by path, starting at
zero-based OFFSET and containing at most LIMIT files (default 100)."
  (if format
      (progn
        (ogent-tool-results-format nil format)
        (ogent-tool-results-format (ogent-tool-results-glob pattern path offset limit) format))
    (let ((files (ogent-tools--glob-files pattern path)))
      (if files
          (concat (string-join (seq-take files 100) "\n")
                  (when (> (length files) 100)
                    (format "\n\n[Showing 100 of %d files. Use ogent-agent-call with offset=100 for more.]"
                            (length files))))
        "No files found matching pattern"))))

;;; Tool: Grep (Content Search)

(defun ogent-tools--grep-pattern (pattern)
  "Return validated grep PATTERN."
  (unless (and (stringp pattern)
               (not (string-empty-p (string-trim pattern))))
    (user-error "Invalid grep pattern; use a non-empty string, such as pattern=needle"))
  pattern)

(defun ogent-tools--grep-target (path)
  "Return a plist describing PATH as a grep target.
The plist contains :directory for process `default-directory' and
:target for the file or directory passed to grep."
  (let* ((resolved (if path
                       (ogent-tools--resolve-path path)
                     (ogent-tools--project-root)))
         (expanded (expand-file-name resolved)))
    (cond
     ((file-directory-p expanded)
      (let ((directory (file-name-as-directory expanded)))
        (list :directory directory :target directory)))
     ((file-regular-p expanded)
      (list :directory (file-name-directory expanded)
            :target expanded))
     (t
      (error "Search path not found: %s" expanded)))))

(defun ogent-tools--grep-command (pattern target glob-filter context)
  "Build a search command for PATTERN in TARGET.
Use GLOB-FILTER and CONTEXT to shape the command."
  (unless (and (integerp context) (>= context 0))
    (user-error "Invalid grep context_lines; use a non-negative integer, such as context_lines=0"))
  (unless (or (null glob-filter) (stringp glob-filter))
    (user-error "Invalid grep glob_filter; use a string, such as glob_filter=*.el"))
  (let ((use-rg (executable-find "rg"))
        (max-count (and (integerp ogent-tools-grep-max-count)
                        (> ogent-tools-grep-max-count 0)
                        ogent-tools-grep-max-count)))
    (mapconcat
     #'shell-quote-argument
     (append
      (if use-rg
          '("rg" "--no-heading" "--line-number" "--color=never")
        '("grep" "-rn"))
      (when (> context 0) (list "-C" (number-to-string context)))
      (when max-count (list "-m" (number-to-string max-count)))
      (when glob-filter
        (if use-rg (list "-g" glob-filter)
          (list (concat "--include=" glob-filter))))
      (list "--" pattern target))
     " ")))

(defun ogent-tools--grep-failure (status diagnostic)
  "Return corrective search failure text for STATUS and DIAGNOSTIC."
  (format "grep failed (exit %s): %s. Check pattern syntax and path; retry grep with a valid pattern, such as needle"
          status (string-trim diagnostic)))

(defun ogent-tool--grep (pattern &optional path glob-filter context-lines format offset limit)
  "Search for PATTERN in files with streaming progress.
PATH is file or directory to search (default project root).
GLOB-FILTER limits to matching files (e.g., \"*.el\").
CONTEXT-LINES shows N lines before/after matches.
Output is streamed incrementally via `ogent-tools-stream-callback'.
When FORMAT is `plist' or `json', return match objects with zero-based OFFSET
and page LIMIT, including exact paths, positions, context and counts."
  (if format
      (progn
        (ogent-tool-results-format nil format)
        (ogent-tool-results-format
         (ogent-tool-process-grep pattern path glob-filter context-lines offset limit) format))
    (let* ((pattern (ogent-tools--grep-pattern pattern))
           (target-info (ogent-tools--grep-target path))
           (dir (plist-get target-info :directory))
           (target (plist-get target-info :target))
           (context (or context-lines 0))
           (cmd (ogent-tools--grep-command pattern target glob-filter context))
           (default-directory dir)
           (output-buffer (generate-new-buffer " *ogent-grep*"))
           (stderr-buffer (generate-new-buffer " *ogent-grep-stderr*"))
           output-chunks
           exit-code output
           reported-error)
      (ogent-tools--stream-start 'grep
				 (list :pattern pattern
                                       :directory dir
                                       :target target
                                       :filter glob-filter))
      (condition-case err
          (progn
            (unwind-protect
		(let ((proc (make-process
                             :name "ogent-grep"
                             :command (list shell-file-name
                                            shell-command-switch
                                            cmd)
                             :buffer output-buffer
                             :stderr stderr-buffer
                             :sentinel #'ignore
                             :noquery t
                             :filter (lambda (_proc chunk)
                                       (push chunk output-chunks)
                                       (ogent-tools--append-to-buffer-if-live
					output-buffer chunk)
                                       (ogent-tools--stream-output 'grep
                                                                   'stdout
                                                                   chunk)))))
                  (when-let ((stderr-proc (get-buffer-process stderr-buffer)))
                    (set-process-query-on-exit-flag stderr-proc nil)
                    (set-process-sentinel stderr-proc #'ignore))
                  (let ((deadline (+ (float-time) ogent-tools-grep-timeout)))
                    (while (and (process-live-p proc)
				(< (float-time) deadline))
                      (accept-process-output proc 0.1))
                    (when (process-live-p proc)
                      (kill-process proc)
                      (setq reported-error t)
                      (ogent-tools--stream-error
                       'grep
                       (format "Timeout after %s"
                               (ogent-tools--format-timeout
				ogent-tools-grep-timeout)))
                      (error "grep timed out after %s"
                             (ogent-tools--format-timeout
                              ogent-tools-grep-timeout))))
                  (while (accept-process-output proc 0.01))
                  (when-let ((stderr-proc (get-buffer-process stderr-buffer)))
                    (while (accept-process-output stderr-proc 0.01)))
                  (set-process-filter proc nil)
                  (setq exit-code (process-exit-status proc))
                  (setq output (apply #'concat (nreverse output-chunks)))
                  (unless (memq exit-code '(0 1))
                    (user-error "%s" (ogent-tools--grep-failure
                                      exit-code
                                      (with-current-buffer stderr-buffer
					(buffer-string))))))
              (ogent-tools--kill-buffer-if-live output-buffer)
              (ogent-tools--kill-buffer-if-live stderr-buffer))
            (ogent-tools--stream-done 'grep exit-code)
            (ogent-tools--truncate-output
             (if (string-empty-p output)
		 "No matches found"
               (format "%s\n\n[%d result lines]"
                       output
                       (length (split-string output "\n" t))))
             ogent-tools-max-output-chars))
	(error
	 (ogent-tools--kill-buffer-if-live output-buffer)
	 (ogent-tools--kill-buffer-if-live stderr-buffer)
	 (unless reported-error
           (ogent-tools--stream-error 'grep (error-message-string err)))
	 (signal (car err) (cdr err)))))))

(defun ogent-tool--grep-async (pattern &optional path glob-filter context-lines callback)
  "Search for PATTERN asynchronously with streaming.
PATH, GLOB-FILTER, CONTEXT-LINES as in `ogent-tool--grep'.
CALLBACK is called with (TYPE DATA) where TYPE is:
  - `match': DATA is a matched line string
  - `done': DATA is the total match count
  - `error': DATA is an error message
If CALLBACK is nil, results are only reported via `ogent-tools-stream-callback'."
  (let* ((pattern (ogent-tools--grep-pattern pattern))
         (target-info (ogent-tools--grep-target path))
         (dir (plist-get target-info :directory))
         (target (plist-get target-info :target))
         (context (or context-lines 0))
         (cmd (ogent-tools--grep-command pattern target glob-filter context))
         (default-directory dir)
         (match-count 0)
         (pending-line "")
         (stderr-buffer (generate-new-buffer " *ogent-grep-stderr*"))
         completed timed-out timer proc)
    (ogent-tools--stream-start 'grep
                               (list :pattern pattern
                                     :directory dir
                                     :target target
                                     :filter glob-filter))
    (condition-case err
        (cl-labels
            ((emit-line
               (line)
               (unless (string-empty-p line)
		 (cl-incf match-count)
		 (when callback
                   (funcall callback 'match line))))
             (emit-output
               (output)
               (let* ((text (concat pending-line output))
                      (lines (split-string text "\n")))
		 (setq pending-line (car (last lines)))
		 (dolist (line (butlast lines))
                   (emit-line line))))
             (stderr-text
               ()
               (if (buffer-live-p stderr-buffer)
                   (with-current-buffer stderr-buffer
                     (buffer-string))
		 "")))
          (setq proc (make-process
                      :name "ogent-grep-async"
                      :command (list shell-file-name
                                     shell-command-switch
                                     cmd)
                      :stderr stderr-buffer
                      :noquery t
                      :filter (lambda (_proc output)
				(ogent-tools--stream-output 'grep
                                                            'stdout
                                                            output)
				(emit-output output))))
          (when-let ((stderr-proc (get-buffer-process stderr-buffer)))
            (set-process-query-on-exit-flag stderr-proc nil)
            (set-process-sentinel stderr-proc #'ignore)
            (set-process-filter
             stderr-proc
             (lambda (_proc output)
               (ogent-tools--append-to-buffer-if-live stderr-buffer output)
               (ogent-tools--stream-output 'grep 'stderr output))))
          (set-process-sentinel
           proc
           (lambda (process event)
             (unless completed
               (setq completed t)
               (ogent-tools--cancel-timer timer)
               (ogent-tools--drop-active-process process)
               (unless (string-empty-p pending-line)
                 (emit-line pending-line)
                 (setq pending-line ""))
               (if timed-out
                   (let ((message (format "Timeout after %s"
                                          (ogent-tools--format-timeout
                                           ogent-tools-grep-timeout))))
                     (ogent-tools--stream-error 'grep message)
                     (when callback
                       (funcall callback 'error message)))
                 (let ((status (process-exit-status process)))
                   (cond
                    ((and (string-match-p "finished\\|exited" event)
                          (memq status '(0 1)))
                     (ogent-tools--stream-done 'grep status)
                     (when callback
                       (funcall callback 'done match-count)))
                    (t
                     (let ((message (string-trim
                                     (or (and (buffer-live-p stderr-buffer)
                                              (stderr-text))
                                         ""))))
                       (when (string-empty-p message)
                         (setq message (string-trim event)))
                       (setq message (ogent-tools--grep-failure status message))
                       (ogent-tools--stream-error 'grep message)
                       (when callback
                         (funcall callback 'error message))))))))
             (ogent-tools--kill-buffer-if-live stderr-buffer)))
          (when (> ogent-tools-grep-timeout 0)
            (setq timer
                  (run-at-time ogent-tools-grep-timeout nil
                               (lambda ()
                                 (when (and (process-live-p proc)
                                            (not completed))
                                   (setq timed-out t)
                                   (kill-process proc))))))
          (push (cons proc (list :callback callback
                                 :timer timer
                                 :stderr-buffer stderr-buffer))
		ogent-tools--active-processes)
          proc)
      (error
       (ogent-tools--cancel-timer timer)
       (ogent-tools--kill-buffer-if-live stderr-buffer)
       (let ((message (error-message-string err)))
         (ogent-tools--stream-error 'grep message)
         (when callback
           (funcall callback 'error message)))
       nil))))

;;; Tool: Bash (Shell Execution)

(defcustom ogent-tools-bash-stream-threshold 0
  "Byte threshold above which bash output is streamed.
Set to 0 to always stream, or a larger value to only stream
for commands that produce significant output."
  :type 'integer
  :group 'ogent-tools)

(defun ogent-tools--bash-validate (command working-directory timeout)
  "Validate COMMAND, WORKING-DIRECTORY and TIMEOUT before spawning a process."
  (unless (and (stringp command) (not (string-empty-p (string-trim command))))
    (user-error "Invalid bash command; use a nonempty string, such as command=\"pwd\""))
  (unless (or (null working-directory) (stringp working-directory))
    (user-error "Invalid bash working_directory; use a directory path string"))
  (unless (file-directory-p (if working-directory
                                (ogent-tools--resolve-path working-directory)
                              (ogent-tools--project-root)))
    (user-error "Invalid bash working_directory; use an existing directory"))
  (unless (and (numberp timeout) (> timeout 0))
    (user-error "Invalid bash timeout; use positive seconds, such as timeout=120")))

(defun ogent-tool--bash (command &optional working-directory timeout format)
  "Execute shell COMMAND with streaming progress.
WORKING-DIRECTORY defaults to project root.
TIMEOUT in seconds (default `ogent-tools-shell-timeout').
Output is streamed incrementally via `ogent-tools-stream-callback'.
When FORMAT is `plist' or `json', return separate stdout/stderr, exit_code,
timeout, cancellation and truncation fields, retaining partial output."
  (if format
      (progn
        (ogent-tool-results-format nil format)
        (ogent-tool-results-format
         (ogent-tool-process-bash command working-directory timeout) format))
    (ogent-tools--bash-validate command working-directory
				(or timeout ogent-tools-shell-timeout))
    (let* ((default-directory (if working-directory
                                  (ogent-tools--resolve-path working-directory)
				(ogent-tools--project-root)))
           (timeout-secs (or timeout ogent-tools-shell-timeout))
           (output-buffer (generate-new-buffer " *ogent-bash*"))
           (stderr-buffer (generate-new-buffer " *ogent-bash-stderr*"))
           exit-code stdout-text stderr-text)
      ;; Signal start
      (ogent-tools--stream-start 'bash
				 (list :command command
                                       :directory default-directory))
      (unwind-protect
          (progn
            ;; Use make-process for separate stdout/stderr handling
            (let* ((proc (make-process
                          :name "ogent-bash"
                          :command (list shell-file-name
					 shell-command-switch
					 command)
                          :buffer output-buffer
                          :stderr stderr-buffer
                          :sentinel #'ignore
                          :noquery t
                          :filter (lambda (_proc output)
                                    (ogent-tools--append-to-buffer-if-live
                                     output-buffer output)
                                    (ogent-tools--stream-output 'bash 'stdout output))))
                   ;; Set up stderr filter
                   (stderr-proc (get-buffer-process stderr-buffer)))
              ;; Don't query on stderr process exit either
              (when stderr-proc
		(set-process-query-on-exit-flag stderr-proc nil)
		(set-process-sentinel stderr-proc #'ignore))
              (when stderr-proc
		(set-process-filter
		 stderr-proc
		 (lambda (_proc output)
                   (ogent-tools--append-to-buffer-if-live stderr-buffer output)
                   (ogent-tools--stream-output 'bash 'stderr output))))
              ;; Wait for completion with timeout
              (let ((deadline (+ (float-time) timeout-secs)))
		(while (and (process-live-p proc)
                            (< (float-time) deadline))
                  (accept-process-output proc 0.1))
		;; Check for timeout
		(when (process-live-p proc)
                  (kill-process proc)
                  (ogent-tools--stream-error 'bash
                                             (format "Timeout after %s"
                                                     (ogent-tools--format-timeout
                                                      timeout-secs)))
                  (error "Command timed out after %s"
			 (ogent-tools--format-timeout timeout-secs))))
              ;; Emacs 29 can report process exit before delivering final pipe
              ;; data to filters.
              (while (accept-process-output proc 0.01))
              (when stderr-proc
		(while (accept-process-output stderr-proc 0.01)))
              (setq exit-code (process-exit-status proc)))
            ;; Collect output
            (setq stdout-text (if (buffer-live-p output-buffer)
                                  (with-current-buffer output-buffer
                                    (buffer-string))
				""))
            (setq stderr-text (if (buffer-live-p stderr-buffer)
                                  (with-current-buffer stderr-buffer
                                    (buffer-string))
				"")))
	;; Cleanup
	(ogent-tools--kill-buffer-if-live output-buffer)
	(ogent-tools--kill-buffer-if-live stderr-buffer))
      ;; Signal completion
      (ogent-tools--stream-done 'bash exit-code)
      ;; Format result
      (concat
       (ogent-tools--truncate-output
	(concat
	 (if (string-empty-p stdout-text)
             "(no stdout)"
           stdout-text)
	 (unless (string-empty-p stderr-text)
           (concat "\n\n--- stderr ---\n" stderr-text)))
	ogent-tools-max-output-chars)
       (format "\n\nExit code: %s" exit-code)))))

(defun ogent-tool--bash-async (command &optional working-directory timeout callback)
  "Execute shell COMMAND asynchronously with streaming output.
WORKING-DIRECTORY defaults to project root.
TIMEOUT in seconds (default `ogent-tools-shell-timeout').
CALLBACK is called with (TYPE DATA) where TYPE is:
  - `stdout': DATA is a string of stdout chunk
  - `stderr': DATA is a string of stderr chunk
  - `done': DATA is the exit code (integer)
  - `error': DATA is an error message
If CALLBACK is nil, results are only reported via `ogent-tools-stream-callback'."
  (let ((validation-error
         (condition-case err
             (progn
               (ogent-tools--bash-validate command working-directory
                                           (or timeout ogent-tools-shell-timeout))
               nil)
           (error (error-message-string err)))))
    (if validation-error
        (progn
          (ogent-tools--stream-error 'bash validation-error)
          (when callback (funcall callback 'error validation-error))
          nil)
      (let* ((default-directory (if working-directory
                                    (ogent-tools--resolve-path working-directory)
				  (ogent-tools--project-root)))
             (timeout-secs (or timeout ogent-tools-shell-timeout))
             (proc-name (format "ogent-bash-%d" (random 100000)))
             (output-count 0)
             truncated
             (stderr-buffer (generate-new-buffer " *ogent-bash-stderr*"))
             proc timer timed-out completed)
	;; Signal start
	(ogent-tools--stream-start 'bash
				   (list :command command
					 :directory default-directory))
	(condition-case err
            (cl-labels
		((emit (type output)
		   (ogent-tools--stream-output 'bash type output)
		   (let ((remaining (max 0 (- ogent-tools-max-output-chars output-count))))
                     (when (and callback (> remaining 0))
                       (funcall callback type (substring output 0 (min remaining (length output)))))
                     (cl-incf output-count (length output))
                     (when (and callback (> (length output) remaining) (not truncated))
                       (setq truncated t)
                       (funcall callback type "\n[Output truncated]\n")))))
              (setq proc (make-process
			  :name proc-name
			  :command (list shell-file-name
					 shell-command-switch
					 command)
			  :stderr stderr-buffer
			  :noquery t
			  :filter (lambda (_process output)
                                    (emit 'stdout output))))
              ;; Set up stderr filter
              (when-let ((stderr-proc (get-buffer-process stderr-buffer)))
		(set-process-query-on-exit-flag stderr-proc nil)
		(set-process-sentinel stderr-proc #'ignore)
		(set-process-filter
		 stderr-proc
		 (lambda (_proc output)
		   (emit 'stderr output))))
              ;; Set up sentinel for completion
              (set-process-sentinel
               proc
               (lambda (process event)
		 (unless completed
		   (setq completed t)
		   (ogent-tools--cancel-timer timer)
		   (ogent-tools--drop-active-process process)
		   (while (accept-process-output process 0.01))
		   (when-let ((stderr-proc (get-buffer-process stderr-buffer)))
                     (while (accept-process-output stderr-proc 0.01)))
		   (ogent-tools--kill-buffer-if-live stderr-buffer)
		   (if timed-out
                       (let ((message (format "Timeout after %s"
                                              (ogent-tools--format-timeout timeout-secs))))
			 (ogent-tools--stream-error 'bash message)
			 (when callback
			   (funcall callback 'error message)))
                     (let ((status (process-exit-status process)))
                       (if (string-match-p "finished\\|exited" event)
			   (progn
                             (ogent-tools--stream-done 'bash status)
                             (when callback
                               (funcall callback 'done status)))
			 (let ((message (format "Process %s: %s"
						(process-name process)
						(string-trim event))))
			   (ogent-tools--stream-error 'bash message)
			   (when callback
                             (funcall callback 'error message)))))))))
              ;; Set up timeout
              (when (> timeout-secs 0)
		(setq timer
                      (run-at-time timeout-secs nil
				   (lambda ()
                                     (when (and (process-live-p proc)
						(not completed))
                                       (setq timed-out t)
                                       (kill-process proc))))))
              ;; Track active process
              (push (cons proc (list :callback callback :timer timer :stderr-buffer stderr-buffer))
                    ogent-tools--active-processes)
              proc)
	  (error
	   (setq completed t)
	   (ogent-tools--cancel-timer timer)
	   (when proc
             (set-process-sentinel proc #'ignore)
             (when (process-live-p proc) (delete-process proc))
             (ogent-tools--drop-active-process proc))
	   (ogent-tools--kill-buffer-if-live stderr-buffer)
	   (ogent-tools--stream-error 'bash (error-message-string err))
	   (when callback
             (funcall callback 'error (error-message-string err)))
	   nil))))))


;;; Process Management

(defun ogent-tools-cancel-all ()
  "Cancel all active tool processes."
  (interactive)
  (let ((count 0)
        (snapshot (copy-sequence ogent-tools--active-processes)))
    ;; Cancellation callbacks may register new tools or remove old entries.
    (dolist (entry snapshot)
      (let ((proc (car entry))
            (info (cdr entry)))
        (when (process-live-p proc)
          (unless (and (fboundp 'ogent-tool-process-cancel)
                       (ogent-tool-process-cancel proc))
            (kill-process proc))
          (cl-incf count))
        ;; Cancel associated timer if any
        (when-let ((timer (plist-get info :timer)))
          (ogent-tools--cancel-timer timer))
        ;; Kill stderr buffer if any
        (when-let ((buf (plist-get info :stderr-buffer)))
          (ogent-tools--kill-buffer-if-live buf))
        (setq ogent-tools--active-processes
              (delq entry ogent-tools--active-processes))))
    (unless ogent-tools--active-processes
      (when ogent-tools--progress-timer
        (cancel-timer ogent-tools--progress-timer)
        (setq ogent-tools--progress-timer nil))
      (setq ogent-tools--progress-state nil))
    (message "Cancelled %d active tool process(es)" count)))

(defun ogent-tools-active-count ()
  "Return the number of active tool processes."
  (cl-count-if (lambda (entry) (process-live-p (car entry)))
               ogent-tools--active-processes))

;;; Tool: Write File

(defvar ogent-tools--reviewed-state nil
  "Pair (PATH . STATE) for the file currently being applied after review.")

(defun ogent-tools-file-state (path)
  "Return the SHA-256 digest of PATH or `:absent' for a missing file.
Refuse to snapshot a file with unsaved edits in a visiting buffer."
  (dolist (buffer (buffer-list))
    (when-let* ((file (buffer-file-name buffer))
                ((buffer-modified-p buffer))
                ((or (equal path file)
                     (and (equal (file-remote-p path) (file-remote-p file))
                          (file-equal-p path file)))))
      (user-error "Unsaved changes in %s" (buffer-name buffer))))
  (cond
   ((file-regular-p path)
    (with-temp-buffer
      (set-buffer-multibyte nil)
      (insert-file-contents-literally path)
      (secure-hash 'sha256 (current-buffer))))
   ((or (file-exists-p path) (file-symlink-p path))
    (user-error "Expected a regular file at %s" path))
   (t :absent)))

(defun ogent-tools-check-file-state (path expected)
  "Refuse to overwrite PATH unless its state still matches EXPECTED."
  (unless (equal expected (ogent-tools-file-state path))
    (user-error "File changed since review; review %s again" path)))

(defun ogent-tools--write-atomically (path content)
  "Write CONTENT to a sibling of PATH and rename it over the target.
Follow symbolic links.  For remote files, atomicity depends on the
file handler's rename operation."
  (let* ((expected (and (equal path (car ogent-tools--reviewed-state))
                        (cdr ogent-tools--reviewed-state)))
         (target (if (file-symlink-p path) (file-truename path) path))
         (modes (file-modes target)))
    ;; Renaming requires directory access and can bypass file permissions.
    (unless (and (or (not (file-exists-p target)) (file-regular-p target))
                 (file-writable-p target))
      (user-error "Cannot replace file: %s" path))
    (let ((temp (make-temp-file
                 (expand-file-name ".ogent-" (file-name-directory target))
                 nil (file-name-extension path t))))
      (unwind-protect
          (progn
            ;; Never bypass a filename-specific transformation on write.
            (unless (eq (find-file-name-handler path 'write-region)
                        (find-file-name-handler temp 'write-region))
              (user-error "Cannot stage a write with the file handler for %s" path))
            (with-temp-buffer
              (insert content)
              (let ((coding-system-for-write
                     (or coding-system-for-write
                         (cdr (find-operation-coding-system
                               'write-region nil nil path nil 0 nil)))))
                (write-region nil nil temp nil 0)))
            (set-file-modes temp (or modes (logand #o666 (default-file-modes))))
            (when expected
              (ogent-tools-check-file-state path expected))
            (rename-file temp target (not (eq expected :absent)))
            (setq temp nil))
        (when temp (delete-file temp))))))

(defun ogent-tool--write-file (file-path content)
  "Write CONTENT to FILE-PATH, overwriting if exists."
  (unless (and (stringp file-path) (not (string-empty-p file-path)))
    (user-error "Invalid write_file file_path; use a non-empty file path string"))
  (unless (stringp content)
    (user-error "Invalid write_file content; use text or an empty string"))
  (let ((path (ogent-tools--resolve-path file-path)))
    ;; Create parent directories if needed
    (make-directory (file-name-directory path) t)
    (ogent-tools--write-atomically path content)
    (format "Wrote %d characters to %s" (length content) path)))

;;; Tool: Edit File

(defun ogent-tools--boolean (value argument)
  "Return boolean VALUE, accepting JSON sentinels for named ARGUMENT."
  (cond
   ((memq value '(nil :json-false :false false)) nil)
   ((memq value '(t :json-true :true true)) t)
   (t (user-error "%s must be a boolean; use true or false" argument))))

(defun ogent-tools--edit-validate (old-string new-string replace-all)
  "Validate OLD-STRING and NEW-STRING, and normalize REPLACE-ALL."
  (unless (and (stringp old-string) (not (string-empty-p old-string)))
    (user-error "Invalid edit_file old_string; read_file first and copy non-empty exact context"))
  (unless (stringp new-string)
    (user-error "Invalid edit_file new_string; use a string or an empty string to delete text"))
  (ogent-tools--boolean replace-all "edit_file replace_all"))

(defun ogent-tools--edit-count (old-string content replace-all)
  "Return how many times OLD-STRING occurs in CONTENT.
Count overlapping matches unless REPLACE-ALL is non-nil."
  (when (string-empty-p old-string)
    (user-error "Cannot count matches for an empty old_string"))
  (let ((step (if replace-all (length old-string) 1))
        (count 0)
        (start 0))
    (while (setq start (string-search old-string content start))
      (setq count (1+ count)
            start (+ start step)))
    count))

(defun ogent-tools--edit-check-count (count replace-all path)
  "Validate match COUNT for REPLACE-ALL editing PATH before any mutation."
  (when (= count 0)
    (user-error "Old_string not found in file: %s; read_file and copy exact old_string context" path))
  (when (and (> count 1) (not replace-all))
    (user-error "Ambiguous edit_file old_string matches %d occurrences in %s; include unique surrounding context or explicitly set replace_all true"
                count path)))

(defun ogent-tools--edit-coding (coding new-string path)
  "Return the coding system for saving NEW-STRING into PATH, read as CODING.
Keep line endings, byte order marks and legacy encodings as they are."
  (let ((coding (if (eq (coding-system-base coding) 'undecided)
                    ;; Pure ASCII so far, so nothing determined the encoding.
                    (coding-system-change-text-conversion coding 'utf-8)
                  coding)))
    (when (unencodable-char-position 0 (length new-string) coding nil new-string)
      (user-error "Invalid edit_file new_string; %s is encoded as %s, which cannot represent every character in it"
                  path coding))
    coding))

(defun ogent-tool--edit-file (file-path old-string new-string &optional replace-all)
  "Replace OLD-STRING with NEW-STRING in FILE-PATH.
If REPLACE-ALL is non-nil, replace all occurrences.
Preserve the file's encoding and line endings."
  (setq replace-all (ogent-tools--edit-validate old-string new-string replace-all))
  (let* ((case-fold-search nil)
         (path (ogent-tools--resolve-path file-path))
         coding
         (content (with-temp-buffer
                    ;; Terminal escapes such as "ESC ( B" select a character
                    ;; set in ISO 2022, and decoding them would drop them.
                    (let ((inhibit-iso-escape-detection t))
                      (insert-file-contents path))
                    (setq coding last-coding-system-used)
                    (buffer-string)))
         (count (ogent-tools--edit-count old-string content replace-all))
         new-content)
    (ogent-tools--edit-check-count count replace-all path)
    (if replace-all
        (setq new-content (replace-regexp-in-string
                           (regexp-quote old-string) new-string content t t))
      ;; Single replacement
      (if (string-match (regexp-quote old-string) content)
          (setq new-content (replace-match new-string t t content)
                count 1)
        (user-error "Old_string not found in file: %s; read_file before retrying" path)))
    (let ((coding-system-for-write
           (ogent-tools--edit-coding coding new-string path)))
      (ogent-tools--write-atomically path new-content))
    (format "Replaced %d occurrence(s) in %s" count path)))

;;; Default Tool Definitions

(defvar ogent-tools-default-registry
  '((:name read-file
           :aliases ["read" "cat"]
           :example-args (:file_path "README.org" :limit 40)
           :function ogent-tool--read-file
           :result-function ogent-tool-results-read
           :result-args ((:name "column" :type "integer" :optional t
                                :description "Starting column for a continued long line (1-indexed)"))
           :description "Read the contents of a file. Returns lines with line numbers."
           :args ((:name "file_path" :type "string"
                         :description "Absolute path to the file to read")
                  (:name "offset" :type "integer" :optional t
                         :description "Line number to start from (1-indexed)")
                  (:name "limit" :type "integer" :optional t
                         :description "Maximum lines to read"))
           :category "filesystem"
           :effects ((:kind read :target file :scope workspace :risk low)))

    (:name glob
           :aliases ["find" "files"]
           :example-args (:pattern "**/*.el" :limit 20)
           :function ogent-tool--glob
           :result-function ogent-tool-results-glob
           :result-args ((:name "offset" :type "integer" :optional t
                                :description "Zero-based first result index")
                         (:name "limit" :type "integer" :optional t
                                :description "Maximum files per page (1-200)"))
           :description "Find files matching a glob pattern. Returns paths sorted by modification time."
           :args ((:name "pattern" :type "string"
                         :description "Glob pattern like **/*.el or src/**/*.py")
                  (:name "path" :type "string" :optional t
                         :description "Directory to search in (default: project root)"))
           :category "search"
           :effects ((:kind read :target filesystem :scope workspace :risk low)))

    (:name grep
           :aliases ["search"]
           :example-args (:pattern "defun" :glob_filter "*.el" :limit 20)
           :function ogent-tool--grep
           :result-function ogent-tool-process-grep
           :result-async-function ogent-tool-process-grep-async
           :result-args ((:name "offset" :type "integer" :optional t
                                :description "Zero-based first match index")
                         (:name "limit" :type "integer" :optional t
                                :description "Maximum match objects per page (1-200)"))
           :async-function ogent-tool--grep-async
           :async-callback-style :match  ; callback receives (match line), (done count), (error msg)
           :description "Search file contents using regex pattern. Uses ripgrep if available."
           :args ((:name "pattern" :type "string"
                         :description "Regular expression pattern to search for")
                  (:name "path" :type "string" :optional t
                         :description "File or directory to search")
                  (:name "glob_filter" :type "string" :optional t
                         :description "Limit search to files matching pattern (e.g., *.el)")
                  (:name "context_lines" :type "integer" :optional t
                         :description "Lines of context around matches"))
           :category "search"
           :effects ((:kind read :target filesystem :scope workspace :risk low)))

    (:name bash
           :aliases ["shell" "run"]
           :example-args (:command "pwd" :timeout 10)
           :function ogent-tool--bash
           :result-function ogent-tool-process-bash
           :result-async-function ogent-tool-process-bash-async
           :async-function ogent-tool--bash-async
           :async-callback-style :stream  ; callback receives (stdout chunk), (stderr chunk), (done code), (error msg)
           :description "Execute a shell command and return output."
           :args ((:name "command" :type "string"
                         :description "Shell command to execute")
                  (:name "working_directory" :type "string" :optional t
                         :description "Directory to run command in")
                  (:name "timeout" :type "number" :optional t
                         :description "Timeout in seconds"))
           :category "shell"
           :effects ((:kind execute :target shell :scope unrestricted :risk critical)
                     (:kind read :target filesystem :scope unrestricted :risk high)
                     (:kind write :target filesystem :scope unrestricted :risk high)
                     (:kind network :target external :scope command :risk high))
           :confirm t)

    (:name write-file
           :aliases ["write"]
           :example-args (:file_path "notes.txt" :content "Reviewed content\n")
           :function ogent-tool--write-file
           :description "Write content to a file, creating it if it doesn't exist."
           :args ((:name "file_path" :type "string"
                         :description "Absolute path to write to")
                  (:name "content" :type "string"
                         :description "Content to write"))
           :category "filesystem"
           :effects ((:kind write :target file :scope workspace :risk high))
           :confirm t)

    (:name edit-file
           :aliases ["edit"]
           :example-args (:file_path "notes.txt" :old_string "old text" :new_string "new text")
           :function ogent-tool--edit-file
           :description "Replace a string in a file. The old_string must be unique."
           :args ((:name "file_path" :type "string"
                         :description "Absolute path to the file")
                  (:name "old_string" :type "string"
                         :description "Exact string to replace (must be unique in file)")
                  (:name "new_string" :type "string"
                         :description "Replacement string")
                  (:name "replace_all" :type "boolean" :optional t
                         :description "If true, replace all occurrences"))
           :category "filesystem"
           :effects ((:kind read :target file :scope workspace :risk low)
                     (:kind write :target file :scope workspace :risk high))
           :confirm t))
  "Default tool definitions for ogent.
These provide Claude Code-like functionality.")

(defun ogent-tools-install-defaults ()
  "Install default tools into `ogent-tool-registry'.
Does not overwrite existing entries with the same name."
  (dolist (tool ogent-tools-default-registry)
    (let ((name (plist-get tool :name)))
      (unless (seq-find (lambda (spec) (eq (plist-get spec :name) name))
                        ogent-tool-registry)
        (push tool ogent-tool-registry)))))

(provide 'ogent-tools)

;;; ogent-tools.el ends here
