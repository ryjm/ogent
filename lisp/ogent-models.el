;;; ogent-models.el --- Model registry for ogent -*- lexical-binding: t; -*-

;;; Commentary:
;; Centralizes metadata about supported LLM backends so UI and request
;; code have a single source of truth.
;;
;; Tools are defined in `ogent-tool-registry' and registered with gptel
;; via `gptel-make-tool'.  All tools are available for all models.

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'ogent-gptel)
(require 'ogent-presets)
(require 'ogent-tool-effects)
(require 'ogent-tool-execution)

(defgroup ogent-models nil
  "Configuration for ogent model registry."
  :group 'ogent)

(defcustom ogent-default-model "gpt-6.2-sol"
  "Default model identifier used when dispatching prompts."
  :type 'string
  :group 'ogent-models)

(defconst ogent-models--image-mime-types
  '("image/jpeg" "image/png" "image/gif" "image/webp")
  "Image formats common to OpenAI and Anthropic vision requests.")

(defcustom ogent-model-registry
  ;; :context-window values are grounded in provider documentation,
  ;; retrieved 2026-12-24 for current models (older citations retained):
  ;; - OpenAI: developers.openai.com/api/docs/models/<id>
  ;; - Anthropic: platform.claude.com/docs/en/about-claude/models/overview
  ;;   ("Latest models" and "All models" tables; 1M = 1,000,000)
  ;; A model whose window is not documented must carry no
  ;; :context-window at all - never a guessed value.
  ;; :tools-request-params carries the gpt-5.6 chat/completions
  ;; constraint, verified 2026-07-24 against api.openai.com with
  ;; ogent's own tool set: a request carrying function tools is
  ;; rejected with HTTP 400 "Function tools with reasoning_effort are
  ;; not supported for <id> in /v1/chat/completions" unless
  ;; reasoning_effort is "none".  The same probe confirmed gpt-5.5,
  ;; gpt-5.4, gpt-5.4-mini, gpt-5.4-nano, and gpt-4.1 send tools with
  ;; no override needed, so gpt-5.6 entries retain the key.
  ;; GPT-6 Luna also requires
  ;; reasoning_effort "none" for Chat Completions function tools
  ;; (documented on its model page, retrieved 2026-10-08).
  ;; Do not apply that override to the other GPT-6 entries: they
  ;; require the Responses API for function tools and declare
  ;; :tools-endpoints (responses) instead.  Sources under
  ;; developers.openai.com/api/docs/guides, retrieved 2026-12-24:
  ;; - latest-model/gpt-6-astra: "GPT-6 Astra, GPT-6.1 Sol, and
  ;;   GPT-6.1 Terra support Chat Completions, but tool calling
  ;;   requires Responses".
  ;; - latest-model/gpt-6.2-astra: "GPT-6.2 Astra and GPT-6.2 Sol
  ;;   support Chat Completions, but tool calling requires Responses".
  ;; - GPT-6.3 Astra: its model page offers reasoning efforts low
  ;;   through max only, and migrate-to-responses says Chat
  ;;   Completions "does not support tool calling with
  ;;   reasoning_effort values other than none", so Responses is its
  ;;   only documented tool-calling endpoint.
  `((:id "gpt-6.3-astra" :backend gptel-openai :endpoints (chat responses) :tools-endpoints (responses) :stream? t
         :capabilities (media tool-use)
         :mime-types ,ogent-models--image-mime-types
         ;; https://developers.openai.com/api/docs/models/gpt-6.3-astra
         ;; Function tools require a gptel Responses API backend.
         :context-window 1050000
         :description "OpenAI GPT-6.3 Astra - flagship reasoning and coding; Responses API for tools")
    (:id "gpt-6.2-sol" :backend gptel-openai :endpoints (chat responses) :tools-endpoints (responses) :stream? t
         :capabilities (media tool-use)
         :mime-types ,ogent-models--image-mime-types
         ;; https://developers.openai.com/api/docs/models/gpt-6.2-sol
         ;; Function tools require a gptel Responses API backend.
         :context-window 1050000
         :description "OpenAI GPT-6.2 Sol - everyday coding and agents at lower cost; Responses API for tools")
    (:id "gpt-6.1-terra" :backend gptel-openai :endpoints (chat responses) :tools-endpoints (responses) :stream? t
         :capabilities (media tool-use)
         :mime-types ,ogent-models--image-mime-types
         ;; https://developers.openai.com/api/docs/models/gpt-6.1-terra
         ;; Function tools require a gptel Responses API backend.
         :context-window 1050000
         :description "OpenAI GPT-6.1 Terra - fast visual reasoning and writing; Responses API for tools")
    (:id "gpt-6-luna" :backend gptel-openai :endpoints (chat responses) :stream? t
         :capabilities (media tool-use)
         :mime-types ,ogent-models--image-mime-types
         ;; https://developers.openai.com/api/docs/models/gpt-6-luna
         :context-window 1050000
         :tools-request-params (:reasoning_effort "none")
         :description "OpenAI GPT-6 Luna - efficient high-volume tasks")
    (:id "gpt-6-astra" :backend gptel-openai :endpoints (chat responses) :tools-endpoints (responses) :stream? t
         :capabilities (media tool-use)
         :mime-types ,ogent-models--image-mime-types
         ;; https://developers.openai.com/api/docs/models/gpt-6-astra
         ;; Function tools require a gptel Responses API backend.
         :context-window 1050000
         :description "OpenAI GPT-6 Astra - previous-generation reasoning and coding; Responses API for tools")
    (:id "gpt-6.1-sol" :backend gptel-openai :endpoints (chat responses) :tools-endpoints (responses) :stream? t
         :capabilities (media tool-use)
         :mime-types ,ogent-models--image-mime-types
         ;; https://developers.openai.com/api/docs/models/gpt-6.1-sol
         ;; Function tools require a gptel Responses API backend.
         :context-window 1050000
         :description "OpenAI GPT-6.1 Sol - previous-generation Sol; Responses API for tools")
    (:id "gpt-5.6-sol" :backend gptel-openai :endpoints (chat responses) :stream? t
         :aliases ("gpt-5.6")
         ;; docs/models/gpt-5.6-sol: "1,050,000 context window"
         :context-window 1050000
         :tools-request-params (:reasoning_effort "none")
         :description "OpenAI GPT-5.6 Sol - previous-generation reasoning and coding")
    (:id "gpt-5.6-terra" :backend gptel-openai :endpoints (chat responses) :stream? t
         ;; docs/models/gpt-5.6-terra: "1,050,000 context window"
         :context-window 1050000
         :tools-request-params (:reasoning_effort "none")
         :description "OpenAI GPT-5.6 Terra - balanced intelligence and cost")
    (:id "gpt-5.6-luna" :backend gptel-openai :endpoints (chat responses) :stream? t
         ;; docs/models/gpt-5.6-luna: "1,050,000 context window"
         :context-window 1050000
         :tools-request-params (:reasoning_effort "none")
         :description "OpenAI GPT-5.6 Luna - cost-efficient high-volume tasks")
    (:id "gpt-5.5" :backend gptel-openai :endpoints (chat responses) :stream? t
         ;; docs/models/gpt-5.5: "1,050,000 context window"
         :context-window 1050000
         :description "OpenAI GPT-5.5 - previous flagship reasoning and coding")
    (:id "gpt-5.5-pro" :backend gptel-openai :endpoints (responses) :stream? nil
         ;; docs/models/gpt-5.5-pro: "1,050,000 context window"
         :context-window 1050000
         :description "OpenAI GPT-5.5 pro - hardest reasoning tasks")
    (:id "gpt-5.4" :backend gptel-openai :endpoints (chat responses) :stream? t
         ;; docs/models/gpt-5.4: "1,050,000 context window"
         :context-window 1050000
         :description "OpenAI GPT-5.4 - professional coding and agentic work")
    (:id "gpt-5.4-mini" :backend gptel-openai :endpoints (chat responses) :stream? t
         ;; docs/models/gpt-5.4-mini: "400,000 context window"
         :context-window 400000
         :description "OpenAI GPT-5.4 mini - fast, cost-aware coding")
    (:id "gpt-5.4-nano" :backend gptel-openai :endpoints (chat responses) :stream? t
         ;; Deprecated, shutdown 2027-04-01 (docs/deprecations).
         ;; docs/models/gpt-5.4-nano: "400,000 context window"
         :context-window 400000
         :description "OpenAI GPT-5.4 nano - low-cost high-volume tasks")
    (:id "gpt-5.3-codex" :backend gptel-openai :endpoints (responses) :stream? t
         ;; Deprecated, shutdown 2027-04-01 (docs/deprecations).
         ;; docs/models/gpt-5.3-codex: "400,000 context window"
         :context-window 400000
         :description "OpenAI GPT-5.3-Codex - agentic coding")
    (:id "gpt-4.1" :backend gptel-openai :endpoints (chat responses) :stream? t
         ;; Deprecated, shutdown 2027-01-14 (docs/deprecations).
         ;; docs/models/gpt-4.1: "1,047,576 context window"
         :context-window 1047576
         :description "OpenAI GPT-4.1 - non-reasoning long-context model")
    (:id "gpt-4o-mini" :backend gptel-openai :endpoints (chat responses) :stream? t
         ;; Deprecated, shutdown 2027-01-14 (docs/deprecations).
         ;; docs/models/gpt-4o-mini: "128,000 context window"
         :context-window 128000
         :description "OpenAI GPT-4o mini - legacy fallback")
    (:id "claude-fable-5-2" :backend gptel-anthropic :endpoints (messages) :stream? t
         :capabilities (media tool-use cache)
         :mime-types ,ogent-models--image-mime-types
         ;; https://platform.claude.com/docs/en/models/overview: 1M tokens
         :context-window 1000000
         :description "Anthropic Claude Fable 5.2 - demanding reasoning and long-horizon agents")
    (:id "claude-opus-5-6" :backend gptel-anthropic :endpoints (messages) :stream? t
         :capabilities (media tool-use cache)
         :mime-types ,ogent-models--image-mime-types
         ;; https://platform.claude.com/docs/en/models/overview: 1M tokens
         :context-window 1000000
         :description "Anthropic Claude Opus 5.6 - long-running agentic coding and knowledge work")
    (:id "claude-sonnet-5-6" :backend gptel-anthropic :endpoints (messages) :stream? t
         :capabilities (media tool-use cache)
         :mime-types ,ogent-models--image-mime-types
         ;; https://platform.claude.com/docs/en/models/overview: 1M tokens
         :context-window 1000000
         :description "Anthropic Claude Sonnet 5.6 - balanced speed and intelligence")
    (:id "claude-haiku-5-5" :backend gptel-anthropic :endpoints (messages) :stream? t
         :capabilities (media tool-use cache)
         :mime-types ,ogent-models--image-mime-types
         ;; https://platform.claude.com/docs/en/models/overview: 1M tokens
         :context-window 1000000
         :description "Anthropic Claude Haiku 5.5 - fastest Claude for classification, extraction, and routing")
    (:id "claude-fable-5-1" :backend gptel-anthropic :endpoints (messages) :stream? t
         :capabilities (media tool-use cache)
         :mime-types ,ogent-models--image-mime-types
         ;; https://platform.claude.com/docs/en/models/overview: 1M tokens
         :context-window 1000000
         :description "Anthropic Claude Fable 5.1 - previous-generation reasoning and long-horizon agents")
    (:id "claude-sonnet-5-5" :backend gptel-anthropic :endpoints (messages) :stream? t
         :capabilities (media tool-use cache)
         :mime-types ,ogent-models--image-mime-types
         ;; https://platform.claude.com/docs/en/models/overview: 1M tokens
         :context-window 1000000
         :description "Anthropic Claude Sonnet 5.5 - previous-generation speed and intelligence")
    (:id "claude-fable-5" :backend gptel-anthropic :endpoints (messages) :stream? t
         :capabilities (media tool-use cache)
         :mime-types ,ogent-models--image-mime-types
         ;; models/overview latest-models table: "1M tokens"
         :context-window 1000000
         :description "Anthropic Claude Fable 5 - previous-generation long-running agents")
    (:id "claude-opus-5" :backend gptel-anthropic :endpoints (messages) :stream? t
         :capabilities (media tool-use cache)
         :mime-types ,ogent-models--image-mime-types
         ;; models/overview latest-models table: "1M tokens"
         :context-window 1000000
         :description "Anthropic Claude Opus 5 - previous-generation agentic coding")
    (:id "claude-opus-4-8" :backend gptel-anthropic :endpoints (messages) :stream? t
         :capabilities (media tool-use cache)
         :mime-types ,ogent-models--image-mime-types
         ;; models/overview latest-models table: "1M tokens"
         :context-window 1000000
         :description "Anthropic Claude Opus 4.8 - previous Opus generation")
    (:id "claude-sonnet-5" :backend gptel-anthropic :endpoints (messages) :stream? t
         :capabilities (media tool-use cache)
         :mime-types ,ogent-models--image-mime-types
         ;; models/overview latest-models table: "1M tokens"
         :context-window 1000000
         :description "Anthropic Claude Sonnet 5 - previous-generation balanced model")
    (:id "claude-sonnet-4-6" :backend gptel-anthropic :endpoints (messages) :stream? t
         :capabilities (media tool-use cache)
         :mime-types ,ogent-models--image-mime-types
         ;; models/overview past-models table: "1M tokens"
         :context-window 1000000
         :description "Anthropic Claude Sonnet 4.6 - previous balanced Claude model")
    (:id "claude-haiku-4-5-20251001" :backend gptel-anthropic :endpoints (messages) :stream? t
         :capabilities (media tool-use cache)
         :mime-types ,ogent-models--image-mime-types
         :aliases ("claude-haiku-4-5")
         ;; models/overview latest-models table: "200k tokens"
         :context-window 200000
         :description "Anthropic Claude Haiku 4.5 - previous-generation fast Claude model"))
  "List of model definitions used by ogent.
Each entry is a plist supporting at least :id, :backend, and :stream? keys.

Optional keys:
  :endpoints      - supported endpoint families: chat, responses, messages
  :tools-endpoints - endpoint families required when tools are enabled
  :preset         - gptel preset name to apply
  :description    - human-readable description
  :request-params - plist of extra request parameters merged into the
                    HTTP request body for this model, e.g.
                    (:reasoning (:effort \"high\")) for OpenAI Responses
                    or (:thinking (:type \"adaptive\")) for Anthropic
  :tools-request-params - plist of extra request parameters merged
                    over :request-params for requests that carry
                    function tools, e.g. (:reasoning_effort \"none\")
                    for the gpt-5.6 family, which the OpenAI
                    chat/completions endpoint rejects otherwise.
                    Applied per request by
                    `ogent-gptel-tool-request-params', never written
                    onto the shared gptel model symbol
  :capabilities   - list of gptel capability symbols to add to the
                    model, e.g. (cache)
  :mime-types     - media types to use when gptel has no list for the model
  :aliases        - list of alternative id strings that resolve to
                    this entry, e.g. (\"gpt-5.6\") for the official
                    OpenAI alias of gpt-5.6-sol
  :request-timeout - seconds of inactivity before the request watchdog
                    force-closes an in-flight request for this model,
                    overriding `ogent-ui-request-timeout'
  :max-retries    - maximum automatic retries for transient errors on
                    this model, overriding `ogent-provider-max-retries'
  :retry-base-delay - base backoff delay in seconds before the first
                    automatic retry of this model, overriding
                    `ogent-provider-retry-base-delay'
  :context-window - documented context window size in tokens, used as
                    the warn threshold for the token-budget preview.
                    Set only from provider documentation (cite the
                    source in a comment next to the value); leave the
                    key absent when the window is not documented, so
                    no warning ever rests on a fabricated limit"
  :type '(repeat (plist :options (:id :backend :preset :stream? :description
                                      :request-params :tools-request-params
                                      :capabilities :mime-types :aliases
                                      :request-timeout :max-retries
                                      :retry-base-delay :context-window)))
  :group 'ogent-models)

(defun ogent-models-all ()
  "Return every registered ogent model plist."
  (or ogent-model-registry
      (user-error "`ogent-model-registry' does not contain any models")))

(defun ogent-models-get (model-id)
  "Return the plist describing MODEL-ID, or nil if unknown.
MODEL-ID may also be one of an entry's :aliases (for example
\"gpt-5.6\" for gpt-5.6-sol); the canonical entry is returned."
  (or (seq-find (lambda (entry)
                  (string= (plist-get entry :id) model-id))
                ogent-model-registry)
      (seq-find (lambda (entry)
                  (member model-id (plist-get entry :aliases)))
                ogent-model-registry)))

(defun ogent-models-canonical-id (model-id)
  "Return the canonical id for MODEL-ID, resolving aliases.
Returns nil when MODEL-ID names no registered model."
  (when-let* ((entry (and model-id (ogent-models-get model-id))))
    (plist-get entry :id)))

(defun ogent-models-ensure (model-id)
  "Return MODEL-ID entry or signal a user error if missing."
  (or (ogent-models-get model-id)
      (user-error "Unknown ogent model: %s" model-id)))

(defun ogent-models-context-window (model)
  "Return MODEL's documented context window size in tokens, or nil.
MODEL is a model plist from `ogent-model-registry' or an id string
\(aliases resolve through `ogent-models-get').  A nil result means
the window is not documented for that model; callers must treat it
as unknown and never substitute a fabricated limit."
  (let ((entry (if (stringp model) (ogent-models-get model) model)))
    (plist-get entry :context-window)))

(defun ogent-models-apply-gptel-props (model)
  "Apply MODEL's request parameters and capabilities to its gptel symbol.
Merge capabilities and supply missing MIME types without replacing
gptel's own list.  Return the symbol."
  (let ((sym (intern (plist-get model :id))))
    (when-let* ((params (plist-get model :request-params)))
      (put sym :request-params params))
    (when-let* ((caps (plist-get model :capabilities)))
      (put sym :capabilities (cl-union caps (get sym :capabilities))))
    (when-let* ((types (plist-get model :mime-types))
                ((not (plist-member (symbol-plist sym) :mime-types))))
      (put sym :mime-types types))
    sym))

(defun ogent-models-default ()
  "Return the default model plist.
Falls back to the first registry entry if `ogent-default-model' is unset."
  (or (and ogent-default-model
           (ogent-models-get ogent-default-model))
      (car (ogent-models-all))))

(defun ogent-models-ids ()
  "Return a list of known model identifiers."
  (mapcar (lambda (entry) (plist-get entry :id))
          (ogent-models-all)))

;;; Model Roles
;;
;; Roles let different tasks run on different models, in the spirit of
;; oh-my-pi's model roles: `edit' requests can use a fast model while
;; `deep' work runs on the strongest one.  A role maps to a designator,
;; which is either a model id from `ogent-model-registry' or another
;; role symbol (an alias).  Unassigned roles fall back to the `default'
;; role, which resolves to `ogent-default-model'.

(defconst ogent-model-known-roles '(default fast deep edit codemap)
  "Built-in task roles that ogent features resolve models through.
`default' - interactive requests (dispatch, ask, zen)
`fast'    - low-latency, high-volume background work
`deep'    - hardest reasoning tasks
`edit'    - inline edit requests from `ogent-edit'
`codemap' - codemap generation tasks")

(defcustom ogent-model-roles
  '((fast . "gpt-6-luna")
    (deep . "claude-fable-5-2")
    (edit . "gpt-6.2-sol")
    (codemap . fast))
  "Alist mapping task roles to model designators.
Each value is a model id string from `ogent-model-registry' or
another role symbol, which makes the entry an alias (for example
\(codemap . fast)).  Roles missing from this alist resolve to the
`default' role, i.e. `ogent-default-model'.  Projects can shadow
entries with `ogent-project-model-roles' in `.ogent.el'."
  :type '(alist :key-type symbol
                :value-type (choice (string :tag "Model id")
                                    (symbol :tag "Alias role")))
  :group 'ogent-models)

(defconst ogent-models-org-property "OGENT_MODEL"
  "Org property that pins the model for a subtree.
The value is a model designator: a model id such as
\"claude-fable-5-2\" or an \"@role\" reference such as \"@deep\".
The property is inherited, so a file-level
`#+PROPERTY: OGENT_MODEL ...' line applies to the whole file and
deeper headings can override it.")

;; Org is a soft dependency here: the property lookup only runs inside
;; Org buffers, where these are guaranteed to be loaded.
(declare-function org-entry-get "org" (epom property &optional inherit literal-nil))

;; gptel session state, consulted for the effective model.
(defvar gptel-model)
(defvar gptel-backend)
(defvar ogent-models--selected-pair nil
  "Backend and model explicitly chosen in the dispatcher.")
(declare-function gptel--model-name "ext:gptel-request")

(defun ogent-models--role-alist ()
  "Return the effective role alist, project overrides first."
  (append ogent-project-model-roles ogent-model-roles))

(defun ogent-models-known-roles ()
  "Return every known role symbol, built-in roles first."
  (delete-dups
   (append (copy-sequence ogent-model-known-roles)
           (mapcar #'car (ogent-models--role-alist)))))

(defun ogent-models-role-designator (role)
  "Return the raw designator assigned to ROLE, or nil when unset."
  (cdr (assq role (ogent-models--role-alist))))

(defun ogent-models-resolve-role (role &optional strict)
  "Return the canonical model id that ROLE resolves to.
With STRICT, reject broken assignments instead of using the default.
Unassigned built-in roles still use the default model."
  (let ((roles (ogent-models--role-alist))
        (seen nil)
        (current role))
    (while (and current (symbolp current) (not (memq current seen)))
      (push current seen)
      (setq current (if (eq current 'default)
                        (plist-get (ogent-models-default) :id)
                      (alist-get current roles
                                 (and (memq current ogent-model-known-roles)
                                      'default)))))
    (or (and (stringp current) (ogent-models-canonical-id current))
        (and strict
             (ogent-gptel-selection-error "Invalid model assignment for @%s: %S"
                                          role current))
        (plist-get (ogent-models-default) :id))))

(defun ogent-models-resolve-designator (designator)
  "Return the canonical model id DESIGNATOR names, or nil.
DESIGNATOR is a model id or alias string, a role symbol, a bare
role name string, or an \"@role\" string such as \"@deep\".  nil
resolves to the `default' role.  Signal `ogent-selection-error' for
a broken role assignment."
  (cond
   ((null designator) (ogent-models-resolve-role 'default))
   ((symbolp designator)
    (if (memq designator (ogent-models-known-roles))
        (ogent-models-resolve-role designator t)
      (ogent-models-resolve-designator (symbol-name designator))))
   ((stringp designator)
    (let ((name (string-trim designator)))
      (cond
       ((string-prefix-p "@" name)
        ;; An explicit @role reference must name a known role: a typo
        ;; must not silently fall back to the default model.
        (let ((role-symbol (intern (substring name 1))))
          (and (memq role-symbol (ogent-models-known-roles))
               (ogent-models-resolve-role role-symbol t))))
       ((ogent-models-canonical-id name))
       ((memq (intern name) (ogent-models-known-roles))
        (ogent-models-resolve-role (intern name) t))
       (t nil))))))

(defun ogent-models-set-role (role designator)
  "Assign DESIGNATOR to ROLE in `ogent-model-roles'.
DESIGNATOR nil clears the assignment so ROLE falls back to the
`default' role.  Returns the updated alist."
  (setq ogent-model-roles (assq-delete-all role ogent-model-roles))
  (when designator
    (push (cons role designator) ogent-model-roles))
  ogent-model-roles)

(defun ogent-models-org-designator ()
  "Return the inherited `OGENT_MODEL' designator at point, or nil."
  (when (derived-mode-p 'org-mode)
    (let ((value (org-entry-get (point) ogent-models-org-property t)))
      (and value
           (not (string-empty-p (string-trim value)))
           (string-trim value)))))

(defun ogent-models--session-pair ()
  "Return the backend and model selected locally or in the dispatcher."
  (let ((backend (bound-and-true-p gptel-backend))
        (model (bound-and-true-p gptel-model)))
    (cond
     ((and (local-variable-p 'gptel-backend) (or backend model))
      (cons backend model))
     ((and ogent-models--selected-pair
           (eq backend (car ogent-models--selected-pair))
           (equal model (cdr ogent-models--selected-pair)))
      ogent-models--selected-pair))))

(defun ogent-models--session-id ()
  "Return the registered session id or an explicitly paired gptel model."
  (when (boundp 'gptel-model)
    (let* ((raw gptel-model)
           (name (cond
                  ((null raw) nil)
                  ((stringp raw) raw)
                  ((fboundp 'gptel--model-name) (gptel--model-name raw))
                  ((symbolp raw) (symbol-name raw))
                  (t raw))))
      (and (stringp name)
           (or (ogent-models-canonical-id name)
               (and (ogent-models--session-pair) name))))))

(defun ogent-models-effective (&optional role no-session)
  "Return a cons (MODEL-ID . SOURCE) for a ROLE request at point.
SOURCE names the layer that decided: `org-property', `role',
`session', `project', or `default'.  Resolution order:
1. the inherited `OGENT_MODEL' Org property at point
2. ROLE's assignment from `ogent-models-role-designator'
   (skipped for the `default' role)
3. the registered session model or explicitly selected backend and model
4. the buffer-local project model from `.ogent.el'
5. `ogent-default-model'
When NO-SESSION is non-nil, layer 3 is skipped so resolution only
considers declared state; declarative callers such as Org Babel
use this to stay reproducible."
  (let ((role (or role 'default)))
    (or (when-let* ((designator (ogent-models-org-designator)))
          (cons (or (ogent-models-resolve-designator designator)
                    (ogent-gptel-selection-error "Invalid OGENT_MODEL: %s"
                                                 designator))
                'org-property))
        (and (not (eq role 'default))
             (or (assq role (ogent-models--role-alist))
                 (not (memq role ogent-model-known-roles)))
             (cons (ogent-models-resolve-role role t) 'role))
        (and (not no-session)
             (when-let* ((id (ogent-models--session-id)))
               (cons id 'session)))
        (when-let* ((id ogent-project-model))
          (cons (or (and (stringp id) (ogent-models-canonical-id id))
                    (ogent-gptel-selection-error "Invalid project model: %s"
                                                 id))
                'project))
        (cons (plist-get (ogent-models-default) :id) 'default))))

(defun ogent-models-effective-id (&optional role no-session)
  "Return the effective model id for a ROLE request at point.
NO-SESSION skips the gptel session layer, as in
`ogent-models-effective'."
  (car (ogent-models-effective role no-session)))

(defun ogent-models-request-model (id &optional no-session)
  "Return the model for ID, preserving its selected backend unless NO-SESSION."
  (let ((model (ogent-models-get id))
        (pair (unless no-session (ogent-models--session-pair))))
    (if (and pair
             (or (not (cdr pair))
                 (equal (or (plist-get model :id) id) (ogent-models--session-id))))
        (let* ((backend (car pair))
               (raw (and (cdr pair) (ogent-gptel-model-display-name (cdr pair))))
               (selection (or (copy-sequence model)
                              (list :id id :backend (type-of backend) :stream? t))))
          (when (and raw (not (equal raw (plist-get selection :id)))
                     (ogent-gptel-backend-lists-model-p backend raw))
            (plist-put selection :id raw))
          (plist-put selection :selected-backend backend))
      (ogent-models-ensure id))))

(defun ogent-models-effective-model (&optional role no-session)
  "Return the effective model plist for a ROLE request at point.
NO-SESSION skips the gptel session layer, as in
`ogent-models-effective'."
  (ogent-models-request-model (ogent-models-effective-id role no-session)
                              no-session))

;;; Preset Registry

(defconst ogent-default-presets
  '((:name ogent-code-review
           :spec (:description "Code review assistant"
                               :system "You are a code reviewer. Analyze the provided code for:
- Bugs and logic errors
- Security vulnerabilities
- Performance issues
- Code style and maintainability
- Missing error handling

Be specific and actionable. Reference line numbers when possible.
Prioritize issues by severity (critical, warning, suggestion).")
           :description "Code review: bugs, security, maintainability")

    (:name ogent-explain
           :spec (:description "Code explanation assistant"
                               :system "You are a code explainer. Your goal is to help developers understand code clearly.

When explaining code:
- Start with a high-level summary of what the code does
- Break down complex logic step by step
- Explain the 'why' behind design decisions when apparent
- Use analogies when helpful
- Point out any non-obvious patterns or idioms
- Keep explanations concise but thorough")
           :description "Explain code clearly with examples")

    (:name ogent-refactor
           :spec (:description "Refactoring assistant"
                               :system "You are a refactoring expert. Suggest improvements to make code:
- More readable and maintainable
- More efficient (when it matters)
- Better aligned with language idioms
- Easier to test

For each suggestion:
1. Explain what to change and why
2. Show the refactored code
3. Note any tradeoffs or considerations

Focus on practical improvements, not theoretical perfection.")
           :description "Suggest refactoring improvements"))
  "Default ogent presets shipped with the package.
These are merged with `ogent-preset-registry' when registering presets.")

(defcustom ogent-preset-registry nil
  "List of ogent-flavored preset definitions.
Each entry is a plist with at least :name (symbol) and :spec (plist).
The :spec is passed to `gptel-make-preset' when presets are registered.
You may also include :description for UI display.

Note: Default presets from `ogent-default-presets' are always included.
Use this variable to add custom presets or override defaults."
  :type '(repeat (plist :options (:name :spec :description)))
  :group 'ogent-models)

(defvar ogent--presets-registered nil
  "Non-nil once `ogent-register-presets' has been called.")

(declare-function gptel-make-preset "ext:gptel" (name &rest spec))
(defvar gptel-presets)  ; Forward declaration for gptel variable

(defun ogent--all-presets ()
  "Return all presets, combining defaults with user registry.
User presets in `ogent-preset-registry' override defaults with the same name."
  (let ((result (copy-sequence ogent-default-presets)))
    (dolist (entry ogent-preset-registry)
      (let* ((name (plist-get entry :name))
             (existing (seq-position result name
                                     (lambda (e n) (eq (plist-get e :name) n)))))
        (if existing
            (setf (nth existing result) entry)
          (push entry result))))
    result))

(defun ogent-register-presets ()
  "Register all presets with gptel.
Includes both `ogent-default-presets' and `ogent-preset-registry'.
Safe to call multiple times; only registers once."
  (unless ogent--presets-registered
    (when (fboundp 'gptel-make-preset)
      (dolist (entry (ogent--all-presets))
        (let ((name (plist-get entry :name))
              (spec (plist-get entry :spec)))
          (when (and name spec)
            (apply #'gptel-make-preset name spec)))))
    (setq ogent--presets-registered t)))

(defun ogent-presets-available ()
  "Return a list of available preset names as strings.
Includes ogent defaults, user presets, and any defined in gptel."
  (ogent-register-presets)
  (let ((names nil))
    (dolist (entry (ogent--all-presets))
      (let ((name (plist-get entry :name)))
        (when name (push (symbol-name name) names))))
    (when (boundp 'gptel-presets)
      (dolist (entry gptel-presets)
        (when (symbolp (car entry))
          (let ((name (symbol-name (car entry))))
            (unless (member name names)
              (push name names))))))
    (nreverse names)))

(defun ogent-preset-get (name)
  "Return the preset plist for NAME (string or symbol), or nil."
  (let ((sym (if (symbolp name) name (intern name))))
    (or (seq-find (lambda (e) (eq (plist-get e :name) sym))
                  (ogent--all-presets))
        (when (boundp 'gptel-presets)
          (assq sym gptel-presets)))))

;;; Tool Registry

(defcustom ogent-tool-registry nil
  "List of tool definitions for ogent.
Each entry is a plist passed to `gptel-make-tool'.

Required keys:
  :name        - tool identifier (symbol, will be snake_cased for API)
  :function    - elisp function to execute
  :description - what the tool does (for LLM context)
  :args        - list of argument specs, each a plist with:
                 :name (string), :type (string), :description (string)
                 optional: :optional (boolean), :enum (list)

Optional keys:
  :category    - grouping (e.g., \"filesystem\", \"shell\", \"search\")
  :async       - if non-nil, function takes a callback as last arg
  :aliases     - vector/list of explicit alternative tool names
  :result-function - structured data function with native args and result args
  :result-async-function - callback-last function receiving data/error
  :result-args  - optional named pagination arguments for structured calls
  :confirm     - if non-nil, require user approval before execution
  :effects     - list of effect plists for policy and audit trails
  :include     - if non-nil, include tool results in response
  :boolean-representation - `json' preserves false sentinels for external tools

Example:
  (:name read-file
   :function ogent-tool--read-file
   :description \"Read contents of a file\"
   :args ((:name \"file_path\" :type \"string\"
           :description \"Absolute path to the file\"))
   :category \"filesystem\"
   :effects ((:kind read :target file :scope workspace :risk low))
   :confirm nil)"
  :type '(repeat plist)
  :group 'ogent-models)

(defcustom ogent-tools-enabled t
  "Whether to enable tool use in ogent sessions.
When t, all registered tools are available.
When nil, no tools are passed to the LLM.
Can also be a list of tool name symbols to enable specific tools.

This variable can be made buffer-local for per-session control."
  :type '(choice (const :tag "All tools" t)
                 (const :tag "No tools" nil)
                 (repeat :tag "Specific tools" symbol))
  :group 'ogent-models)

(declare-function gptel-make-tool "ext:gptel-request")
(defvar gptel-tools)
(defvar gptel-use-tools)

(defun ogent-tool-spec-confirm-p (spec)
  "Return non-nil when SPEC's tool must be confirmed before running.
A tool requires confirmation when its registry entry declares
`:confirm' non-nil, or when its declared `:effects' meet the
approval threshold (see `ogent-tool-effects-approval-required-p').
This is the single source of truth bridged into gptel so that
gptel-native tool execution honors the same policy as ogent's own
approval path."
  (or (plist-get spec :confirm)
      (and (plist-member spec :effects)
           (ogent-tool-effects-approval-required-p
            (plist-get spec :effects)))))

(defvar ogent--tools-registered nil
  "Alist mapping tool names (symbols) to gptel tool objects.")

(defvar ogent--tool-specs-registered nil
  "Snapshots of specs used to build registered gptel tools.")
(defvar ogent--tool-formats-registered nil
  "Alist of result formats captured by registered gptel tools.")
(defvar gptel--known-tools)

(defun ogent-unregister-tool (name)
  "Remove NAME from ogent and gptel caches."
  (setq ogent--tools-registered (assq-delete-all name ogent--tools-registered)
        ogent--tool-specs-registered (assq-delete-all name ogent--tool-specs-registered))
  (setq ogent--tool-formats-registered (assq-delete-all name ogent--tool-formats-registered))
  (when (boundp 'gptel--known-tools)
    (dolist (category gptel--known-tools)
      (setcdr category (assoc-delete-all (symbol-name name) (cdr category))))))

(defun ogent-register-tools ()
  "Register all tools in `ogent-tool-registry' with gptel.
Returns the list of registered tool objects."
  (when (and (fboundp 'gptel-make-tool) ogent-tool-registry)
    (dolist (entry (copy-sequence ogent--tools-registered))
      (unless (ogent-tool-spec-get (car entry)) (ogent-unregister-tool (car entry))))
    (dolist (spec ogent-tool-registry)
      (let* ((name (plist-get spec :name))
             (existing (assq name ogent--tools-registered)))
        (unless (and existing
                     (eq ogent-tools-result-format (cdr (assq name ogent--tool-formats-registered)))
                     (ogent-tool-execution-snapshot-equal-p
                      spec (cdr (assq name ogent--tool-specs-registered))))
          (ogent-unregister-tool name)
          (let ((tool (apply #'gptel-make-tool
                             :name (symbol-name name)
                             :function (ogent-tool-execution-wrapper spec ogent-tools-result-format)
                             :description (concat (plist-get spec :description)
                                                  (when (eq ogent-tools-result-format 'json)
                                                    " Returns JSON status/data/error/next. Follow next.tool and next.args to continue; snapshots identify consistent pages."))
                             :args (ogent-tool-execution-copy-data
                                    (append (plist-get spec :args)
                                            (when (eq ogent-tools-result-format 'json)
                                              (plist-get spec :result-args))))
                             ;; Always pass :confirm so gptel-native
                             ;; execution prompts for risky tools; a
                             ;; missing flag would let gptel auto-run
                             ;; them.  See `ogent-tool-spec-confirm-p'.
                             :confirm (and (ogent-tool-spec-confirm-p spec) t)
                             (append
                              (when (plist-member spec :category)
                                (list :category (plist-get spec :category)))
                              (when (plist-member spec :async)
                                (list :async (plist-get spec :async)))
                              (when (plist-member spec :include)
                                (list :include (plist-get spec :include)))))))
            (push (cons name (ogent-tool-execution-snapshot spec))
                  ogent--tool-specs-registered)
            (push (cons name tool) ogent--tools-registered)
            (push (cons name ogent-tools-result-format) ogent--tool-formats-registered))))))
  (unless ogent-tool-registry
    (dolist (entry (copy-sequence ogent--tools-registered))
      (ogent-unregister-tool (car entry))))
  ogent--tools-registered)

(defun ogent-tool-get (name)
  "Return the gptel tool object for NAME (symbol or string), or nil."
  (ogent-register-tools)
  (cdr (assq (ogent-tool--name-symbol name) ogent--tools-registered)))

(defun ogent-tool-ensure (name)
  "Return the registered tool for NAME, or signal a corrective error."
  (or (ogent-tool-get name)
      (if (ogent-tool-spec-get name)
          (user-error "Tool %s is registered but unavailable; load gptel and call ogent-register-tools" name)
        (user-error "%s" (ogent-tool-contract-name-hint
                          name (mapcar (lambda (spec) (plist-get spec :name))
                                       ogent-tool-registry))))))

(defun ogent-tools-all ()
  "Return all registered tool objects as a list."
  (ogent-register-tools)
  (mapcar #'cdr ogent--tools-registered))

(defun ogent-tools-enabled-list ()
  "Return the tools enabled for the pending request or current project."
  (let* ((entry (assq 'ogent-tools-enabled ogent-gptel--tool-settings))
         (tools (if entry (cdr entry) (ogent-presets-effective-tools))))
    (cond
     ((null tools) nil)
     ((eq tools t) (ogent-tools-all))
     ((listp tools) (mapcar #'ogent-tool-ensure tools))
     (t (user-error "Invalid ogent-tools-enabled; use t, nil, or a list of registered tool names")))))

(defun ogent-tool-spec-get (name)
  "Return the tool spec plist for NAME (symbol or string) from the registry."
  (let ((canonical (ogent-tool--name-symbol name)))
    (seq-find (lambda (spec) (eq (plist-get spec :name) canonical))
              ogent-tool-registry)))

(provide 'ogent-models)

;;; ogent-models.el ends here
