;;; ogent-ui-engine.el --- Conversation engine, errors, and request control -*- lexical-binding: t; -*-

;;; Commentary:
;; The streaming conversation engine for ogent UI: transcript skeleton,
;; request lifecycle and streaming callbacks, status/close handling, and
;; the gptel post-response hook.  Also the error console and the
;; cancel/pause/resume/retry commands that operate over live requests.

;;; Code:

(require 'cl-lib)
(require 'ogent-ui-core)
(require 'ogent-ui-format)
(require 'ogent-ui-toolcalls)
(require 'ogent-context)
(require 'ogent-models)
(require 'ogent-gptel)
(require 'ogent-companion)
(require 'ogent-ledger)
(require 'ogent-provider-fallback)
(require 'ogent-ui-status)
(require 'ogent-ui-errors)

(defvar ogent-zen-mode)
(defvar ogent-tool-request-active-function)
(defvar ogent-tool-execution-start-function)

;; Request build & send lives downstream; resume/retry dispatch back into it.
(declare-function ogent-ui--send-request "ogent-ui-send")

;; Zen presentation hooks (decoupled: declare + fboundp, never required).
(declare-function ogent-zen-refresh "ogent-zen" (&optional begin end))
(declare-function ogent-zen-refresh-at "ogent-zen" (position))
(declare-function ogent-zen-after-insert "ogent-zen" (request-pos))
(declare-function ogent-zen-store-result-title "ogent-zen-core" (request))
(declare-function ogent-zen-preview-edit-from-request
                  "ogent-zen-edit" (context request-pos))

;; Analytics (optional; loaded lazily).
(declare-function ogent-analytics-start-request "ogent-analytics")
(declare-function ogent-analytics-estimate-tokens "ogent-analytics")
(declare-function ogent-analytics-first-token "ogent-analytics")
(declare-function ogent-analytics-record-completion "ogent-analytics")
;; Struct accessors (fileonly: cl-defstruct-generated)
(declare-function ogent-analytics-completion-id "ogent-analytics" t t)
(defvar ogent-analytics--stamp-function)

;; Provider login offer (autoloaded command).
(autoload 'ogent-onboard-login-different-provider "ogent-onboard" nil t)

(defcustom ogent-errors-buffer-name "*ogent-errors*"
  "Buffer used to display ogent request errors."
  :type 'string
  :group 'ogent-mode)

(defvar ogent-ui--error-history nil
  "List of error records, most recent first.
Each record is a plist with :timestamp, :model, :error, :request-id, :context.")

(defvar ogent-ui--error-window nil
  "Window displaying the error buffer, if any.")

(defun ogent-ui--format-node (node)
  "Return a human-readable summary line for NODE."
  (when node
    (format "%s (id: %s)"
            (or (ogent-context-node-title node) "<untitled>")
            (ogent-context-node-id node))))

(defun ogent-ui--format-context (context)
  "Format CONTEXT plist as a readable summary string."
  (let* ((source-ctx (plist-get context :source-context))
         (root (plist-get context :root))
         (ancestors (plist-get context :ancestors))
         (dependencies (plist-get context :dependencies))
         (handles (plist-get context :handles))
         (pinned (plist-get context :pinned))
         (lines nil))
    ;; Pinned context (always include first)
    (when pinned
      (push (format "Pinned (%d item%s):"
                    (length pinned)
                    (if (= (length pinned) 1) "" "s"))
            lines)
      (dolist (item pinned)
        (push (format "  - [%s] %s"
                      (ogent-pinned-item-type item)
                      (ogent-pinned-item-label item))
              lines))
      (push "" lines))
    ;; Source context (for non-Org buffers)
    (when source-ctx
      (push (ogent-context--format-source-context source-ctx) lines)
      (push "" lines))  ; blank line separator
    ;; Org context
    (when root
      (push (format "Root: %s" (ogent-ui--format-node root)) lines))
    (when ancestors
      (push (format "Ancestors: %s"
                    (string-join
                     (mapcar #'ogent-ui--format-node ancestors)
                     " -> ")) lines))
    (when handles
      (push (format "Handles: %s" (string-join handles ", ")) lines))
    (when dependencies
      (push "Dependencies:" lines)
      (dolist (dep dependencies)
        (push (format "  - %s%s"
                      (plist-get dep :handle)
                      (if (plist-get dep :missing-p)
                          " (missing)"
                        (format " -> %s"
                                (ogent-ui--format-node
                                 (plist-get dep :node)))))
              lines)))
    (if lines
        (mapconcat #'identity (nreverse lines) "\n")
      "(no context)")))

(defun ogent-ui--backend-label (backend)
  "Return a string label describing BACKEND."
  (cond
   ((symbolp backend) (symbol-name backend))
   ((and (consp backend) (symbolp (car backend))) (symbol-name (car backend)))
   (t "backend")))

(defun ogent-ui--next-request-id ()
  "Return a fresh request identifier."
  (setq ogent-ui--request-seq (1+ ogent-ui--request-seq))
  (format "ogent-request-%d" ogent-ui--request-seq))

(defun ogent-ui--encode-prompt-property (prompt)
  "Encode PROMPT for storage in a single-line Org property.
Backslashes are doubled, then newlines become literal backslash-n, so
`ogent-ui--decode-prompt-property' can reverse the encoding exactly."
  (replace-regexp-in-string
   "\n" "\\\\n"
   (replace-regexp-in-string "\\\\" "\\\\\\\\" prompt)))

(defun ogent-ui--decode-prompt-property (value)
  "Decode VALUE produced by `ogent-ui--encode-prompt-property'."
  (replace-regexp-in-string
   "\\\\[n\\\\]"
   (lambda (match)
     (if (string= match "\\n") "\n" "\\"))
   value t t))

(defun ogent-ui--next-heading-at-or-above (level bound)
  "Return the next heading position at or above LEVEL before BOUND."
  (save-excursion
    (when (re-search-forward (format "^\\*\\{1,%d\\} " level) bound t)
      (match-beginning 0))))

(defun ogent-ui--history-response-done-p (model header)
  "Check the Response at point for MODEL against its request HEADER.
Prefer per-member outcomes over the aggregate fan-out status.
Accept legacy transcripts without status metadata."
  (let ((status (org-entry-get nil "OGENT_STATUS")))
    (and (or (null status) (equal status "done"))
         (cond
          ((null header) t)
          ((string-match " :members \\([^ \n]+\\)" header)
           (member (concat model "=done") (split-string (match-string 1 header) ",")))
          ((string-match " :status \\([^ \n]+\\)" header)
           (equal (match-string 1 header) "done"))
          (t t)))))

(defun ogent-ui--history-answer (level end)
  "Return the answer under the LEVEL heading at point before END.
Skip Org metadata and legacy error or cancellation reports."
  (save-excursion
    (org-end-of-meta-data)
    (when (< (point) end)
      (let* ((limit (or (ogent-ui--next-heading-at-or-above level end) end))
             (body (string-trim (buffer-substring-no-properties (point) limit))))
        (unless (or (string-empty-p body)
                    (string-match-p
                     "^#\\+begin_quote ogent-\\(?:error\\|cancelled\\)$" body))
          body)))))

(defun ogent-ui--response-body-in-region (start end model-id)
  "Return a completed, unarchived Response body between START and END.
Prefer MODEL-ID, falling back to the first eligible answer."
  (save-excursion
    (goto-char start)
    (let ((header (save-excursion
                    ;; Only inspect the prompt block before the first child.
                    (when (and (zerop (forward-line 1)) (< (point) end)
                               (re-search-forward
                                "^\\(?:\\*+ \\|\\(#\\+begin_src text .*\\)\\)" end t))
                      (match-string-no-properties 1))))
          preferred first)
      (while (and (not preferred)
                  (re-search-forward "^\\(\\*+\\) Response (\\([^)]*\\))" end t))
        (when-let* ((level (length (match-string 1)))
                    (model (match-string-no-properties 2))
                    ((not (org-in-archived-heading-p)))
                    ((ogent-ui--history-response-done-p model header))
                    (body (ogent-ui--history-answer level end)))
          (unless first (setq first body))
          (when (equal model model-id)
            (setq preferred body))))
      (or preferred first))))

(defun ogent-ui--conversation-history (buffer bound-pos model-id)
  "Collect completed exchanges in BUFFER strictly before BOUND-POS.
Return a flat list (user-1 response-1 user-2 response-2 ...) suitable
as the leading turns of a `gptel-request' conversation PROMPT.  The
user turn comes from the request headline's OGENT_PROMPT property when
present, falling back to the headline summary for transcripts written
before the property existed.  When a request has several Response
children (multi-model fan-out), prefer the one matching MODEL-ID.
Skip archived, unfinished, failed and empty answers."
  (with-current-buffer buffer
    (save-excursion
      (save-match-data
        (save-restriction
          (widen)
          (let ((bound (ogent-ui--position-value bound-pos))
                (history nil))
            (goto-char (point-min))
            (while (re-search-forward "^\\(\\*+\\) Request: \\(.*\\)$" bound t)
              (let* ((request-level (length (match-string 1)))
                     (summary (string-trim (match-string-no-properties 2)))
                     (request-pos (match-beginning 0))
                     (request-end (or (save-excursion
                                        (ogent-ui--next-heading-at-or-above
                                         request-level bound))
                                      (or bound (point-max))))
                     (stored (org-entry-get request-pos "OGENT_PROMPT"))
                     (user-turn (if (and stored (not (string-empty-p stored)))
                                    (ogent-ui--decode-prompt-property stored)
                                  summary))
                     (response (ogent-ui--response-body-in-region
                                request-pos request-end model-id)))
                (when (and response (not (string-empty-p user-turn)))
                  (push user-turn history)
                  (push response history))
                (goto-char request-end)))
            (nreverse history)))))))

(defun ogent-ui--compact-history (history budget)
  "Drop oldest exchange pairs from HISTORY until it fits BUDGET tokens.
HISTORY is a flat (user response ...) list; pairs are evicted together
so the user/assistant alternation is preserved.  Token counts use
`ogent-analytics-estimate-tokens'.  Return the possibly empty
compacted list."
  (require 'ogent-analytics)
  (let ((total (apply #'+ (mapcar #'ogent-analytics-estimate-tokens history))))
    (while (and history (> total budget))
      (setq total (- total
                     (ogent-analytics-estimate-tokens (car history))
                     (ogent-analytics-estimate-tokens (cadr history))))
      (setq history (cddr history)))
    history))

(defun ogent-ui--stars (level)
  "Return an Org headline prefix for LEVEL."
  (make-string (max 1 level) ?*))

(defun ogent-ui--request-heading-level ()
  "Return the Org level to use for a new Request headline."
  (if ogent-session-buffer-p
      2
    (save-excursion
      (condition-case nil
          (progn
            (org-back-to-heading t)
            (1+ (or (org-current-level) 0)))
        (error 1)))))

(defun ogent-ui--prepare-request-insertion ()
  "Move point to the insertion position for a new Request headline."
  (if ogent-session-buffer-p
      (progn
        (goto-char (point-max))
        (unless (bolp) (insert "\n")))
    (condition-case nil
        (progn
          (org-back-to-heading t)
          (org-end-of-subtree t t)
          (unless (bolp) (insert "\n")))
      (error
       (goto-char (point-max))
       (unless (bolp) (insert "\n"))))))

(defun ogent-ui--maybe-refresh-zen (&optional request)
  "Refresh Zen overlays when `ogent-zen-mode' is active.
With REQUEST, refresh only that request's transcript region instead of
rescanning the whole buffer."
  (when (and (bound-and-true-p ogent-zen-mode)
             (fboundp 'ogent-zen-refresh))
    (let ((pos (and request
                    (fboundp 'ogent-zen-refresh-at)
                    (let ((marker (ogent-ui-request-request-heading-pos
                                   request)))
                      (and (markerp marker)
                           (eq (marker-buffer marker) (current-buffer))
                           (marker-position marker))))))
      (if pos
          (ogent-zen-refresh-at pos)
        (ogent-zen-refresh)))))

(defun ogent-ui--create-response-block (prompt context model)
  "Insert a nested headline structure for a request with MODEL.
Creates a Request child under the current Org heading containing the
PROMPT/CONTEXT src block and a nested Response sub-headline where
streamed content goes.  This mimics Claude Code's conversation structure
using `org-mode' idioms.
The raw PROMPT is persisted in an OGENT_PROMPT property at the request
headline so later requests can replay the exchange as history (see
`ogent-ui--conversation-history').
Returns a plist containing a streaming marker and block-start marker."
  (let* ((request-level (ogent-ui--request-heading-level))
         (response-level (1+ request-level))
         (request-stars (ogent-ui--stars request-level))
         (response-stars (ogent-ui--stars response-level))
         (id (ogent-ui--next-request-id))
         (model-id (plist-get model :id))
         (backend (plist-get model :backend))
         (payload (ogent-ui--render-prompt prompt context))
         (prompt-summary (ogent-ui--prompt-headline-summary prompt))
         request-heading-pos
         block-start
         response-heading-pos)
    (ogent-ui--prepare-request-insertion)
    (setq request-heading-pos (point-marker))
    (insert (format "%s Request: %s\n" request-stars prompt-summary))
    ;; Persist the raw prompt for later history replay.  Inserted as
    ;; literal drawer text (not `org-entry-put') so the positions and
    ;; markers captured below stay exact.
    (insert ":PROPERTIES:\n"
            (format ":OGENT_PROMPT: %s\n"
                    (ogent-ui--encode-prompt-property
                     (substring-no-properties prompt))))
    ;; Tag fan-out members with their group id so later tooling can
    ;; find every sibling response of the same fan-out run.
    (when-let* ((group (plist-get context :fanout-group)))
      (insert (format ":OGENT_FANOUT_GROUP: %s\n" group)))
    (when (plist-get context :zen-run)
      (let ((selection (plist-get context :zen-selection))
            (scope-kind (plist-get context :zen-scope-kind))
            (instruction (plist-get context :zen-scope-instruction))
            (edit-p (plist-get context :zen-edit)))
        (insert ":OGENT_STYLE: zen\n"
                (format ":OGENT_KIND: %s\n" (if edit-p "edit" "request"))
                (format ":OGENT_PATH: %s\n"
                        (or (plist-get context :zen-path) "")))
        (when scope-kind
          (insert (format ":OGENT_SCOPE_KIND: %s\n" scope-kind)))
        (when instruction
          (insert (format ":OGENT_INSTRUCTION: %s\n"
                          (ogent-ui--encode-prompt-property
                           (substring-no-properties instruction)))))
        (when edit-p
          (insert ":OGENT_EDIT_STATUS: waiting\n"))
        (when selection
          (when-let* ((begin (plist-get selection :begin)))
            (insert (format ":OGENT_TARGET_BEGIN: %s\n" begin)))
          (when-let* ((end (plist-get selection :end)))
            (insert (format ":OGENT_TARGET_END: %s\n" end)))
          (when-let* ((length (plist-get selection :length)))
            (insert (format ":OGENT_TARGET_LENGTH: %s\n" length)))
          (when-let* ((sha256 (plist-get selection :sha256)))
            (insert (format ":OGENT_TARGET_SHA256: %s\n" sha256))))
        (when-let* ((workspace-root (plist-get context :workspace-root)))
          (insert (format ":OGENT_WORKSPACE: %s\n"
                          (file-name-nondirectory
                           (directory-file-name workspace-root)))
                  (format ":OGENT_WORKSPACE_ROOT: %s\n" workspace-root))
          (when-let* ((workspace-target (plist-get context :workspace-target)))
            (insert (format ":OGENT_WORKSPACE_TARGET: %s\n"
                            workspace-target)))
          (when-let* ((workspace-source (plist-get context :workspace-source)))
            (insert (format ":OGENT_WORKSPACE_SOURCE: %s\n"
                            workspace-source)))
          (when (plist-get context :workspace-tool-intent)
            (insert ":OGENT_TOOLS: true\n")))))
    (insert ":END:\n")
    ;; Insert the prompt/context src block under the request headline
    (setq block-start (point-marker))
    (insert (format "#+begin_src text :model %s%s :status waiting\n"
                    model-id
                    (if backend
                        (format " :backend %s" (ogent-ui--backend-label backend))
                      "")))
    (insert (org-escape-code-in-string payload))
    (insert "\n")
    (insert "#+end_src\n\n")
    ;; Fold the context src block immediately.
    (ogent-ui--hide-src-block-at block-start)
    ;; Include model name for multi-model fan-out disambiguation.
    (setq response-heading-pos (copy-marker (point)))
    (insert (propertize (format "%s Response (%s)" response-stars model-id)
                        'ogent-request-id id)
            "\n")
    (let ((marker (copy-marker (point))))
      ;; Keep the next sibling headline on its own line even when the final
      ;; streamed chunk has no trailing newline.
      (insert "\n")
      ;; Follow the text they mark when something is inserted right before
      ;; it, such as a sibling request or a LOGBOOK drawer.
      (dolist (anchor (list request-heading-pos block-start
                            response-heading-pos))
        (set-marker-insertion-type anchor t))
      (if (and (plist-get context :zen-run)
               (bound-and-true-p ogent-zen-mode)
               (fboundp 'ogent-zen-after-insert))
          (ogent-zen-after-insert request-heading-pos)
        (ogent-ui--maybe-refresh-zen))
      (list :id id :marker marker
            :block-start block-start
            :response-pos response-heading-pos
            :request-heading-pos request-heading-pos
            :response-heading-level response-level))))

(defun ogent-ui--request-block (request)
  "Return REQUEST's request block plist for fan-out member reuse.
The plist mirrors the block-level entries of what
`ogent-ui--create-response-block' returns and can be passed as the
BLOCK argument of `ogent-ui-prepare-response-block' so another
fan-out member attaches its Response sibling headline to REQUEST's
existing Request block.  Return nil when REQUEST lacks the needed
block positions."
  (let ((block-start (ogent-ui-request-block-start request))
        (heading-pos (ogent-ui-request-request-heading-pos request))
        (response-level (ogent-ui-request-response-heading-level request)))
    (when (and block-start heading-pos response-level)
      (list :block-start block-start
            :request-heading-pos heading-pos
            :response-heading-level response-level))))

(defun ogent-ui--append-response-headline (block model)
  "Append a Response sibling headline for MODEL to an existing BLOCK.
BLOCK is a request block plist (see `ogent-ui--request-block').  The
headline is inserted at the end of the Request subtree, after every
Response sibling already present, so fan-out members stream side by
side under one shared Request block.  Return a plist shaped like
`ogent-ui--create-response-block' with the new member's own streaming
marker and Response heading position."
  (let* ((request-heading-pos (plist-get block :request-heading-pos))
         (response-level (plist-get block :response-heading-level))
         (response-stars (ogent-ui--stars response-level))
         (id (ogent-ui--next-request-id))
         (model-id (plist-get model :id))
         response-heading-pos)
    (goto-char request-heading-pos)
    (org-end-of-subtree t t)
    (unless (bolp) (insert "\n"))
    (setq response-heading-pos (copy-marker (point)))
    (insert (propertize (format "%s Response (%s)" response-stars model-id)
                        'ogent-request-id id)
            "\n")
    (let ((marker (copy-marker (point))))
      ;; Keep the next sibling headline on its own line even when the
      ;; final streamed chunk has no trailing newline.
      (insert "\n")
      (set-marker-insertion-type response-heading-pos t)
      (ogent-ui--maybe-refresh-zen)
      (list :id id :marker marker
            :block-start (plist-get block :block-start)
            :response-pos response-heading-pos
            :request-heading-pos request-heading-pos
            :response-heading-level response-level))))

(defcustom ogent-ui-request-timeout 180
  "Seconds of inactivity before an in-flight request is force-closed.
The watchdog is re-armed on every streamed chunk, tool event, and status
change, so only a genuine stall trips it.  When it fires the request is
aborted and its transcript is marked as timed out, so a dropped or hung
backend never leaves a subtree stuck in a running state.  Set to nil (or
a non-positive number) to disable the watchdog entirely.  A
:request-timeout property on a model's `ogent-model-registry' entry
overrides this default for that model's requests."
  :type '(choice (const :tag "Disabled" nil) (number :tag "Seconds"))
  :group 'ogent-mode)

(defun ogent-ui--request-timeout (request)
  "Return the effective inactivity timeout in seconds for REQUEST.
A :request-timeout property on REQUEST's model plist overrides
`ogent-ui-request-timeout'; models without the property keep the
global default."
  (let ((model (ogent-ui-request-model request)))
    (if (plist-member model :request-timeout)
        (plist-get model :request-timeout)
      ogent-ui-request-timeout)))

(defun ogent-ui--cancel-watchdog (request)
  "Cancel REQUEST's inactivity watchdog timer, if any."
  (when-let* ((timer (ogent-ui-request-watchdog request)))
    (cancel-timer timer)
    (setf (ogent-ui-request-watchdog request) nil)))

(defun ogent-ui--cancel-transport (request)
  "Stop REQUEST's transport before permitting any recovery dispatch.
Remove the request from callback lookup during abort to prevent reentrant
terminal callbacks.  An abort failure propagates instead of scheduling a
retry while a previous transport may still be alive."
  (let* ((id (ogent-ui-request-id request))
         (registered (eq request (gethash id ogent-ui--request-table))))
    (remhash id ogent-ui--request-table)
    (unwind-protect
        (ogent-gptel-cancel (ogent-ui-request-gptel-handle request)
                            (ogent-ui-request-buffer request))
      (when registered (puthash id request ogent-ui--request-table)))))

(defun ogent-ui--watchdog-timeout (request-id)
  "Force-close the request identified by REQUEST-ID after a stall.
REQUEST-ID is looked up fresh in `ogent-ui--request-table' so a request
that already finished (or was removed) is left untouched.  A still-active
request has its gptel call aborted and is closed with a timeout error so
its transcript leaves the running state."
  (when-let* ((request (gethash request-id ogent-ui--request-table)))
    (setf (ogent-ui-request-watchdog request) nil)
    (unless (or (ogent-ui-request-closed request)
                (memq (ogent-ui-request-status request)
                      '(done error aborted paused)))
      (let ((buffer (ogent-ui-request-buffer request)))
        ;; Suppress abort callbacks until cleanup has completed.  Only the
        ;; timeout outcome may schedule recovery.
        (condition-case err
            (ogent-ui--cancel-transport request)
          (error
           (setf (ogent-ui-request-context request)
                 (plist-put (copy-sequence (ogent-ui-request-context request))
                            :transport-cleanup-error (error-message-string err)))))
        (if (buffer-live-p buffer)
            (ogent-ui--close-response
             request
             (if-let* ((failure (plist-get (ogent-ui-request-context request)
                                           :transport-cleanup-error)))
                 (format "Transport cleanup failed: %s. Recovery is blocked until cleanup succeeds"
                         failure)
               (format "Request timed out after %ss of inactivity"
                       (ogent-ui--request-timeout request)))
             'error)
          (ogent-ui--finalize-request request 'aborted "Transcript killed" 'killed))))))

(defun ogent-ui--start-watchdog (request)
  "Arm (or re-arm) REQUEST's inactivity watchdog.
Cancels any pending timer first, then schedules a fresh one unless
REQUEST's effective timeout (see `ogent-ui--request-timeout') is
disabled or REQUEST is already closed."
  (ogent-ui--cancel-watchdog request)
  (let ((timeout (ogent-ui--request-timeout request)))
    (when (and (numberp timeout)
               (> timeout 0)
               (not (ogent-ui-request-closed request)))
      (setf (ogent-ui-request-watchdog request)
            (run-with-timer timeout nil
                            #'ogent-ui--watchdog-timeout
                            (ogent-ui-request-id request))))))

(defvar ogent-ui--fallback-state nil
  "Provider fallback state to record on the next registered request.
Bound around a fallback re-dispatch so the re-issued request stores
the accumulated :attempt and :tried counters under the
:provider-fallback key of its context plist, letting a subsequent
failure re-enter `ogent-provider-handle-error' with that state.")

;;; Fan-out group lifecycle
;;
;; `ogent-fanout' (ogent-ui-send.el) registers the full expected member
;; set up front via `ogent-ui-fanout-begin-group', so a member that
;; finishes synchronously during dispatch can never make a half-built
;; group look complete.  Member entries double as the RESULTS elements
;; handed to `ogent-fanout-group-done-hook'.

(defvar ogent-ui--fanout-groups (make-hash-table :test #'equal)
  "Live fan-out group state keyed by group id.
Each value is a list of member entries (MODEL-ID STATUS . MARKER):
STATUS is a chip symbol (`streaming', `done', `failed', `aborted')
and MARKER is the member's response marker once it registers.  The
entry is created by `ogent-ui-fanout-begin-group' and removed when
the group finishes (see `ogent-ui--fanout-maybe-finish').")

(defcustom ogent-fanout-group-done-hook nil
  "Hook run when the last member of a fan-out group finishes.
Called with two arguments, GROUP-ID and RESULTS, once every member
has reached a terminal state (done, failed, and aborted all count).
RESULTS is a list of (MODEL-ID STATUS . RESPONSE-MARKER) entries in
dispatch order; RESPONSE-MARKER is nil for a member that never
dispatched (see `ogent-ui-fanout-settle-group').  The hook never
runs for a group in which no member dispatched at all.  Hook errors
are demoted to messages so a user hook can never wedge group
bookkeeping."
  :type 'hook
  :group 'ogent-mode)

(defun ogent-ui-fanout-begin-group (group model-ids)
  "Register fan-out GROUP with expected members MODEL-IDS.
Must be called before the members dispatch so
`ogent-fanout-group-done-hook' cannot fire until every expected
member reaches a terminal state.  The caller owes a matching
`ogent-ui-fanout-settle-group' after the dispatch attempt, whatever
its outcome, so an aborted dispatch cannot leak the entry."
  (puthash group
           (mapcar (lambda (id) (cons id (cons 'streaming nil))) model-ids)
           ogent-ui--fanout-groups))

(defun ogent-ui-fanout-settle-group (group)
  "Settle GROUP's members after its dispatch attempt.
Members without a response marker (see `ogent-ui--fanout-attach')
never bound to a live request: the dispatch was canceled or died
before reaching them.  When no member dispatched, drop GROUP so
`ogent-fanout-group-done-hook' never fires for it.  Otherwise mark
each undispatched member terminal `failed' and finish the group when
that settles its last outstanding member.  A no-op for fully
dispatched or already finished groups."
  (when-let* ((members (gethash group ogent-ui--fanout-groups)))
    (if (seq-every-p (lambda (entry) (null (cddr entry))) members)
        (remhash group ogent-ui--fanout-groups)
      (let (settled)
        (dolist (entry members)
          (unless (cddr entry)
            (setcar (cdr entry) 'failed)
            (setq settled t)))
        (when settled
          (ogent-ui--fanout-maybe-finish-group group))))))

(defun ogent-ui--fanout-member-entry (request)
  "Return REQUEST's member entry in its fan-out group, or nil."
  (when-let* ((group (plist-get (ogent-ui-request-context request)
                                :fanout-group))
              (members (gethash group ogent-ui--fanout-groups)))
    (assoc (plist-get (ogent-ui-request-model request) :id) members)))

(defun ogent-ui--fanout-attach (request)
  "Bind REQUEST's response marker into its fan-out member entry."
  (when-let* ((entry (ogent-ui--fanout-member-entry request)))
    (setcdr (cdr entry) (ogent-ui-request-marker request))))

(defun ogent-ui--fanout-chip-status (status)
  "Return the fan-out chip symbol for request STATUS."
  (pcase status
    ('done 'done)
    ('error 'failed)
    ('aborted 'aborted)
    (_ 'streaming)))

(defun ogent-ui--fanout-note-status (request status)
  "Record STATUS on REQUEST's fan-out member entry, when it has one."
  (when-let* ((entry (ogent-ui--fanout-member-entry request)))
    (setcar (cdr entry) (ogent-ui--fanout-chip-status status))))

(defun ogent-ui--fanout-group-status (members)
  "Return the aggregate status symbol for fan-out MEMBERS.
`streaming' while any member is live; then `error' if any member
failed, `aborted' if any was aborted, and `done' otherwise."
  (let ((statuses (mapcar #'cadr members)))
    (cond
     ((seq-some (lambda (s) (not (memq s '(done failed aborted)))) statuses)
      'streaming)
     ((memq 'failed statuses) 'error)
     ((memq 'aborted statuses) 'aborted)
     (t 'done))))

(defun ogent-ui--fanout-chips (members)
  "Return the per-member chip string for fan-out MEMBERS.
One MODEL-ID=STATUS chip per member, comma separated, in dispatch
order."
  (mapconcat (lambda (entry) (format "%s=%s" (car entry) (cadr entry)))
             members ","))

(defun ogent-ui--fanout-maybe-finish-group (group)
  "Fire `ogent-fanout-group-done-hook' when GROUP is finished.
When every member of GROUP has reached a terminal chip status, drop
the group from `ogent-ui--fanout-groups' and run the hook with the
group id and the member RESULTS.  The group entry is removed before
the hook runs, so the hook fires exactly once per group and a
throwing hook (demoted to a message) can never block the
bookkeeping."
  (when-let* ((members (gethash group ogent-ui--fanout-groups)))
    (when (seq-every-p (lambda (entry)
                         (memq (cadr entry) '(done failed aborted)))
                       members)
      (remhash group ogent-ui--fanout-groups)
      (let ((results (mapcar (lambda (entry)
                               (cons (car entry)
                                     (cons (cadr entry) (cddr entry))))
                             members)))
        (condition-case err
            (run-hook-with-args 'ogent-fanout-group-done-hook group results)
          (error
           (message "ogent-fanout-group-done-hook error: %s"
                    (error-message-string err))))))))

(defun ogent-ui--fanout-maybe-finish (request)
  "Finish REQUEST's fan-out group when it was the last member out.
See `ogent-ui--fanout-maybe-finish-group'."
  (when-let* ((group (plist-get (ogent-ui-request-context request)
                                :fanout-group)))
    (ogent-ui--fanout-maybe-finish-group group)))

(defvar-local ogent-ui--pending-retries nil
  "Associate pending provider retry timers with their original requests.")

(put 'ogent-ui--pending-retries 'permanent-local t)
(put 'ogent-ui--on-buffer-kill 'permanent-local-hook t)

(defun ogent-ui--on-buffer-kill ()
  "Cancel pending retries and settle requests owned by this buffer."
  (dolist (entry ogent-ui--pending-retries)
    (cancel-timer (cdr entry))
    (with-demoted-errors "ogent: fallback cleanup failed: %S"
      (run-hook-with-args 'ogent-ui-fallback-abandoned-hook
                          (ogent-ui-request-context (car entry)))))
  (setq-local ogent-ui--pending-retries nil)
  (dolist (request (ogent-ui-active-requests))
    (when (eq (ogent-ui-request-buffer request) (current-buffer))
      (unless (eq (ogent-ui-request-status request) 'paused)
        (with-demoted-errors "ogent: transport cleanup failed: %S"
          (ogent-ui--cancel-transport request)))
      (with-demoted-errors "ogent: completion failed: %S"
        (ogent-ui--finalize-request request 'aborted "Transcript killed" 'killed)))))

(defun ogent-ui-register-request (request)
  "Register REQUEST in the active request table."
  (setf (ogent-ui-request-start-time request) (current-time))
  (setf (ogent-ui-request-status request) 'wait)
  ;; A provider-fallback re-dispatch threads its accumulated retry
  ;; state into the fresh request so the next failure re-enters
  ;; `ogent-provider-handle-error' with :attempt/:tried intact.
  (when ogent-ui--fallback-state
    (setf (ogent-ui-request-context request)
          (plist-put (copy-sequence (ogent-ui-request-context request))
                     :provider-fallback ogent-ui--fallback-state)))
  (puthash (ogent-ui-request-id request) request ogent-ui--request-table)
  ;; A fan-out member binds its response marker into its group entry.
  (ogent-ui--fanout-attach request)
  (condition-case err
      (ogent-ledger-record-request-start request)
    (error
     (display-warning 'ogent
                      (format "Failed to record request start: %s"
                              (error-message-string err)))))
  (when (fboundp 'ogent-analytics-start-request)
    (ogent-analytics-start-request))
  ;; Create margin indicator
  (when (fboundp 'ogent-status-set-request)
    (ogent-status-set-request request))
  ;; Enable auto-scroll for new requests if configured
  (with-current-buffer (ogent-ui-request-buffer request)
    (add-hook 'kill-buffer-hook #'ogent-ui--on-buffer-kill nil t)
    (setq-local ogent--auto-scroll-enabled ogent-auto-scroll)
    ;; Add post-command hook to detect when user scrolls to bottom
    (add-hook 'post-command-hook #'ogent-ui--auto-scroll-post-command nil t))
  ;; Arm the inactivity watchdog so a hung backend cannot leave this
  ;; request stuck in a running state forever.
  (ogent-ui--start-watchdog request)
  request)

(defun ogent-ui-prepare-response-block (prompt context model &optional block)
  "Create and register an `ogent-ui-request' for streaming.
This is the default `ogent-response-function'.
PROMPT, CONTEXT, and MODEL are forwarded to
`ogent-ui--create-response-block'.  With BLOCK, an existing request
block plist (see `ogent-ui--request-block'), reuse that Request block
and only append a Response sibling headline for MODEL, so fan-out
members share a single Request block."
  (let* ((block (if block
                    (ogent-ui--append-response-headline block model)
                  (ogent-ui--create-response-block prompt context model)))
         (request (make-ogent-ui-request
                   :id (plist-get block :id)
                   :model model
                   :context context
                   :prompt prompt
                   :buffer (current-buffer)
                   :marker (plist-get block :marker)
                   :block-start (plist-get block :block-start)
                   :response-pos (plist-get block :response-pos)
                   :request-heading-pos (plist-get block :request-heading-pos)
                   :response-heading-level
                   (plist-get block :response-heading-level))))
    (ogent-ui-register-request request)))

(defun ogent-ui--response-body-text (request)
  "Return the streamed response body for REQUEST as a string, or nil.
Reads the buffer text between REQUEST's Response heading and its end
marker, excluding the heading line itself."
  (when-let* ((buffer (ogent-ui-request-buffer request))
              (start (ogent-ui-request-response-pos request))
              (end (ogent-ui-request-marker request)))
    (when (and (buffer-live-p buffer) (markerp end) (marker-position end))
      (with-current-buffer buffer
        (org-with-wide-buffer
         (goto-char start)
         (forward-line 1)             ; skip the Response heading
         (let ((body-start (point))
               (body-end (marker-position end)))
           (when (< body-start body-end)
             (string-trim
              (buffer-substring-no-properties body-start body-end)))))))))

(defun ogent-ui--response-range-owned-p (start end id)
  "Return non-nil if heading START owns the response through END for ID.
Org can rewrite the leading stars, leaving the ID on the heading text.
Only another marked heading bounds a response, regardless of outline level."
  (goto-char start)
  (beginning-of-line)
  (let ((tag (text-property-not-all (point) (line-end-position)
                                    'ogent-request-id nil)))
    (and tag (org-at-heading-p)
         (equal (get-text-property tag 'ogent-request-id) id)
         (> end (line-end-position))
         (progn
           (forward-line 1)
           ;; Include a sibling even when END is exactly at its first star.
           (let ((limit (save-excursion (goto-char end) (line-end-position))))
             (cl-loop for pos = (and (< (point) limit)
                                     (text-property-not-all
                                      (point) limit 'ogent-request-id nil))
                      while pos
                      do (goto-char pos) (beginning-of-line)
                      never (and (org-at-heading-p)
                                 (not (equal (get-text-property pos 'ogent-request-id)
                                             id)))
                      do (forward-line 1)))))))

(defun ogent-ui--response-owned-p (request)
  "Return non-nil if REQUEST still owns its response marker.
Keep standalone markers for custom renderers without an Org heading."
  (let ((buffer (ogent-ui-request-buffer request))
        (start (ogent-ui-request-response-pos request))
        (end (ogent-ui-request-marker request)))
    (and (buffer-live-p buffer) (markerp end) (eq (marker-buffer end) buffer)
         (or (null start)
             (and (markerp start) (eq (marker-buffer start) buffer)
                  (with-current-buffer buffer
                    (org-with-wide-buffer
                     (ogent-ui--response-range-owned-p
                      start end (ogent-ui-request-id request)))))))))

(defun ogent-ui--ensure-response-owned (request)
  "Return non-nil for an owned response, otherwise abort REQUEST once."
  (unless (ogent-ui-request-closed request)
    (if (ogent-ui--response-owned-p request)
        t
      (ogent-ui--close-response request "Response heading lost" 'aborted)
      (with-demoted-errors "ogent: transport cleanup failed: %S"
        (ogent-ui--cancel-transport request))
      nil)))

(defun ogent-ui--append-response (request chunk)
  "Append CHUNK to REQUEST's response block.
If `ogent-auto-scroll' is enabled and the user hasn't scrolled away,
automatically scroll the window to show new content.

Org headings in the response are shifted to nest under the Response
heading (see `ogent-shift-response-headings')."
  (when (and (stringp chunk) (> (length chunk) 0))
    ;; First streamed chunk marks time-to-first-token for analytics
    ;; (self-guards; no-op after the first call or when analytics is off).
    (when (fboundp 'ogent-analytics-first-token)
      (ogent-analytics-first-token))
    (let ((marker (ogent-ui-request-marker request)))
      (when (ogent-ui--ensure-response-owned request)
        (with-current-buffer (ogent-ui-request-buffer request)
          (let ((following-windows
                 (when (and ogent-auto-scroll
                            ogent--auto-scroll-enabled)
                   (ogent-ui--windows-following-position
                    (current-buffer)
                    marker))))
            ;; The user may have narrowed to another part of the buffer.
            (org-with-wide-buffer
             (goto-char marker)
             (ogent-ui--insert-streamed-text
              chunk (ogent-ui-request-response-heading-level request))
             (set-marker marker (point)))
            (cond
             (following-windows
              (dolist (window following-windows)
                (ogent-ui--scroll-window-to-position window marker)))
             ((and ogent-auto-scroll
                   ogent--auto-scroll-enabled
                   (get-buffer-window-list (current-buffer) nil t))
              (setq ogent--auto-scroll-enabled nil)))))))))

(defun ogent-ui--insert-error-block (request message &optional cancelled)
  "Insert an error block for REQUEST containing MESSAGE.
When CANCELLED is non-nil, record a deliberate stop without surfacing a failure."
  (let ((marker (ogent-ui-request-marker request)))
    (when (ogent-ui--response-owned-p request)
      (with-current-buffer (ogent-ui-request-buffer request)
        (org-with-wide-buffer
         (goto-char marker)
         (insert (format "\n#+begin_quote %s\n%s\n#+end_quote\n"
                         (if cancelled "ogent-cancelled" "ogent-error")
                         (org-escape-code-in-string (format "%s" message))))
         (set-marker marker (point))))))
  ;; Surface error prominently
  (unless cancelled (ogent-ui--surface-error request message)))

(defun ogent-ui--without-fallback-status (context)
  "Return CONTEXT without the previous attempt's recovery label."
  (if (plist-get context :fallback-status)
      (plist-put (copy-sequence context) :fallback-status nil)
    context))

(defun ogent-ui--record-status (request new-status)
  "Set REQUEST to NEW-STATUS without editing its transcript."
  (setf (ogent-ui-request-status request) new-status)
  (ogent-ui--fanout-note-status request new-status)
  (when (eq new-status 'done)
    (setf (ogent-ui-request-context request)
          (ogent-ui--without-fallback-status (ogent-ui-request-context request))))
  (when (memq new-status '(done error aborted))
    (setf (ogent-ui-request-end-time request) (current-time)))
  (when (memq new-status '(done error aborted paused))
    (ogent-ui--cancel-watchdog request)))

(defun ogent-ui--update-status (request new-status)
  "Update REQUEST status to NEW-STATUS and refresh block metadata."
  (ogent-ui--record-status request new-status)
  (ogent-ui--update-block-header request)
  ;; Update margin indicator
  (when (fboundp 'ogent-status-update-indicator)
    (ogent-status-update-indicator request new-status))
  (when-let* ((buffer (ogent-ui-request-buffer request)))
    (when (buffer-live-p buffer)
      (with-current-buffer buffer
        (ogent-ui--maybe-refresh-zen request)))))

(defun ogent-ui--format-latency (request)
  "Return a formatted latency string for REQUEST, or nil if incomplete."
  (when-let* ((start (ogent-ui-request-start-time request))
              (end (ogent-ui-request-end-time request)))
    (format "%.1fs" (float-time (time-subtract end start)))))

(defun ogent-ui--update-block-header (request)
  "Update the src block header with current status and timing for REQUEST.
A :fallback-status string in REQUEST's context (see
`ogent-ui--set-fallback-status') replaces the status keyword so
provider recovery state stays visible in the transcript.  A fan-out
member whose group has several members renders one chip per member
\(see `ogent-ui--fanout-chips') after the aggregate group status; a
single-member group keeps the plain request header shape."
  (let ((block-start (ogent-ui-request-block-start request))
        (model (ogent-ui-request-model request))
        (status (ogent-ui-request-status request)))
    (when (and block-start (marker-buffer block-start)
               (ogent-ui--response-owned-p request))
      (with-current-buffer (ogent-ui-request-buffer request)
        (org-with-wide-buffer
         (goto-char block-start)
         (when (looking-at
                "^\\(#\\+begin_src text :model [^ \n]+\\(?: :backend [^ \n]+\\)?\\).*$")
           (let* ((model-id (plist-get model :id))
                  (backend (plist-get model :backend))
                  (latency (ogent-ui--format-latency request))
                  (group (plist-get (ogent-ui-request-context request)
                                    :fanout-group))
                  (members (and group
                                (gethash group ogent-ui--fanout-groups)))
                  ;; Chips only disambiguate; per-member latency lives
                  ;; in the chips story, not the shared header.
                  (multi (and members (cdr members)))
                  ;; Fan-out members share one Request block: keep the
                  ;; header's recorded model/backend (the first member)
                  ;; instead of rewriting them to the updating member.
                  (prefix (if group
                              (match-string 1)
                            (concat "#+begin_src text :model " model-id
                                    (when backend
                                      (format " :backend %s"
                                              (ogent-ui--backend-label
                                               backend))))))
                  (status-str (or (plist-get
                                   (ogent-ui-request-context request)
                                   :fallback-status)
                                  (if multi
                                      (symbol-name
                                       (ogent-ui--fanout-group-status
                                        members))
                                    (pcase status
                                      ('wait "waiting")
                                      ('tool "tool")
                                      ('type "typing")
                                      ('done "done")
                                      ('error "error")
                                      ('paused "paused")
                                      ('aborted "aborted")
                                      (_ nil)))))
                  (new-header (concat prefix
                                      (when status-str
                                        (format " :status %s" status-str))
                                      (when (and latency (not multi))
                                        (format " :latency %s" latency))
                                      (when multi
                                        (format " :members %s"
                                                (ogent-ui--fanout-chips
                                                 members))))))
             (replace-match new-header t t))))))))

(defun ogent-ui--fold-prompt-block (request)
  "Fold the prompt/context src block for REQUEST after response completes."
  (let ((block-start (ogent-ui-request-block-start request)))
    (when (and block-start (marker-buffer block-start)
               (ogent-ui--response-owned-p request))
      (with-current-buffer (ogent-ui-request-buffer request)
        (ogent-ui--hide-src-block-at block-start)))))

(defun ogent-ui--error-message-string (error-message)
  "Return ERROR-MESSAGE as a display string."
  (ogent-provider-error-message-string error-message))

(defun ogent-ui--provider-access-error-p (error-message)
  "Return non-nil when ERROR-MESSAGE resembles a provider access failure."
  (ogent-provider-access-error-p error-message))

(defun ogent-ui--replay-warning (request)
  "Return a warning if replaying REQUEST could repeat tool effects."
  (when-let* ((tools (ogent-ui-tool-state-unsafe-tools
                      (ogent-ui-request-tool-state request))))
    (format "Automatic retry stopped.  Check the effects of %s before retrying manually."
            (mapconcat (lambda (name) (format "%s" name)) tools ", "))))

(defvar ogent-ui-fallback-abandoned-hook nil
  "Hook receiving the original context when a scheduled dispatch fails.")

(defun ogent-ui--fallback-dispatch (request &optional manual)
  "Return a provider fallback dispatch closure for REQUEST.
Only a MANUAL retry may repeat a request with tool effects.
The closure receives (MODEL-ID CONTEXT) from
`ogent-provider-handle-error' and re-issues REQUEST's original
prompt and preset as a fresh request against MODEL-ID, threading
CONTEXT's :attempt and :tried counters into the new request via
`ogent-ui--fallback-state'."
  (let ((dispatch (ogent-ui--make-redispatch request manual)))
    (lambda (model-id context)
      (when (buffer-live-p (ogent-ui-request-buffer request))
        (with-current-buffer (ogent-ui-request-buffer request)
          (when manual
            (dolist (entry ogent-ui--pending-retries)
              (when (eq (car entry) request)
                (cancel-timer (cdr entry)))))
          (setq-local ogent-ui--pending-retries
                      (assq-delete-all request ogent-ui--pending-retries))))
      (let ((dispatched nil))
        (unwind-protect
            (setq dispatched (funcall dispatch model-id context))
          (unless (or dispatched manual)
            (run-hook-with-args 'ogent-ui-fallback-abandoned-hook
                                (ogent-ui-request-context request))))))))

(defun ogent-ui--registered-p (request)
  "Return non-nil if REQUEST still owns its active request ID."
  (and (ogent-ui-request-p request)
       (not (ogent-ui-request-closed request))
       (eq request (gethash (ogent-ui-request-id request) ogent-ui--request-table))))

(defun ogent-ui--send-snapshot (request prompt context model wire)
  "Send PROMPT and CONTEXT to MODEL with REQUEST's options and WIRE payload.
Return the registered replacement, or nil if dispatch failed."
  (setq context (ogent-ui--without-fallback-status context))
  (when-let* ((next (funcall ogent-response-function prompt context model))
              ((not (eq next request)))
              ((ogent-ui--registered-p next)))
    (let ((args (copy-tree (ogent-ui-request-send-args request))))
      (when (and args
                 (not (equal (plist-get model :id)
                             (plist-get (ogent-ui-request-model request) :id))))
        (setq args (plist-put args :stream (plist-get model :stream?))))
      (setf (ogent-ui-request-source-buffer next)
            (ogent-ui-request-source-buffer request)
            (ogent-ui-request-tool-settings next)
            (ogent-ui-request-tool-settings request)
            (ogent-ui-request-preset next) (ogent-ui-request-preset request)
            (ogent-ui-request-wire-prompt next) (copy-tree wire)
            (ogent-ui-request-send-args next) args))
    (condition-case err
        (ogent-ui--send-request next)
      ((error quit)
       (ogent-ui--close-response next "Dispatch interrupted" 'aborted)
       (signal (car err) (cdr err))))
    ;; A synchronous callback may have completed or scheduled recovery.
    (when (or (ogent-ui--registered-p next)
              (eq (ogent-ui-request-status next) 'done)
              (assq next ogent-ui--pending-retries))
      next)))

(defun ogent-ui--make-redispatch (request manual)
  "Return a function to retry REQUEST and return the new request.
Allow replay of tool effects only for a MANUAL retry."
  (lambda (model-id context)
    (when-let* ((warning (and (not manual) (ogent-ui--replay-warning request))))
      (user-error "%s" warning))
    (when (plist-get (ogent-ui-request-context request) :transport-cleanup-error)
      (ogent-ui--cancel-transport request)
      (setf (ogent-ui-request-context request)
            (plist-put (copy-sequence (ogent-ui-request-context request))
                       :transport-cleanup-error nil)))
    (let* ((buffer (ogent-ui-request-buffer request))
           (prompt (ogent-ui-request-prompt request)))
      (if (not (and prompt (buffer-live-p buffer)))
          (progn
            (message "ogent: dropped fallback dispatch for %s; original request is gone"
                     (ogent-ui-request-id request))
            nil)
        (with-current-buffer buffer
          (let ((ogent-ui--fallback-state
                 (list :attempt (or (plist-get context :attempt) 0)
                       :tried (plist-get context :tried))))
            (save-excursion
              (when-let* ((marker (ogent-ui-request-request-heading-pos request)))
                (when (marker-position marker) (goto-char marker)))
              (let* ((original (ogent-ui-request-model request))
                     (model (if (equal model-id (plist-get original :id))
                                original
                              (ogent-models-ensure model-id)))
                     (snapshot (copy-tree (ogent-ui-request-context request))))
                (ogent-ui--send-snapshot
                 request prompt snapshot model
                 (ogent-ui-request-wire-prompt request))))))))))

(defun ogent-ui--set-fallback-status (request status-text)
  "Show STATUS-TEXT as the header status of REQUEST's block.
Record STATUS-TEXT under the :fallback-status key of REQUEST's
context and re-render the src block header, replacing the normal
status keyword with the provider recovery state."
  (setf (ogent-ui-request-context request)
        (plist-put (copy-sequence (ogent-ui-request-context request))
                   :fallback-status status-text))
  (ogent-ui--update-block-header request))

(defun ogent-ui--handle-provider-error (request error-message)
  "Run headless provider fallback for failed REQUEST with ERROR-MESSAGE.
Build an `ogent-provider-handle-error' context from REQUEST's model
plist whose :dispatch closure re-issues the original request against
the substitute model.  Accumulated :attempt/:tried state stored by a
prior fallback dispatch is threaded back in, so repeated failures
escalate from retry to failover to the interactive login offer.
Surface the recovery state in REQUEST's block header: a scheduled
retry rewrites the same header in place as \\='retrying (n/max) in
<delay>s\\=', and a failover marks the block terminally as \\='failed
over -> <model-id>\\=' while the re-dispatch creates its own new
request block.  A fan-out member (a REQUEST whose context carries
:fanout-group) never retries or fails over: re-dispatching could
duplicate a model already in the group, so the context gets no
:dispatch closure, the error is still classified and logged, and the
member simply fails.  Return the fallback action taken."
  (let* ((model (ogent-ui-request-model request))
         (model-id (plist-get model :id))
         (fanout-member (plist-get (ogent-ui-request-context request)
                                   :fanout-group))
         (state (plist-get (ogent-ui-request-context request)
                           :provider-fallback))
         (attempt (or (plist-get state :attempt) 0))
         (context (list :model model-id
                        :backend (plist-get model :backend)
                        :error error-message
                        :on-scheduled
                        (lambda (timer)
                          (let ((buffer (ogent-ui-request-buffer request)))
                            (if (buffer-live-p buffer)
                                (when (timerp timer)
                                  (with-current-buffer buffer
                                    (push (cons request timer) ogent-ui--pending-retries)))
                              (when (timerp timer) (cancel-timer timer)))))
                        :dispatch (unless (or fanout-member
                                              (ogent-ui--replay-warning request))
                                    (ogent-ui--fallback-dispatch request))
                        :attempt attempt
                        :tried (plist-get state :tried)))
         (action (ogent-provider-handle-error context)))
    (pcase action
      ('retry
       (ogent-ui--set-fallback-status
        request
        (format "retrying (%d/%d) in %gs"
                (1+ attempt)
                (ogent-provider-model-max-retries model-id)
                (ogent-provider-retry-delay attempt model-id))))
      ('failover
       (when-let* ((candidate (ogent-provider-failover-candidate context))
                   (candidate-id (plist-get candidate :id)))
         (ogent-ui--set-fallback-status
          request
          (format "failed over -> %s" candidate-id)))))
    action))

(defun ogent-ui--maybe-store-zen-result-title (request)
  "Persist a derived Zen result title for REQUEST when Zen support is loaded."
  (when (and (plist-get (ogent-ui-request-context request) :zen-run)
             (fboundp 'ogent-zen-store-result-title))
    (when-let* ((buffer (ogent-ui-request-buffer request))
                (marker (ogent-ui-request-request-heading-pos request)))
      (when (and (buffer-live-p buffer)
                 (markerp marker)
                 (marker-position marker))
        (with-current-buffer buffer
          (org-with-wide-buffer
           (ignore-errors
             (ogent-zen-store-result-title (marker-position marker)))))))))

(defun ogent-ui--maybe-preview-zen-edit (request)
  "Preview a completed Zen edit REQUEST when it carries edit scope metadata."
  (when (and (plist-get (ogent-ui-request-context request) :zen-edit)
             (fboundp 'ogent-zen-preview-edit-from-request))
    (when-let* ((buffer (ogent-ui-request-buffer request))
                (marker (ogent-ui-request-request-heading-pos request)))
      (when (and (buffer-live-p buffer)
                 (markerp marker)
                 (marker-position marker))
        (with-current-buffer buffer
          (org-with-wide-buffer
           (ignore-errors
             (ogent-zen-preview-edit-from-request
              (ogent-ui-request-context request)
              (marker-position marker)))))))))

(defun ogent-ui--analytics-completion-args (request)
  "Return the `ogent-analytics-record-completion' arguments for REQUEST.
The list carries the member model id, prompt, streamed response body,
and preset.  When REQUEST belongs to a fan-out group it ends with a
\\=`:fanout-group GROUP\\=' keyword pair, which the recorder accepts
as part of its keyword tail (see
`ogent-analytics-record-completion'), so the group's analytics rows
stay comparable.  A plain request keeps the four historical
positional arguments."
  (let* ((model (ogent-ui-request-model request))
         (preset (ogent-ui-request-preset request))
         (group (plist-get (ogent-ui-request-context request) :fanout-group))
         (args (list (or (plist-get model :id) "unknown")
                     (or (ogent-ui-request-prompt request) "")
                     (or (ogent-ui--response-body-text request) "")
                     (and preset (format "%s" preset)))))
    (if group
        (append args (list :fanout-group group))
      args)))

(defun ogent-ui--stamp-completion-id (request completion)
  "Persist COMPLETION's analytics row id into REQUEST's transcript.
Stamps an OGENT_COMPLETION_ID property at record time so the response
headline stays traceable to its analytics row after
`ogent-analytics--pending-completion' moves on to a newer request; the
rating action reads the id back through Org property inheritance.  A
plain request is stamped on its Request headline (the request block
drawer); a fan-out member is stamped on its own Response headline
instead, because the group shares one Request headline and per-member
ids must not overwrite each other."
  (let ((marker (if (plist-get (ogent-ui-request-context request) :fanout-group)
                    (ogent-ui-request-response-pos request)
                  (ogent-ui-request-request-heading-pos request)))
        (id (number-to-string (ogent-analytics-completion-id completion))))
    (unless (and (ogent-ui--response-owned-p request)
                 (markerp marker) (eq (marker-buffer marker) (current-buffer)))
      (error "Lost the analytics heading for this response"))
    (org-with-wide-buffer
     (goto-char marker)
     (unless (org-at-heading-p)
       (error "Missing analytics heading"))
     (org-entry-put nil "OGENT_COMPLETION_ID" id)
     (unless (equal id (org-entry-get nil "OGENT_COMPLETION_ID"))
       (error "Could not link analytics completion %s" id)))))

(defun ogent-ui--polish-response (request)
  "Fontify REQUEST's finished response and align its Org tables."
  (let ((start (ogent-ui-request-response-pos request))
        (end (ogent-ui-request-marker request)))
    (when (and start (markerp end) (marker-position end))
      (org-with-wide-buffer
       (font-lock-flush start end)
       (when (derived-mode-p 'org-mode)
         (goto-char start)
         ;; END moves as tables grow, and may fall behind the last one.
         (while (and (< (point) end)
                     (re-search-forward "^[ \t]*|" end t))
           ;; Source blocks may contain lines that only look like tables.
           (if (org-at-table-p)
               (progn
                 (org-table-align)
                 (goto-char (org-table-end)))
             (forward-line 1))))))))

(defun ogent-ui--render-closed-response (request error-message no-recovery)
  "Render the final response for REQUEST with ERROR-MESSAGE.
Skip provider fallback when NO-RECOVERY is non-nil."
  (let ((status (ogent-ui-request-status request)))
    (when-let* ((message (and error-message
                              (ogent-ui--error-message-string error-message))))
      (if (eq status 'aborted)
          (ogent-ui--insert-error-block request message t)
        (ogent-ui--insert-error-block
         request (if-let* ((warning (ogent-ui--replay-warning request)))
                     (concat message "\n" warning)
                   message)))
      ;; Aborts are deliberate; only genuine failures enter the
      ;; headless retry/failover pipeline.
      (unless (or no-recovery (eq status 'aborted)
                  (plist-get (ogent-ui-request-context request) :transport-cleanup-error))
        (ogent-ui--handle-provider-error request message)))
    (unless error-message
      (when (ogent-ui--response-owned-p request)
        (ogent-ui--maybe-store-zen-result-title request)
        (ogent-ui--maybe-preview-zen-edit request))
      ;; Record the completion for the analytics eval loop (self-guards
      ;; on `ogent-analytics-enabled'; only successful responses count).
      ;; Analytics is a side channel: never let it break request close.
      (when (fboundp 'ogent-analytics-record-completion)
        (condition-case err
            (with-current-buffer (ogent-ui-request-buffer request)
              (let ((ogent-analytics--stamp-function
                     (when (ogent-ui-request-request-heading-pos request)
                       (apply-partially #'ogent-ui--stamp-completion-id request))))
                (apply #'ogent-analytics-record-completion
                       (ogent-ui--analytics-completion-args request))))
          (error
           (message "ogent-analytics: failed to record completion: %s"
                    (error-message-string err))))))
    (ogent-ui--fold-prompt-block request)
    (when (ogent-ui--response-owned-p request)
      (with-current-buffer (ogent-ui-request-buffer request)
        (ogent-ui--polish-response request)))))

(defun ogent-ui--close-response (request &optional error-message final-status no-recovery)
  "Finalize REQUEST, optionally including ERROR-MESSAGE.
FINAL-STATUS overrides the default terminal status.
Skip provider fallback for local errors when NO-RECOVERY is non-nil.
Update the status, fold the prompt and notify completion observers once."
  (let ((status (or final-status (if error-message 'error 'done))))
    (ogent-ui--finalize-request request status error-message 'response no-recovery)))

(defun ogent-ui--finalize-request (request status error-message kind
                                           &optional no-recovery)
  "Settle REQUEST once with STATUS and ERROR-MESSAGE.
KIND is \\='response, \\='resumed or \\='killed.  Skip provider fallback for
local errors when NO-RECOVERY is non-nil."
  (ogent-ui--cancel-watchdog request)
  (let ((id (ogent-ui-request-id request)))
    (when (eq request (gethash id ogent-ui--request-table))
      (remhash id ogent-ui--request-table)))
  (unless (ogent-ui-request-closed request)
    ;; Transcript edits can synchronously invoke another close.
    (setf (ogent-ui-request-closed request) t)
    (condition-case err
        (if (or (eq kind 'killed)
                (not (buffer-live-p (ogent-ui-request-buffer request))))
            (ogent-ui--record-status request status)
          (ogent-ui--update-status request status)
          (if (eq kind 'resumed)
              (ogent-ui--remove-pause-indicator request)
            (ogent-ui--render-closed-response request error-message no-recovery)))
      (error
       (display-warning 'ogent
                        (format "Response close rendering failed: %s"
                                (error-message-string err))
                        :warning)))
    (condition-case err
        (ogent-ledger-record-request-finish request error-message)
      (error
       (message "ogent-ledger: failed to record request finish: %s"
                (error-message-string err))))
    ;; Save to history for retry
    (push request ogent-ui--request-history)
    (when (> (length ogent-ui--request-history) ogent-ui-request-history-max)
      (setq ogent-ui--request-history
            (seq-take ogent-ui--request-history ogent-ui-request-history-max)))
    ;; The user may kill the transcript while its request is running.
    (when (buffer-live-p (ogent-ui-request-buffer request))
      (with-current-buffer (ogent-ui-request-buffer request)
        ;; Clean up auto-scroll hook if no more active requests in buffer
        (unless (cl-some (lambda (r)
                           (eq (ogent-ui-request-buffer r)
                               (current-buffer)))
                         (ogent-ui-active-requests))
          (remove-hook 'post-command-hook
                       #'ogent-ui--auto-scroll-post-command t))))
    (when (and (buffer-live-p (ogent-ui-request-buffer request))
               (fboundp 'ogent-status-clear-request))
      (if (eq kind 'killed)
          (with-demoted-errors "ogent: indicator cleanup failed: %S"
            (ogent-status-clear-request request))
        (run-with-timer 2.0 nil #'ogent-status-clear-request request)))
    ;; The continuation owns answer processing and completion notifications.
    (unless (eq kind 'resumed)
      (ogent--run-request-observers 'ogent-after-request-hook
                                    (ogent-ui-request-context request)))
    (ogent-ui--fanout-maybe-finish request)
    (unless (eq kind 'resumed)
      (ogent-ui--notify-finished request))))

(defun ogent-ui--notify-finished (request)
  "Notify completion listeners for REQUEST."
  (let ((buffer (ogent-ui-request-buffer request)))
    (with-current-buffer (if (buffer-live-p buffer) buffer (current-buffer))
      (ogent-notify-completion
       (list :request request
             :model (plist-get (ogent-ui-request-model request) :id)
             :status (ogent-ui-request-status request)
             :start-time (ogent-ui-request-start-time request)
             :end-time (ogent-ui-request-end-time request))))))

(defun ogent-ui--make-callback (request-id &optional owner)
  "Return a gptel callback that streams into REQUEST-ID.
Ignore late responses after OWNER is replaced, paused or closed."
  (lambda (text info)
    (when (bound-and-true-p ogent-ui-debug-stream-completion)
      (message "[ogent-debug] callback: request-id=%s text=%S text-type=%s null-text=%s info-keys=%s"
               request-id
               (if (stringp text) (truncate-string-to-width text 20 nil nil "...") text)
               (type-of text)
               (null text)
               (when (listp info)
                 (cl-loop for (k _v) on info by #'cddr collect k))))
    (let ((request (gethash request-id ogent-ui--request-table)))
      (when (bound-and-true-p ogent-ui-debug-stream-completion)
        (message "[ogent-debug] LOOKUP: request-id=%s found=%s table-size=%s info-status=%s"
                 request-id (if request t nil) (hash-table-count ogent-ui--request-table)
                 (plist-get info :status)))
      (when (and request (or (not owner) (eq owner request))
                 (not (ogent-ui-request-closed request))
                 (not (eq (ogent-ui-request-status request) 'paused))
                 ;; Tool-only requests may have no transcript at all.
                 (or (and (null (ogent-ui-request-response-pos request))
                          (null (ogent-ui-request-marker request)))
                     (ogent-ui--ensure-response-owned request)))
        ;; Any callback from gptel is activity: re-arm the inactivity
        ;; watchdog so only a genuine stall trips it.
        (ogent-ui--start-watchdog request)
        ;; Handle gptel tool-call/tool-result responses
        ;; gptel sends (tool-call . pending-calls) when waiting for confirmation
        ;; or (tool-result . results) after execution
        (when (and (consp text) (memq (car text) '(tool-call tool-result)))
          (when (bound-and-true-p ogent-ui-debug-stream-completion)
            (message "[ogent-debug] tool response: type=%s data=%S" (car text) (cdr text)))
          (pcase (car text)
            ('tool-result
             ;; Tools were executed by gptel and fed back into the FSM.
             ;; Display the result, but do not close the request here: gptel
             ;; will make the follow-up model call and stream the final text.
             (let ((state (ogent-ui-request-tool-state request)))
               (dolist (entry (ogent-ui--new-tool-entries state (cdr text) info t))
                 (let ((name (ogent-ui--tool-entry-name entry))
                       (args (ogent-ui--tool-entry-args entry))
                       (result (ogent-ui--tool-entry-result entry)))
                   (ogent-ui--note-tool-result state name result)
                   (when (ogent-ui--response-owned-p request)
                     (let ((marker (ogent-ui-request-marker request)))
                       (with-current-buffer (marker-buffer marker)
                         (org-with-wide-buffer
                          (goto-char marker)
                          (unless (bolp) (insert "\n"))
                          (ogent-ui--insert-tool-block name args (or result "[No result]"))
                          (set-marker marker (point))))))))))
            ('tool-call
             (ogent-ui--update-status request 'tool)
             (let* ((state (ogent-ui-request-tool-state request))
                    (ogent-tool-request-active-function
                     (ogent-ui--tool-request-guard request))
                    (ogent-tool-execution-start-function
                     (apply-partially #'ogent-ui--note-tool-effect state)))
               (ogent-ui--complete-pending-tools (cdr text) state info)))))
        ;; Native gptel reports :tool-use on the first response before it
        ;; enters the TOOL state.  Do not execute these ourselves: doing so
        ;; closes ogent before gptel can inject the tool results and ask the
        ;; model for the final answer.
        (when (and (listp info) (plist-get info :tool-use)
                   (not (ogent-gptel-intermediate-response-p text)))
          (ogent-ui--track-tool-round (ogent-ui-request-tool-state request) info)
          (setf (ogent-ui-request-handled-tool-use request)
                (plist-get info :tool-use))
          (ogent-ui--update-status request 'tool))
        ;; Update status based on what we're receiving
        ;; Note: gptel may pass t rather than a string in some cases
        (when (and (stringp text) (> (length text) 0))
          (unless (eq (ogent-ui-request-status request) 'type)
            (ogent-ui--update-status request 'type))
          (ogent-ui--append-response request text))
        (pcase (ogent-ui--callback-outcome text info)
          ('aborted
           (ogent-ui--close-response request "Request aborted" 'aborted))
          ('truncated
           (ogent-ui--close-response request "Response truncated" 'error t))
          ('failed
           (ogent-ui--close-response
            request (or (plist-get info :error)
                        (format "Request failed: %s"
                                (or (plist-get info :http-status)
                                    (plist-get info :status) text)))))
          ('done (ogent-ui--close-response request))
          ('intermediate nil))))))

(defun ogent-ui--callback-outcome (text info)
  "Classify callback TEXT and INFO before settling a request."
  (let* ((status (downcase (format "%s" (plist-get info :status))))
         (http (plist-get info :http-status))
         (reason (or (plist-get info :stop-reason) (plist-get info :finish-reason)))
         (event (if (consp text) (car text) text)))
    (cond
     ((or (memq event '(abort aborted cancelled canceled))
          (plist-get info :aborted)
          (member status '("abort" "aborted" "cancelled" "canceled")))
      'aborted)
     ((ogent-gptel-intermediate-response-p text) 'intermediate)
     ((or (memq event '(truncated incomplete))
          (plist-get info :truncated) (plist-get info :incomplete)
          (member status '("truncated" "incomplete"))
          (member (downcase (format "%s" reason))
                  '("length" "max_tokens" "max_output_tokens"
                    "truncated" "incomplete" "content_filter")))
      'truncated)
     ((or (plist-get info :error) (memq event '(error failed failure))
          (member status '("error" "failed" "failure"))
          (string-match-p "\\`\\(?:http/[^ ]+ +\\)?[45][0-9][0-9]" status)
          (and http (not (string-match-p "\\`\\(?:100\\|2[0-9][0-9]\\)\\b"
                                         (format "%s" http)))))
      'failed)
     ((ogent-ui--tool-round-active-p info) 'intermediate)
     ((or (eq text t)
          (and (null text) (or (plist-get info :done) (plist-get info :final)))
          (and (stringp text) http (not (plist-get info :stream))))
      'done)
     ((stringp text) 'intermediate)
     (t 'failed))))

(defun ogent-ui--tool-round-active-p (info)
  "Return non-nil when INFO describes an unfinished tool round.
gptel clears :tool-use for the next model response but can retain the
previous round's :tool-pending flag.  An explicit nil :tool-use therefore
takes precedence; a standalone pending flag still means wait."
  (and (listp info)
       (or (plist-get info :tool-use)
           (and (plist-get info :tool-pending)
                (not (plist-member info :tool-use))))))

(defvar ogent-ui-debug-stream-completion nil
  "When non-nil, log debug info about stream completion detection.")

(defun ogent-ui--gptel-post-response-handler (start _end)
  "Handle gptel stream completion for ogent requests.
START is the response start position.  This function is added to
`gptel-post-response-functions' as a fallback to detect when streaming
completes, in case the callback-based detection doesn't trigger."
  (when (bound-and-true-p ogent-ui-debug-stream-completion)
    (message "[ogent-debug] post-response-handler called: start=%s buffer=%s"
             start (current-buffer)))
  ;; Find any unclosed request in the current buffer whose marker matches START
  (let ((found-match nil))
    (maphash (lambda (id request)
               (let* ((closed (ogent-ui-request-closed request))
                      (req-buffer (ogent-ui-request-buffer request))
                      (handle (ogent-ui-request-gptel-handle request))
                      (handle-pos (when (markerp handle) (marker-position handle))))
                 (when (bound-and-true-p ogent-ui-debug-stream-completion)
                   (message "[ogent-debug] checking request %s: closed=%s buffer-match=%s handle=%s handle-pos=%s start=%s"
                            id closed (eq req-buffer (current-buffer)) handle handle-pos start))
                 (when (and (not closed)
                            (not (eq (ogent-ui-request-status request) 'paused))
                            (eq req-buffer (current-buffer))
                            handle-pos
                            (= handle-pos start))
                   (setq found-match t)
                   (when (bound-and-true-p ogent-ui-debug-stream-completion)
                     (message "[ogent-debug] MATCH! closing request %s" id))
                   (ogent-ui--close-response request))))
             ogent-ui--request-table)
    (when (and (bound-and-true-p ogent-ui-debug-stream-completion) (not found-match))
      (message "[ogent-debug] NO MATCH found for start=%s in buffer %s"
               start (current-buffer)))))

(defun ogent-ui--register-gptel-hook ()
  "Register ogent handler with gptel-post-response-functions."
  (add-hook 'gptel-post-response-functions #'ogent-ui--gptel-post-response-handler))

(defun ogent-ui--record-error (request error-message)
  "Record an error for REQUEST with ERROR-MESSAGE."
  (let* ((model (ogent-ui-request-model request))
         (model-id (plist-get model :id))
         (context (ogent-ui-request-context request))
         (context-summary (ogent-ui--format-context context))
         (record (list :timestamp (current-time)
                       :model model-id
                       :error error-message
                       :request-id (ogent-ui-request-id request)
                       :prompt (ogent-ui-request-prompt request)
                       :context context-summary)))
    (push record ogent-ui--error-history)
    ;; Limit history size
    (when (> (length ogent-ui--error-history) 50)
      (setq ogent-ui--error-history (seq-take ogent-ui--error-history 50)))
    record))

(defun ogent-ui--format-error-for-display (error-record)
  "Format ERROR-RECORD as a complete, copyable Org entry."
  (let* ((timestamp (plist-get error-record :timestamp))
         (model (plist-get error-record :model))
         (error-msg (plist-get error-record :error))
         (request-id (plist-get error-record :request-id))
         (prompt (plist-get error-record :prompt)))
    (format "** [%s] %s\nError: %s\nRequest ID: %s\nPrompt: %s\n\n"
            (format-time-string "%Y-%m-%d %H:%M:%S" timestamp)
            (or model "unknown")
            (or error-msg "unknown error")
            (or request-id "unknown")
            (or prompt "(no prompt)"))))

(defun ogent-ui--surface-error (request error-message)
  "Display error prominently for REQUEST with ERROR-MESSAGE.
Records the error and displays it in the *ogent-errors* buffer."
  (ogent-ui--record-error request error-message)
  (ogent-ui--update-error-buffer))

(defun ogent-ui--update-error-buffer ()
  "Update the *ogent-errors* buffer with current error history."
  (let ((buffer (ogent-errors-render)))
    ;; Display buffer if not visible
    (unless (and ogent-ui--error-window
                 (window-live-p ogent-ui--error-window)
                 (eq (window-buffer ogent-ui--error-window) buffer))
      (setq ogent-ui--error-window
            (display-buffer buffer
                            '((display-buffer-in-side-window)
                              (side . bottom)
                              (window-height . 12)
                              (preserve-size . (nil . t))))))))

(defun ogent-show-errors ()
  "Display the ogent errors buffer."
  (interactive)
  (ogent-ui--update-error-buffer)
  (select-window ogent-ui--error-window))

(defun ogent-clear-errors ()
  "Clear the ogent error history."
  (interactive)
  (when (yes-or-no-p "Clear all error history? ")
    (setq ogent-ui--error-history nil)
    (when-let* ((buffer (get-buffer ogent-errors-buffer-name)))
      (with-current-buffer buffer
        (let ((inhibit-read-only t))
          (erase-buffer)
          (org-mode)
          (insert "#+title: ogent Errors\n\n")
          (insert "* Error History\n\nNo errors recorded.\n")
          (goto-char (point-min)))))
    (when (and ogent-ui--error-window
               (window-live-p ogent-ui--error-window))
      (delete-window ogent-ui--error-window)
      (setq ogent-ui--error-window nil))
    (message "Error history cleared")))

(defun ogent-ui--abort-request (request)
  "Abort REQUEST if it's still active."
  (unless (ogent-ui-request-closed request)
    (ogent-ui--cancel-transport request)
    (ogent-ui--close-response request "Request aborted by user" 'aborted)))

(defconst ogent-ui--pause-indicator
  "⏸ [Paused - use ogent-resume-request to continue]\n"
  "Line appended to a paused response until its continuation starts.")

(defun ogent-ui--pause-request (request)
  "Pause REQUEST, storing its partial response for later resume.
Stops the HTTP stream but keeps the request in a resumable state."
  (unless (or (ogent-ui-request-closed request)
              (eq (ogent-ui-request-status request) 'paused))
    (let ((status (ogent-ui-request-status request))
          (partial (ogent-ui-request-paused-response request))
          (watchdog (ogent-ui-request-watchdog request)))
      (setf (ogent-ui-request-paused-response request)
            (ogent-ui--response-body-text request))
      (condition-case err
          (progn
            ;; Cancellation can synchronously deliver an abort callback.
            (ogent-ui--update-status request 'paused)
            (ogent-ui--cancel-transport request))
        ((error quit)
         (setf (ogent-ui-request-paused-response request) partial)
         (when watchdog (ogent-ui--start-watchdog request))
         (ogent-ui--update-status request status)
         (signal (car err) (cdr err)))))
    ;; Insert pause indicator in buffer
    (let ((marker (ogent-ui-request-marker request)))
      (when (ogent-ui--response-owned-p request)
        (with-current-buffer (ogent-ui-request-buffer request)
          (org-with-wide-buffer
           (goto-char marker)
           (insert "\n" ogent-ui--pause-indicator)
           (set-marker marker (point))))))))

(defun ogent-ui--remove-pause-indicator (request)
  "Remove the pause indicator at the end of REQUEST's response."
  (when (ogent-ui--response-owned-p request)
    (with-current-buffer (ogent-ui-request-buffer request)
      (org-with-wide-buffer
       (let ((end (ogent-ui-request-marker request)))
         (goto-char end)
         (forward-line -1)
         (when (equal (buffer-substring-no-properties (point) end)
                      ogent-ui--pause-indicator)
           (delete-region (point) end)))))))

(defun ogent-ui--resume-request (request)
  "Resume paused REQUEST and return its replacement on successful dispatch."
  (when (and (ogent-ui--registered-p request)
             (eq (ogent-ui-request-status request) 'paused))
    (let* ((partial (ogent-ui-request-paused-response request))
           (buffer (ogent-ui-request-buffer request))
           (wire (ogent-ui-request-wire-prompt request))
           (context (copy-tree (ogent-ui-request-context request)))
           (instruction "Continue from where you left off without repeating the answer.")
           (prompt (concat (ogent-ui-request-prompt request)
                           "\n\nPartial answer:\n" (or partial "[No partial response captured]")
                           "\n\n" instruction)))
      ;; A separate Request block must not take over the original member's
      ;; marker or settle its group during synchronous dispatch.
      (when (plist-get context :fanout-group)
        (setf (plist-get context :fanout-group) nil))
      (with-current-buffer buffer
        (org-with-wide-buffer
         (let ((heading (ogent-ui-request-request-heading-pos request)))
           (goto-char (if (and (markerp heading) (eq (marker-buffer heading) buffer))
                          heading
                        (point-max))))
         ;; Retain the exact history and rendered scope, including frozen pins.
         (when-let* ((next (ogent-ui--send-snapshot
                            request prompt context (ogent-ui-request-model request)
                            (if (and wire partial (not (string-empty-p partial)))
                                (append (ensure-list wire) (list partial instruction))
                              wire))))
           (ogent-ui--finalize-request request 'done nil 'resumed)
           next))))))

(defun ogent-abort-request (&optional request-id)
  "Abort the request with REQUEST-ID, or prompt for one if interactive.
When called interactively with a prefix arg, abort all active requests."
  (interactive)
  (if current-prefix-arg
      (if-let* ((requests (ogent-ui-active-requests)))
          (progn
            (dolist (request requests)
              (ogent-ui--abort-request request))
            (message "Aborted %d request(s)" (length requests)))
        (message "No active requests"))
    ;; Abort single request
    (let* ((requests (ogent-ui-active-requests))
           (id (or request-id
                   (when requests
                     (completing-read
                      "Abort request: "
                      (mapcar #'ogent-ui-request-id requests)
                      nil t))))
           (request (and id (gethash id ogent-ui--request-table))))
      (if request
          (progn
            (ogent-ui--abort-request request)
            (message "Aborted request %s" id))
        (message "No request to abort")))))

(defun ogent-pause-request (&optional request-id)
  "Pause the request with REQUEST-ID, or prompt for one if interactive.
Paused requests can be resumed with `ogent-resume-request'.
The partial response is stored for continuation."
  (interactive)
  (let* ((requests (ogent-ui-active-requests))
         (id (or request-id
                 (when requests
                   (completing-read
                    "Pause request: "
                    (mapcar #'ogent-ui-request-id requests)
                    nil t))))
         (request (and id (gethash id ogent-ui--request-table))))
    (if request
        (progn
          (ogent-ui--pause-request request)
          (message "Paused request %s - use ogent-resume-request to continue" id))
      (message "No active request to pause"))))

(defun ogent-ui-paused-requests ()
  "Return a list of all paused requests."
  (let (requests)
    (maphash (lambda (_id request)
               (when (eq (ogent-ui-request-status request) 'paused)
                 (push request requests)))
             ogent-ui--request-table)
    (nreverse requests)))

(defun ogent-resume-request (&optional request-id)
  "Resume a paused request with REQUEST-ID.
Continues from where the request left off by sending a new request
with the partial response as context."
  (interactive)
  (let* ((paused (ogent-ui-paused-requests))
         (id (or request-id
                 (when paused
                   (completing-read
                    "Resume request: "
                    (mapcar #'ogent-ui-request-id paused)
                    nil t))))
         (request (and id (gethash id ogent-ui--request-table))))
    (if (and request (eq (ogent-ui-request-status request) 'paused))
        (when (ogent-ui--resume-request request)
          (message "Resuming request %s" id))
      (message "No paused request to resume"))))

(defun ogent-retry-request (&optional request-id)
  "Retry a failed or completed request with REQUEST-ID.
Re-sends the original prompt with the same model and context."
  (interactive)
  (if ogent-ui--request-history
      (let* ((id (or request-id
                     (completing-read
                      "Retry request: "
                      (mapcar #'ogent-ui-request-id ogent-ui--request-history)
                      nil t)))
             (request (seq-find (lambda (r) (string= (ogent-ui-request-id r) id))
                                ogent-ui--request-history)))
        (when request
          (funcall (ogent-ui--fallback-dispatch request t)
                   (plist-get (ogent-ui-request-model request) :id) nil)
          (message "Retrying request %s" id)))
    (message "No requests in history to retry")))

(provide 'ogent-ui-engine)
;;; ogent-ui-engine.el ends here
