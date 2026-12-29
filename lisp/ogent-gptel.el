;;; ogent-gptel.el --- Shared gptel helpers for ogent -*- lexical-binding: t; -*-

;;; Commentary:
;; Small helpers for resolving ogent model registry entries into gptel
;; runtime bindings.

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'subr-x)

(define-error 'ogent-selection-error "Invalid model or backend selection" 'user-error)

(defun ogent-gptel-selection-error (format-string &rest args)
  "Signal a selection error using FORMAT-STRING and ARGS."
  (signal 'ogent-selection-error (list (apply #'format format-string args))))

(declare-function gptel--model-name "ext:gptel-request")
(declare-function gptel-backend-models "ext:gptel-request" t t)

(defvar gptel--known-backends)
(defvar gptel-backend)
(defvar gptel-tools)
(defvar gptel-request--handlers)
(declare-function gptel-make-fsm "ext:gptel-request" t t)
(defvar gptel-use-tools)
(defvar gptel-model)
(defvar gptel--request-params)
(defvar gptel-org-convert-response)
(defvar ogent-tools-project-root)
(defvar ogent-tool-request-active-function)
(defvar ogent-gptel--tool-settings nil
  "Tool settings captured for the pending request.")
(declare-function gptel-tool-function "ext:gptel-request" t t)
(declare-function gptel--fsm-transition "ext:gptel-request")
(declare-function gptel-abort "ext:gptel-request")
(defvar gptel--request-alist)

(declare-function gptel-fsm-info "ext:gptel-request" t t)

(defun ogent-gptel--abort-transports (entries abort)
  "Call ABORT and retain any live ENTRIES for a later cleanup attempt."
  (let ((live nil))
    (unwind-protect
        (funcall abort)
      ;; An abort callback can unregister itself before failing.
      (dolist (entry entries)
        (let ((transport (car entry)))
          (when (and (processp transport) (process-live-p transport))
            (setq live t)
            (unless (assq transport gptel--request-alist)
              (push entry gptel--request-alist))))))
    ;; Recovery callers require an error to block a second dispatch.
    (when live
      (error "Transport cleanup did not stop the previous attempt"))))

(defun ogent-gptel-cancel (handle buffer)
  "Cancel HANDLE and verify its transport is gone, using BUFFER as fallback.
Signal an error if cancellation fails so callers cannot retry prematurely."
  (if (and handle (boundp 'gptel--request-alist))
      (let ((entries (seq-filter (lambda (entry) (eq (cadr entry) handle))
                                 gptel--request-alist)))
        ;; One abort can unregister every transport for the handle.
        (ogent-gptel--abort-transports
         entries (lambda ()
                   (dolist (entry entries)
                     (funcall (cddr entry))
                     (setq gptel--request-alist (delq entry gptel--request-alist)))))
        (when (fboundp 'gptel--fsm-transition)
          (gptel--fsm-transition handle 'ABRT)))
    (when (fboundp 'gptel-abort)
      (let ((entries
             (when (and (boundp 'gptel--request-alist) (fboundp 'gptel-fsm-info))
               (seq-filter
                (lambda (entry)
                  (eq buffer (plist-get (gptel-fsm-info (cadr entry)) :buffer)))
                gptel--request-alist))))
        (ogent-gptel--abort-transports entries (lambda () (gptel-abort buffer)))))))

(declare-function gptel-request "ext:gptel-request")
(declare-function gptel-backend-header "ext:gptel-request" t t)
(declare-function gptel-backend-p "ext:gptel-request" t t)
(declare-function ogent-models-get "ogent-models")

(defun ogent-gptel-intermediate-response-p (response)
  "Return non-nil when more responses follow RESPONSE.
Besides text, gptel calls back with (reasoning . TEXT), (tool-call . CALLS)
and (tool-result . RESULTS) while the final answer is still to come."
  (and (memq (car-safe response) '(reasoning tool-call tool-result)) t))

(defun ogent-gptel-safe-text (text)
  "Return TEXT with bytes that are not valid Unicode replaced by U+FFFD.
JSON cannot represent them, and gptel would signal while serializing."
  (replace-regexp-in-string "[\x3fff80-\x3fffff]" "\uFFFD"
                            (string-to-multibyte text) t t))

(defcustom ogent-gptel-header-timeout 25
  "Maximum seconds allowed for preparing authentication headers.
Prepare headers before starting transport, including on older gptel versions
that start curl before evaluating the header callback."
  :type 'number
  :group 'ogent)

(defcustom ogent-gptel-cache t
  "Value bound to `gptel-cache' for ogent requests.
t caches everything; nil disables caching; a list of the symbols
`message', `system', and `tool' caches only those parts.  Only the
Anthropic backend supports client-controlled prompt caching (and only
for models declaring the `cache' capability, see
`ogent-models-apply-gptel-props'); other backends ignore this.
ogent re-sends a large stable prefix (pinned context, system
directive, tools) on every request, so cache reads typically dominate
the cache-write surcharge."
  :type '(choice (const :tag "Cache everything" t)
                 (const :tag "Disabled" nil)
                 (repeat :tag "Cache only" symbol))
  :group 'ogent)

(defun ogent-gptel-model-display-name (model)
  "Return a display name for MODEL."
  (cond
   ((stringp model) model)
   ((symbolp model) (symbol-name model))
   ((and model (fboundp 'gptel--model-name))
    (or (ignore-errors (gptel--model-name model))
        (format "%s" model)))
   (model (format "%s" model))
   (t "selected model")))

(defconst ogent-gptel--model-property-keys
  '(:description :capabilities :mime-types :context-window
                 :input-cost :output-cost :cutoff-date)
  "Gptel model symbol properties copied from a known prototype.")

(defun ogent-gptel--prototype-model (model-id)
  "Return the closest built-in gptel prototype symbol for MODEL-ID."
  (cond
   ((string-suffix-p "-nano" model-id) 'gpt-5-nano)
   ((string-suffix-p "-mini" model-id) 'gpt-5-mini)
   ((string-prefix-p "gpt-5" model-id) 'gpt-5)
   ((string-prefix-p "gpt-4.1" model-id) 'gpt-4.1)
   (t nil)))

(defun ogent-gptel--copy-missing-model-props (model-id symbol)
  "Copy missing gptel model metadata for MODEL-ID onto SYMBOL."
  (when-let* ((prototype (ogent-gptel--prototype-model model-id))
              (props (symbol-plist prototype)))
    (dolist (key ogent-gptel--model-property-keys)
      (when (and (not (plist-member (symbol-plist symbol) key))
                 (plist-member props key))
        (put symbol key (plist-get props key))))))

(defun ogent-gptel--set-backend-models (backend models)
  "Set BACKEND's advertised model list to MODELS."
  (aset backend (cl-struct-slot-offset 'gptel-backend 'models) models))

(defun ogent-gptel-backend-lists-model-p (backend id)
  "Return non-nil when BACKEND advertises model ID."
  (and backend id (fboundp 'gptel-backend-p) (gptel-backend-p backend)
       (fboundp 'gptel-backend-models)
       (cl-some (lambda (candidate)
                  (equal id (ogent-gptel-model-display-name candidate)))
                (gptel-backend-models backend))))

(defun ogent-gptel-ensure-model-on-backend (model backend)
  "Ensure MODEL is listed in gptel BACKEND before `gptel-request'.

gptel silently rewrites an unsupported `gptel-model' to the first model in
the backend's model list.  Ogent keeps a newer registry than bundled gptel, so
new model ids must be added to the live backend or transcripts can claim
`gpt-5.5' while the request actually went to the backend fallback."
  (let* ((model-id (plist-get model :id))
         (symbol (intern model-id)))
    (ogent-gptel--copy-missing-model-props model-id symbol)
    (when-let* ((description (plist-get model :description)))
      (put symbol :description description))
    (when (and backend (fboundp 'gptel-backend-models))
      (let ((models (gptel-backend-models backend)))
        (unless (or (memq symbol models) (member model-id models))
          (ogent-gptel--set-backend-models
           backend (append models (list symbol))))))
    symbol))

(defun ogent-gptel-tool-request-params (model)
  "Return the `gptel--request-params' value MODEL needs for this request.

Some models reject function tools unless extra body parameters ride
along: the OpenAI chat/completions endpoint rejects a gpt-5.6 request
carrying function tools with HTTP 400 unless `reasoning_effort' is
\"none\".  MODEL declares that override in its `:tools-request-params'
registry key, which is merged over its `:request-params'.

Return nil when the pending request carries no tools, so tool-free
requests keep the model's normal reasoning behavior.  Bind the result
to `gptel--request-params' after `gptel-tools' and `gptel-use-tools',
whose live values this reads.  The override is deliberately never
written onto the shared gptel model symbol: it is a per-request
compatibility patch, not user configuration, so a plain `gptel-send'
outside ogent never inherits a silently downgraded reasoning effort."
  (when (and (not (eq (ogent-gptel-endpoint
                       (and (boundp 'gptel-backend) gptel-backend)) 'responses))
             (bound-and-true-p gptel-use-tools)
             (bound-and-true-p gptel-tools))
    (plist-get model :tools-request-params)))

(defun ogent-gptel-backend-matches-provider-p (backend-object provider)
  "Return non-nil when BACKEND-OBJECT has PROVIDER type."
  (and backend-object
       (symbolp provider)
       (or (and (eq provider 'gptel-openai)
                (eq (type-of backend-object) 'gptel-openai-responses))
           (eq (type-of backend-object) provider)
           (ignore-errors (cl-typep backend-object provider)))))

(defun ogent-gptel-endpoint (backend)
  "Return the API endpoint family of BACKEND."
  (cond
   ((eq (type-of backend) 'gptel-openai-responses) 'responses)
   ((ogent-gptel-backend-matches-provider-p backend 'gptel-openai) 'chat)
   ((ogent-gptel-backend-matches-provider-p backend 'gptel-anthropic)
    'messages)))

(defun ogent-gptel-validate-endpoint (model backend)
  "Validate MODEL against BACKEND and the pending tool configuration."
  (let* ((endpoint (ogent-gptel-endpoint backend))
         (endpoints (plist-get model :endpoints))
         (tools (and gptel-use-tools gptel-tools))
         ;; A listed model on a gateway can cross API families.  Keep
         ;; native Chat versus Responses restrictions within that family.
         (gateway (and (eq backend (plist-get model :selected-backend))
                       (if (eq endpoint 'messages)
                           (not (memq 'messages endpoints))
                         (equal endpoints '(messages)))
                       (ogent-gptel-backend-lists-model-p backend (plist-get model :id)))))
    (when (and endpoint (plist-member model :endpoints) (not gateway)
               (or (not (memq endpoint endpoints))
                   (and tools (plist-get model :tools-endpoints)
                        (not (memq endpoint
                                   (plist-get model :tools-endpoints))))))
      (ogent-gptel-selection-error
       "Model %s%s requires %s; configure a matching gptel backend (update gptel for Responses API)"
       (plist-get model :id) (if tools " with tools" "")
       (or (and tools (plist-get model :tools-endpoints))
           (plist-get model :endpoints))))))

(defun ogent-gptel--prepared-backend (backend)
  "Copy BACKEND with bounded, already evaluated authentication headers."
  (if (not (and (fboundp 'gptel-backend-p) (gptel-backend-p backend)
                (fboundp 'gptel-backend-header)))
      backend
    (let ((copy (copy-sequence backend))
          (header (gptel-backend-header backend)))
      (when (functionp header)
        (setq header
              (with-timeout (ogent-gptel-header-timeout
                             (error "Authentication header preparation timed out"))
                (if (eq (cdr (func-arity header)) 0)
                    (funcall header)
                  (funcall header
                           (list :backend backend :model gptel-model
                                 :buffer (current-buffer)))))))
      (aset copy (cl-struct-slot-offset 'gptel-backend 'header) header)
      copy)))

(defun ogent-gptel--call-with-tool-settings (settings function &rest args)
  "Apply FUNCTION to ARGS with the request's tool SETTINGS."
  (let ((source (alist-get 'ogent-tool-approval-buffer settings)))
    ;; Read the current list for every invocation.  Never bind the source
    ;; list itself, including the default shared by two non-local buffers.
    (when (and source (not (eq source (current-buffer))))
      (cond
       ((not (buffer-live-p source))
        ;; Never inherit the companion's permissions after source teardown.
        (push '(ogent-tool-allow-list) settings))
       ((or (local-variable-p 'ogent-tool-allow-list source)
            (local-variable-p 'ogent-tool-allow-list))
        (push (cons 'ogent-tool-allow-list
                    (buffer-local-value 'ogent-tool-allow-list source))
              settings))))
    (cl-progv (mapcar #'car settings) (mapcar #'cdr settings)
      (apply function args))))

(defun ogent-gptel--tool-fsm (buffer settings)
  "Build a request FSM checking tool SETTINGS inside BUFFER."
  (let* ((handlers (copy-alist gptel-request--handlers))
         (tools (alist-get 'TOOL handlers)))
    ;; gptel decides whether to ask for confirmation in TOOL, after send
    ;; has returned and before any wrapped tool function can run.
    (setf (alist-get 'TOOL handlers)
          (list (lambda (fsm)
                  (with-current-buffer buffer
                    (ogent-gptel--call-with-tool-settings
                     settings (lambda ()
                                (dolist (handler tools)
                                  (funcall handler fsm))))))))
    (gptel-make-fsm :handlers handlers)))

(defun ogent-gptel-request (prompt &rest args)
  "Send PROMPT with ARGS after validating the effective gptel configuration.
Use :ogent-model to retain a verified backend and wire alias across presets.
Evaluate headers before gptel can spawn a transport child.  Replace
undecodable bytes in PROMPT, a string or a list of conversation turns."
  (let* ((id (ogent-gptel-model-display-name (bound-and-true-p gptel-model)))
         (selection (plist-get args :ogent-model))
         (model (or (and (equal id (plist-get selection :id))
                         (eq (bound-and-true-p gptel-backend)
                             (plist-get selection :selected-backend))
                         selection)
                    (and (fboundp 'ogent-models-get) (ogent-models-get id)))))
    (cl-remf args :ogent-model)
    (when model
      (ogent-gptel-validate-endpoint model (and (boundp 'gptel-backend) gptel-backend))
      (when (and (fboundp 'gptel-backend-p) (gptel-backend-p gptel-backend))
        (ogent-gptel-ensure-model-on-backend model gptel-backend)))
    (let* ((overrides (and model (ogent-gptel-tool-request-params model)))
           (gptel-org-convert-response nil)
           (gptel-backend (ogent-gptel--prepared-backend
                           (and (boundp 'gptel-backend) gptel-backend)))
           (gptel-tools (ogent-gptel--workspace-tools
                         (and (boundp 'gptel-tools) gptel-tools)))
           (gptel--request-params
            (ogent-gptel--merge-params
             (and (boundp 'gptel--request-params) gptel--request-params) overrides))
           ;; Model parameters take precedence in gptel.  Use a private symbol
           ;; with the same wire name so compatibility never alters user props.
           (gptel-model
            (if (and overrides (fboundp 'gptel-backend-p)
                     (gptel-backend-p gptel-backend))
		(let* ((symbol (intern (plist-get model :id)))
                       (copy (make-symbol (symbol-name symbol))))
                  (setplist copy (copy-tree (symbol-plist symbol)))
                  (put copy :request-params
                       (ogent-gptel--merge-params (get copy :request-params) overrides))
                  (ogent-gptel--set-backend-models
                   gptel-backend (cons copy (gptel-backend-models gptel-backend)))
                  copy)
              (and (boundp 'gptel-model) gptel-model))))
      (when (and gptel-tools ogent-gptel--tool-settings
                 (boundp 'gptel-request--handlers) (fboundp 'gptel-make-fsm)
                 (not (plist-member args :fsm)))
        (setq args (plist-put args :fsm
                              (ogent-gptel--tool-fsm
                               (or (plist-get args :buffer) (current-buffer))
                               ogent-gptel--tool-settings))))
      (apply #'gptel-request
             (if (stringp prompt) (ogent-gptel-safe-text prompt)
               (mapcar (lambda (turn)
                         (if (stringp turn) (ogent-gptel-safe-text turn) turn))
                       prompt))
             args))))

(defun ogent-gptel--merge-params (params overrides)
  "Copy PARAMS and merge OVERRIDES with compatibility values taking precedence."
  (let ((result (copy-tree params)))
    (while overrides
      (let ((key (pop overrides)))
        (setq result (plist-put result key (pop overrides)))))
    result))

(defun ogent-gptel--guarded-tool (function async active)
  "Adapt FUNCTION to gptel callback delivery while ACTIVE, respecting ASYNC.
Use a callback even for synchronous tools so gptel cannot inject a
late result into the request or advance its state after cancellation."
  (lambda (callback &rest values)
    (let* (finished
           (complete (lambda (result)
                       (unless finished
                         (setq finished t)
                         (when (funcall active)
                           (funcall callback result))))))
      (when (funcall active)
        (condition-case err
            (if async
                (apply function complete values)
              (funcall complete (apply function values)))
          (error
           (if finished
               (signal (car err) (cdr err))
             (funcall complete (concat "Tool error: " (error-message-string err))))))))))

(defun ogent-gptel--workspace-tools (tools)
  "Copy TOOLS with their execution bound to the request's workspace."
  (let ((root (or (and (boundp 'ogent-tools-project-root) ogent-tools-project-root)
                  default-directory))
        (settings ogent-gptel--tool-settings)
        (active (bound-and-true-p ogent-tool-request-active-function)))
    (mapcar
     (lambda (tool)
       (if (not (and (fboundp 'gptel-tool-function)
                     (ignore-errors (gptel-tool-function tool))))
           tool
         (let ((copy (copy-sequence tool))
               (function (gptel-tool-function tool)))
           (when active
             (let ((slot (cl-struct-slot-offset 'gptel-tool 'async)))
               (setq function (ogent-gptel--guarded-tool function (aref tool slot) active))
               (aset copy slot t)))
           (aset copy (cl-struct-slot-offset 'gptel-tool 'function)
                 (lambda (&rest values)
                   (let ((ogent-tools-project-root root)
                         (ogent-tool-request-active-function
                          (or active (bound-and-true-p ogent-tool-request-active-function)))
                         (default-directory root))
                     (apply #'ogent-gptel--call-with-tool-settings
                            settings function values))))
           copy)))
     tools)))

(defun ogent-gptel--validate-selection (model backend)
  "Return BACKEND if it can serve the explicitly selected MODEL."
  (let* ((id (plist-get model :id))
         (entry (and (fboundp 'ogent-models-get) (ogent-models-get id)))
         (canonical (plist-get entry :id))
         (provider (plist-get entry :backend))
         (provider (if (stringp provider)
                       (intern (concat "gptel-" provider))
                     provider)))
    (unless (and backend (fboundp 'gptel-backend-p) (gptel-backend-p backend)
                 (fboundp 'gptel-backend-models))
      (ogent-gptel-selection-error "Selected backend for %s is unavailable" id))
    (unless (or (ogent-gptel-backend-lists-model-p backend id)
                (and (not (equal canonical id))
                     (ogent-gptel-backend-lists-model-p backend canonical)))
      ;; Only extend the registry provider.  A proxy's own list is authoritative.
      (when (and entry
                 (or (eq provider backend)
                     (ogent-gptel-backend-matches-provider-p backend provider)
                     (and (symbolp provider) (boundp provider)
                          (gptel-backend-p (symbol-value provider))
                          (eq (type-of (symbol-value provider)) (type-of backend)))))
        (ogent-gptel-ensure-model-on-backend entry backend))
      (unless (ogent-gptel-backend-lists-model-p backend canonical)
        (ogent-gptel-selection-error "Selected backend does not support model %s" id)))
    backend))

(defun ogent-gptel-resolve-backend (model)
  "Resolve MODEL, honoring a concrete selection before registry defaults."
  (if (plist-member model :selected-backend)
      (ogent-gptel--validate-selection model (plist-get model :selected-backend))
    (ogent-gptel--registry-backend model)))

(defun ogent-gptel--registry-backend (model)
  "Return the backend object for MODEL plist."
  (let ((backend (plist-get model :backend)))
    (setq backend
          (cond
           ((functionp backend) (funcall backend))
           ((stringp backend)
            (let ((sym (intern (format "gptel-%s" backend))))
              (or (and (boundp sym) (symbol-value sym))
                  (ignore-errors (require sym nil 'noerror))
                  backend)))
           ((symbolp backend)
            (unless (boundp backend)
              (ignore-errors (require backend nil 'noerror)))
            (if (boundp backend)
                (symbol-value backend)
              (or (and (boundp 'gptel-backend)
                       (ogent-gptel-backend-matches-provider-p
                        gptel-backend backend)
                       gptel-backend)
                  (when (boundp 'gptel--known-backends)
                    (cdr (seq-find
                          (lambda (entry)
                            (ogent-gptel-backend-matches-provider-p
                             (cdr entry) backend))
                          gptel--known-backends)))
                  backend)))
           (t backend)))
    backend))

(provide 'ogent-gptel)

;;; ogent-gptel.el ends here
