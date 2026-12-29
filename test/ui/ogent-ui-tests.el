;;; ogent-ui-tests.el --- Tests for ogent UI layer -*- lexical-binding: t; -*-

(require 'ogent-test-helper)
(require 'ogent-ui)
(require 'ogent-context)
(require 'ogent-tools)
(require 'ogent-edit-format)
(require 'ogent-analytics)
(require 'cl-lib)

(defvar ogent-ui-tests--backend nil
  "Backend placeholder for ogent-ui backend resolution tests.")

(defvar gptel-testbackend nil
  "Dummy gptel backend binding for ogent-ui tests.")

(defvar ogent-zen-mode)
(defvar gptel-backend)
(defvar gptel-model)
(defvar gptel-cache)
(defvar gptel--known-backends)
(defvar gptel-request--handlers)
(defvar gptel-confirm-tool-calls)

(cl-defstruct (ogent-ui-test-provider
               (:constructor ogent-ui-test-provider-create))
  "Dummy backend type for backend resolution tests.")

(ert-deftest ogent-ui-format-context-includes-missing ()
  "Format string contains handles and missing metadata."
  (ogent-test-with-fixture "data/fixture.org"
                           (lambda ()
                             (goto-char (point-min))
                             (search-forward "Root Overview")
                             (org-back-to-heading t)
                             (let* ((context (ogent-context-build))
                                    (summary (ogent-ui--format-context context)))
                               (should (string-match-p "Handles: details-block" summary))
                               (should (string-match-p "missing-note (missing)" summary))))))

(ert-deftest ogent-request-streams-via-gptel ()
  "ogent-request uses gptel and streams response with nested headline structure."
  (ogent-test-with-fixture "data/fixture.org"
                           (lambda ()
                             (goto-char (point-min))
                             (search-forward "Details Block")
                             (org-back-to-heading t)
                             (let ((captured nil)
                                   (_ogent-ui--selected-models '("gpt-4o-mini")))
                               (cl-letf (((symbol-function 'gptel-request)
                                          (lambda (prompt &rest args)
                                            (setq captured (list :prompt prompt
                                                                 :args args
                                                                 :backend gptel-backend
                                                                 :model gptel-model))
                                            (when-let ((callback (plist-get args :callback)))
                                              (funcall callback "Hello world" nil)
                                              (funcall callback nil '(:done t)))
                                            'mock-request)))
                                 (ogent-request "Test prompt" '("gpt-4o-mini"))
                                 (should (string-match-p "Test prompt"
                                                         (plist-get captured :prompt)))
                                 (should (string-match-p "# Resolved @handles"
                                                         (plist-get captured :prompt)))
                                 (should (string-match-p "Final supporting text"
                                                         (plist-get captured :prompt)))
                                 (should (eq (plist-get captured :backend) 'gptel-openai))
                                 (should (equal (plist-get captured :model) "gpt-4o-mini"))
                                 (save-excursion
                                   (goto-char (point-min))
                                   ;; Request headline is a child of Details Block.
                                   (search-forward "*** Request: Test prompt")
                                   ;; The src block should be under the Request headline
                                   (search-forward "#+begin_src text :model gpt-4o-mini")
                                   (search-forward "#+end_src")
                                   ;; Response streams under the nested Response child.
                                   (search-forward "**** Response")
                                   (search-forward "Hello world")))))))

(ert-deftest ogent-ui-send-request-binds-gptel-cache-and-model-props ()
  "Sending binds `gptel-cache' and surfaces registry props on the symbol."
  (ogent-test-with-fixture "data/fixture.org"
                           (lambda ()
                             (goto-char (point-min))
                             (search-forward "Details Block")
                             (org-back-to-heading t)
                             (let ((sym (intern "ogent-test-cache-model"))
                                   (ogent-gptel-cache '(message system))
                                   (ogent-model-registry
                                    '((:id "ogent-test-cache-model"
                                           :backend gptel-openai :stream? t
                                           :request-params (:reasoning_effort "high")
                                           :capabilities (cache))))
                                   (captured-cache 'unset))
                               (unwind-protect
                                   (progn
                                     (cl-letf (((symbol-function 'gptel-request)
                                                (lambda (_prompt &rest args)
                                                  (setq captured-cache gptel-cache)
                                                  (when-let ((callback (plist-get args :callback)))
                                                    (funcall callback "ok" nil)
                                                    (funcall callback nil '(:done t)))
                                                  'mock-request)))
                                       (ogent-request "Cache prompt" '("ogent-test-cache-model"))
                                       (should (equal captured-cache '(message system)))
                                       (should (equal (get sym :request-params)
                                                      '(:reasoning_effort "high")))
                                       (should (memq 'cache (get sym :capabilities)))))
                                 (put sym :request-params nil)
                                 (put sym :capabilities nil))))))


(ert-deftest ogent-ui-send-request-enables-tools-for-workspace-intent ()
  "Workspace-inspection context enables tools without forcing an infinite loop."
  (let (captured-use captured-tools)
    (with-temp-buffer
      (org-mode)
      (let ((request (make-ogent-ui-request
                      :id "workspace-tools"
                      :model '(:id "m" :backend gptel-openai :stream? nil)
                      :context '(:root nil
                                       :workspace-root "/tmp/"
                                       :workspace-tool-intent t)
                      :prompt "Look in the repo"
                      :buffer (current-buffer))))
        (cl-letf (((symbol-function 'ogent-ui--ensure-gptel)
                   (lambda () nil))
                  ((symbol-function 'ogent-ui--resolve-backend)
                   (lambda (_model) 'backend))
                  ((symbol-function 'gptel-backend-p)
                   (lambda (_backend) t))
                  ((symbol-function 'ogent-tools-enabled-list)
                   (lambda () '(read-file grep glob)))
                  ((symbol-function 'ogent-models-apply-gptel-props)
                   (lambda (_model) nil))
                  ((symbol-function 'gptel-request)
                   (lambda (_prompt &rest _args)
                     (setq captured-use gptel-use-tools)
                     (setq captured-tools gptel-tools)
                     'mock-handle)))
          (ogent-ui--send-request request))))
    (should (eq captured-use t))
    (should (equal captured-tools '(read-file grep glob)))))

(ert-deftest ogent-ui-dispatch-toggle-restores-restricted-tools ()
  "Restore each buffer's tool selection after disabling tools."
  (with-temp-buffer
    (setq-local ogent-tools-enabled '(read-file grep))
    (ogent--toggle-tools)
    (should-not ogent-tools-enabled)
    (with-temp-buffer
      (setq-local ogent-tools-enabled t)
      (ogent--toggle-tools)
      (should-not ogent-tools-enabled)
      (ogent--toggle-tools)
      (should (eq ogent-tools-enabled t)))
    (ogent--toggle-tools)
    (should (equal ogent-tools-enabled '(read-file grep)))))

(ert-deftest ogent-ui-dispatch-falls-back-from-unregistered-gptel-model ()
  "Dispatching without explicit models uses `ogent-default-model' when gptel is stale."
  (ogent-test-with-fixture "data/fixture.org"
                           (lambda ()
                             (goto-char (point-min))
                             (search-forward "Details Block")
                             (org-back-to-heading t)
                             (let ((ogent-default-model "gpt-5.5")
                                   (ogent-model-registry
                                    '((:id "gpt-5.5" :backend gptel-openai :stream? t)))
                                   (gptel-model "gpt-4o")
                                   (captured-model nil))
                               (cl-letf (((symbol-function 'gptel-request)
                                          (lambda (_prompt &rest args)
                                            (setq captured-model gptel-model)
                                            (when-let ((callback (plist-get args :callback)))
                                              (funcall callback "ok" nil)
                                              (funcall callback nil '(:done t)))
                                            'mock-request)))
                                 (ogent-request "Prompt")
                                 (should (equal captured-model "gpt-5.5"))
                                 (save-excursion
                                   (goto-char (point-min))
                                   (should (search-forward "#+begin_src text :model gpt-5.5" nil t))))))))

(ert-deftest ogent-ui-dispatch-preserves-selected-provider ()
  "Send a shared model to the selected endpoint despite a registry default."
  (with-temp-buffer
    (org-mode)
    (insert "* Project\n")
    (let ((ogent-ui-tests--backend (ogent-ui-test-provider-create))
          (chosen (ogent-ui-test-provider-create))
          (ogent-model-registry '((:id "shared" :backend ogent-ui-tests--backend)))
          (ogent-ui--selected-models nil)
          (ogent-models--selected-pair nil)
          (gptel-model nil)
          (gptel-backend nil)
          (ogent-tools-enabled nil)
          sent)
      (cl-letf (((symbol-function 'gptel-backend-p) #'ogent-ui-test-provider-p)
                ((symbol-function 'gptel-backend-models) (lambda (_) '(shared)))
                ((symbol-function 'gptel-request)
                 (lambda (_prompt &rest args)
                   (setq sent (cons gptel-backend gptel-model))
                   (funcall (plist-get args :callback) t nil))))
        (transient-infix-set
         (ogent-provider-variable :command 'ogent--infix-provider
                                  :variable 'gptel-backend :model 'gptel-model
                                  :set-value #'ogent--set-with-scope
                                  :key "m" :reader #'ogent--read-provider)
         (list chosen 'shared))
        (ogent--send-with-current-model "Explain")
        (should (eq (car sent) chosen))
        (should (equal (cdr sent) "shared"))
        (should-not (plist-member (car ogent-model-registry) :selected-backend))))))

(ert-deftest ogent-ui-dispatch-preserves-source-policy-in-companion ()
  "Carry an unregistered local pair and tool policy into a fresh companion."
  (with-temp-buffer
    (let ((ogent-ui-tests--backend (ogent-ui-test-provider-create))
          (chosen (ogent-ui-test-provider-create))
          (ogent-model-registry '((:id "registered" :backend ogent-ui-tests--backend)))
          (ogent-ui--selected-models nil)
          (gptel-tools '(ambient))
          sent companion)
      (setq-local gptel-backend chosen
                  gptel-model 'local-model
                  ogent-tools-enabled '(probe)
                  ogent-tool-require-approval t
                  ogent-tool-allow-list '("probe"))
      (unwind-protect
          (cl-letf (((symbol-function 'ogent-companion-display-buffer)
                     (lambda (buffer) (setq companion buffer)))
                    ((symbol-function 'gptel-backend-p) #'ogent-ui-test-provider-p)
                    ((symbol-function 'gptel-backend-models)
                     (lambda (_) '(registered local-model)))
                    ((symbol-function 'ogent-tools-enabled-list)
                     (lambda () ogent-tools-enabled))
                    ((symbol-function 'gptel-request)
                     (lambda (_prompt &rest args)
                       (setq sent (list (current-buffer) gptel-backend gptel-model
                                        gptel-use-tools gptel-tools
                                        ogent-tool-require-approval ogent-tool-allow-list))
                       (funcall (plist-get args :callback) t nil))))
            (should (equal (ogent-models-effective) '("local-model" . session)))
            (ogent-request "Explain")
            (should (buffer-live-p companion))
            (should (eq (car sent) companion))
            (should (eq (cadr sent) chosen))
            (should (equal (cddr sent) '("local-model" t (probe) t ("probe"))))
            (setq-local ogent-tools-enabled nil)
            (ogent--send-with-current-model "Tools disabled")
            (should (eq (cadr sent) chosen))
            (should-not (nth 3 sent))
            (should-not (nth 4 sent))
            (ogent-request "Override" '("registered"))
            (should (eq (cadr sent) ogent-ui-tests--backend))
            (should (equal (nth 2 sent) "registered"))
            (with-current-buffer companion
              (should-not (local-variable-p 'ogent-tools-enabled))
              (should-not (local-variable-p 'ogent-tool-allow-list))))
        (when (buffer-live-p companion) (kill-buffer companion))))))

(ert-deftest ogent-ui-always-allow-persists-across-tool-invocations ()
  "Save an approval in the source list and consult it on the next tool."
  (dolist (local '(t nil))
    (let ((ogent-tool-allow-list '("baseline"))
          (ogent-tool--denied-tools nil)
          (ogent-tool-require-approval t)
          (ogent-tool-registry nil)
          (prompts 0) saved)
      (with-temp-buffer
        (when local (setq-local ogent-tool-allow-list '("local")))
        (let ((settings (ogent-ui--tool-settings)))
          (with-temp-buffer
            (setq-local ogent-tool-allow-list '("companion"))
            (cl-letf (((symbol-function 'ogent-tool--prompt-approval)
                       (lambda (&rest _) (cl-incf prompts) 'always))
                      ((symbol-function 'customize-save-variable)
                       (lambda (variable value)
                         (setq saved value)
                         (set-default variable value))))
              (dotimes (_ 2)
                (should (eq 'approved
                            (ogent-gptel--call-with-tool-settings
                             settings #'ogent-tool-approval-check "probe" nil)))))
            (should (equal ogent-tool-allow-list '("companion")))))
        (should (= prompts 1))
        (should (equal ogent-tool-allow-list
                       (if local '("probe" "local") '("probe" "baseline"))))
        (should (equal saved (unless local '("probe" "baseline")))))
      (when local (should (equal ogent-tool-allow-list '("baseline")))))))

(ert-deftest ogent-ui-async-confirmation-uses-source-policy ()
  "Apply source policy in the companion when gptel enters its TOOL state."
  (with-temp-buffer
    (setq-local gptel-confirm-tool-calls t ogent-tools-enabled '(probe))
    (let* ((companion (ogent-companion-get-or-create))
           (ogent-model-registry '((:id "fixture" :backend gptel-openai)))
           (ogent-ui-request-timeout nil)
           decision handlers callback
           (check (lambda (_fsm)
                    (with-current-buffer companion
                      (setq decision (list gptel-confirm-tool-calls
                                           ogent-tools-enabled
                                           (functionp ogent-tool-execution-start-function))))))
           (gptel-request--handlers (list (list 'TOOL check))))
      (unwind-protect
          (progn
            (with-current-buffer companion
              (setq-local gptel-confirm-tool-calls nil ogent-tools-enabled nil))
            (cl-letf (((symbol-function 'ogent-companion-display-buffer) #'ignore)
                      ((symbol-function 'ogent-tools-enabled-list)
                       (lambda () ogent-tools-enabled))
                      ((symbol-function 'gptel-make-fsm)
                       (lambda (&rest options) (plist-get options :handlers)))
                      ((symbol-function 'gptel-request)
                       (lambda (_prompt &rest args)
                         (setq callback (plist-get args :callback)
                               handlers (plist-get args :fsm)))))
              (ogent-request "Explain" '("fixture")))
            ;; Enter TOOL only after the original send bindings have unwound.
            (should (eq (cadr (assq 'TOOL gptel-request--handlers)) check))
            (funcall (cadr (assq 'TOOL handlers)) nil)
            (should (equal decision '(t (probe) t)))
            (should-not (buffer-local-value 'gptel-confirm-tool-calls companion))
            (should-not (buffer-local-value 'ogent-tools-enabled companion))
            (funcall callback t nil))
        (kill-buffer companion)))))

(ert-deftest ogent-ui-background-send-preserves-focus-and-dispatch-options ()
  "Keep the source selected while sending its preset and template."
  (save-window-excursion
    (with-temp-buffer
      (switch-to-buffer (current-buffer))
      (let ((source (current-buffer))
            (window (selected-window))
            (ogent-ui--selected-models '("gpt-4o-mini"))
            (ogent-ui--selected-preset "coding")
            (ogent-ui--selected-templates '("instructions"))
            (ogent-tools-enabled nil)
            companion wire)
        (unwind-protect
            (cl-letf (((symbol-function 'ogent-companion-display-buffer)
                       (lambda (buffer)
                         (setq companion buffer)
                         (select-window (split-window-right))
                         (set-window-buffer (selected-window) buffer)))
                      ((symbol-function 'ogent-prompt-compose-with-params)
                       (lambda (ids &rest _)
                         (should (equal ids '("instructions")))
                         "Be concise."))
                      ((symbol-function 'gptel-request)
                       (lambda (prompt &rest args)
                         (setq wire prompt)
                         (funcall (plist-get args :callback) t nil))))
              (let ((request (ogent--send-with-current-model "Explain")))
                (should (eq (selected-window) window))
                (should (eq (window-buffer) source))
                (should (eq (current-buffer) source))
                (should (eq (ogent-ui-request-buffer request) companion))
                (should (equal (ogent-ui-request-preset request) "coding"))
                (should (string-search "Be concise.\n\nExplain" wire))))
          (when (buffer-live-p companion) (kill-buffer companion)))))))

(ert-deftest ogent-ui-dispatch-routes-listed-model-through-proxy ()
  "Use the advertised alias or canonical name on a selected proxy."
  (dolist (listed '(claude-proxy claude-canonical))
    (with-temp-buffer
      (org-mode)
      (insert "* Project\n")
      (let ((chosen (ogent-ui-test-provider-create))
            (ogent-model-registry
             '((:id "claude-canonical" :aliases ("claude-proxy")
                    :backend gptel-anthropic :endpoints (messages))))
            (ogent-tools-enabled nil)
            sent)
        (setq-local gptel-backend chosen gptel-model 'claude-proxy)
        (cl-letf (((symbol-function 'gptel-backend-p) #'ogent-ui-test-provider-p)
                  ((symbol-function 'gptel-backend-models) (lambda (_) (list listed)))
                  ((symbol-function 'ogent-gptel-endpoint) (lambda (_) 'chat))
                  ((symbol-function 'gptel-request)
                   (lambda (_prompt &rest args)
                     (should-not (plist-member args :ogent-model))
                     (setq sent (cons gptel-backend gptel-model))
                     (funcall (plist-get args :callback) t nil))))
          (ogent-request "Explain")
          (should (eq (car sent) chosen))
          (should (equal (cdr sent) (symbol-name listed)))
          (should (equal (plist-get (car ogent-model-registry) :id)
                         "claude-canonical")))))))

(ert-deftest ogent-ui-listed-model-retains-native-tool-restrictions ()
  "Keep Responses-only tool requirements on a selected Chat endpoint."
  (let* ((backend (ogent-ui-test-provider-create))
         (model (list :id "shared" :selected-backend backend
                      :endpoints '(chat responses) :tools-endpoints '(responses)))
         (gptel-use-tools t)
         (gptel-tools '(probe)))
    (cl-letf (((symbol-function 'gptel-backend-p) #'ogent-ui-test-provider-p)
              ((symbol-function 'gptel-backend-models) (lambda (_) '(shared)))
              ((symbol-function 'ogent-gptel-endpoint) (lambda (_) 'chat)))
      (should-error (ogent-gptel-validate-endpoint model backend) :type 'ogent-selection-error))))

(ert-deftest ogent-ui-dispatch-extends-compatible-backend-before-send ()
  "Add the canonical registry model to a matching backend before dispatch."
  (with-temp-buffer
    (org-mode)
    (insert "* Project\n")
    (let ((chosen (ogent-ui-test-provider-create))
          (ogent-model-registry
           '((:id "new-model" :aliases ("new-alias") :backend ogent-ui-test-provider)))
          (ogent-tools-enabled nil)
          (models '(old-model))
          sent)
      (setq-local gptel-backend chosen gptel-model 'new-alias)
      (cl-letf (((symbol-function 'gptel-backend-p) #'ogent-ui-test-provider-p)
                ((symbol-function 'gptel-backend-models) (lambda (_) models))
                ((symbol-function 'ogent-gptel--set-backend-models)
                 (lambda (target updated)
                   (should (eq target chosen))
                   (setq models updated)))
                ((symbol-function 'gptel-request)
                 (lambda (_prompt &rest args)
                   (setq sent (list gptel-backend gptel-model models))
                   (funcall (plist-get args :callback) t nil))))
        (ogent-request "Explain")
        (should (equal sent (list chosen "new-model" '(old-model new-model))))))))

(ert-deftest ogent-ui-dispatch-rejects-invalid-provider-pairs ()
  "Reject missing, incompatible and unsupported selections without sending."
  (with-temp-buffer
    (org-mode)
    (insert "* Project\n")
    (let ((ogent-ui-tests--backend (ogent-ui-test-provider-create))
          (ogent-model-registry '((:id "shared" :backend ogent-ui-tests--backend)))
          (ogent-tools-enabled nil)
          (ogent-ui--error-history nil)
          sent)
      (setq-local gptel-model 'shared)
      (cl-letf (((symbol-function 'gptel-backend-p)
                 (lambda (backend) (or (ogent-ui-test-provider-p backend)
                                       (eq backend 'incompatible))))
                ((symbol-function 'gptel-backend-models) (lambda (_) '(other)))
                ((symbol-function 'ogent-ui--update-error-buffer) #'ignore)
                ((symbol-function 'gptel-request) (lambda (&rest _) (setq sent t))))
        (let ((gptel-testbackend (ogent-ui-test-provider-create)))
          (dolist (backend (list nil 'unresolved 'incompatible gptel-testbackend))
            (setq-local gptel-backend backend
                        gptel-model (if (eq backend gptel-testbackend) 'unknown 'shared))
            (should-error (ogent-gptel-resolve-backend (ogent-models-effective-model))
                          :type 'user-error)
            (let ((request (ogent-request "Explain")))
              (should (eq (ogent-ui-request-status request) 'error))
              (should (string-prefix-p "Selected backend"
                                       (plist-get (car ogent-ui--error-history) :error)))
              (should-not sent))))))))

(ert-deftest ogent-ui-dispatch-honors-inherited-model-property ()
  "An OGENT_MODEL property on an ancestor overrides the session model."
  (ogent-test-with-fixture "data/fixture.org"
                           (lambda ()
                             ;; Pin the model on the level-1 ancestor...
                             (goto-char (point-min))
                             (search-forward "Root Overview")
                             (org-back-to-heading t)
                             (org-entry-put (point) "OGENT_MODEL" "claude-pinned")
                             ;; ...and dispatch from a level-3 descendant.
                             (search-forward "Deep Note")
                             (org-back-to-heading t)
                             (let ((ogent-default-model "gpt-5.5")
                                   (ogent-model-registry
                                    '((:id "gpt-5.5" :backend gptel-openai :stream? t)
                                      (:id "claude-pinned" :backend gptel-openai :stream? t)))
                                   (gptel-model "gpt-5.5")
                                   (captured-model nil))
                               (cl-letf (((symbol-function 'gptel-request)
                                          (lambda (_prompt &rest args)
                                            (setq captured-model gptel-model)
                                            (when-let ((callback (plist-get args :callback)))
                                              (funcall callback "ok" nil)
                                              (funcall callback nil '(:done t)))
                                            'mock-request)))
                                 (ogent-request "Prompt")
                                 (should (equal captured-model "claude-pinned")))))))

(ert-deftest ogent-ui-tool-use-waits-for-gptel-continuation ()
  "A tool-use turn stays open until gptel streams the post-tool answer."
  (ogent-test-with-fixture "data/fixture.org"
                           (lambda ()
                             (goto-char (point-min))
                             (search-forward "Details Block")
                             (org-back-to-heading t)
                             (let ((manual-tool-handler-called nil))
                               (cl-letf (((symbol-function 'ogent-ui--handle-tool-calls)
                                          (lambda (&rest _)
                                            (setq manual-tool-handler-called t)
                                            (error "manual tool handler should not run")))
                                         ((symbol-function 'gptel-tool-name)
                                          (lambda (_tool) "glob"))
                                         ((symbol-function 'gptel-request)
                                          (lambda (_prompt &rest args)
                                            (when-let ((callback (plist-get args :callback)))
                                              (funcall callback nil
                                                       '(:tool-use ((:name "glob"
                                                                           :args (:pattern "**/*.el")))))
                                              (funcall callback
                                                       '(tool-result
                                                         (fake-tool
                                                          (:pattern "**/*.el")
                                                          "lisp/ui/ogent-ui.el"))
                                                       '(:tool-success t))
                                              (funcall callback "Final answer." nil)
                                              (funcall callback nil '(:done t)))
                                            'mock-request)))
                                 (ogent-request "Prompt" '("gpt-4o-mini"))
                                 (should-not manual-tool-handler-called)
                                 (save-excursion
                                   (goto-char (point-min))
                                   (should (search-forward "▶ glob: **/*.el" nil t))
                                   (should (search-forward "lisp/ui/ogent-ui.el" nil t))
                                   (should (search-forward "Final answer." nil t))))))))

(ert-deftest ogent-ui-nested-headline-structure ()
  "Verify nested headline structure under the active Org heading."
  (ogent-test-with-fixture "data/fixture.org"
                           (lambda ()
                             (goto-char (point-min))
                             (search-forward "Details Block")
                             (org-back-to-heading t)
                             (let ((ogent-ui--selected-models '("gpt-4o-mini")))
                               (cl-letf (((symbol-function 'gptel-request)
                                          (lambda (_prompt &rest args)
                                            (when-let ((callback (plist-get args :callback)))
                                              (funcall callback "Response text" nil)
                                              (funcall callback nil '(:done t)))
                                            'mock-request)))
                                 (ogent-request "This is a longer test prompt that should be truncated in the headline" 
                                                '("gpt-4o-mini"))
                                 (save-excursion
                                   (goto-char (point-min))
                                   ;; Request headline is a child of Details Block with a truncated prompt.
                                   (should (search-forward "*** Request: This is a longer test prompt that should be truncated in ..." nil t))
                                   ;; Src block should be directly under Request headline
                                   (should (search-forward "#+begin_src text :model gpt-4o-mini" nil t))
                                   (should (search-forward "# User Prompt" nil t))
                                   (should (search-forward "This is a longer test prompt that should be truncated in the headline" nil t))
                                   (should (search-forward "#+end_src" nil t))
                                   ;; Response should be nested under Request.
                                   (should (search-forward "**** Response" nil t))
                                   (should (search-forward "Response text" nil t))))))))

(ert-deftest ogent-ui-response-block-escapes-org-syntax-in-context ()
  "Prompt/context transcripts escape Org syntax that would split src blocks."
  (ogent-test-with-fixture "data/fixture.org"
                           (lambda ()
                             (goto-char (point-min))
                             (search-forward "Details Block")
                             (org-back-to-heading t)
                             (let* ((context (ogent-context-build-with-source
                                              (current-buffer) nil nil))
                                    (model '(:id "gpt-4o-mini"))
                                    (block (ogent-ui--create-response-block
                                            "Test prompt" context model))
                                    (block-start (plist-get block :block-start)))
                               (goto-char block-start)
                               (should (eq (org-element-type (org-element-context))
                                           'src-block))
                               (let ((block-end (save-excursion
                                                  (search-forward "#+end_src")
                                                  (point))))
                                 (goto-char block-start)
                                 (should (search-forward ",*** Deep Note" block-end t))
                                 (goto-char block-start)
                                 (should-not (search-forward "\n*** Deep Note"
                                                             block-end t)))))))

(ert-deftest ogent-ui-response-block-headline-is-single-line ()
  "Request headlines should not be split by multi-line prompts."
  (with-temp-buffer
    (org-mode)
    (insert "* Session\n")
    (goto-char (point-min))
    (let ((ogent-session-buffer-p nil))
      (ogent-ui--create-response-block
       "first line\nsecond line\n#+end_src\n* hostile"
       '(:root nil)
       '(:id "test-model"))
      (goto-char (point-min))
      (should (search-forward
               "* Request: first line"
               nil t))
      (should-not (search-forward "second line #+end_src * hostile" nil t))
      ;; The prompt is persisted in a single-line property drawer
      ;; directly under the headline (hostile newlines stay encoded).
      (forward-line 1)
      (should (looking-at-p ":PROPERTIES:"))
      (should (re-search-forward "^:END:\n" nil t))
      (should (looking-at-p "#\\+begin_src text")))))

(ert-deftest ogent-ui-ensure-gptel-loads-required-backends ()
  "ogent-ui--ensure-gptel requires gptel plus declared backend features."
  (let ((requested '()))
    (cl-letf (((symbol-function 'require)
               (lambda (feature &optional _filename _noerror)
                 (push feature requested)
                 t))
              ((symbol-function 'display-warning) (lambda (&rest _) nil))
              (ogent-gptel-required-features '(foo bar)))
      (ogent-ui--ensure-gptel))
    (should (equal (nreverse requested) '(gptel foo bar)))))

(ert-deftest ogent-ui-resolve-backend-function ()
  "Backend resolution supports function backends."
  (should (eq (ogent-ui--resolve-backend '(:backend (lambda () 'backend)))
              'backend)))

(ert-deftest ogent-ui-resolve-backend-symbol ()
  "Backend resolution returns bound symbol value."
  (let ((ogent-ui-tests--backend 'backend-object))
    (should (eq (ogent-ui--resolve-backend
                 '(:backend ogent-ui-tests--backend))
                'backend-object))))

(ert-deftest ogent-ui-resolve-backend-symbol-current-provider ()
  "Backend resolution can use the current gptel backend provider object."
  (let ((gptel-backend (ogent-ui-test-provider-create)))
    (should (eq (ogent-ui--resolve-backend '(:backend ogent-ui-test-provider))
                gptel-backend))))

(ert-deftest ogent-ui-resolve-backend-symbol-known-provider ()
  "Backend resolution can use a matching known gptel backend provider."
  (let* ((backend (ogent-ui-test-provider-create))
         (gptel--known-backends `(("Audit" . ,backend))))
    (should (eq (ogent-ui--resolve-backend '(:backend ogent-ui-test-provider))
                backend))))

(ert-deftest ogent-ui-resolve-backend-string-bound ()
  "Backend resolution handles string backend with bound gptel-* symbol."
  (let ((gptel-testbackend 'backend-object))
    (should (eq (ogent-ui--resolve-backend '(:backend "testbackend"))
                'backend-object))))

(ert-deftest ogent-ui-resolve-backend-string-fallback ()
  "Backend resolution falls back to string when require fails."
  (cl-letf (((symbol-function 'require) (lambda (&rest _) nil)))
    (should (equal (ogent-ui--resolve-backend '(:backend "missing"))
                   "missing"))))

(ert-deftest ogent-ui-extract-preset-cookies ()
  "Extract @preset cookies from prompts."
  (let ((ogent-preset-registry '((:name code-review :spec (:description "review"))
                                 (:name summarize :spec (:description "sum")))))
    (let ((result (ogent-ui--extract-preset-cookies "Review this @code-review please")))
      (should (equal (car result) "Review this please"))
      (should (equal (cdr result) '("code-review"))))
    (let ((result (ogent-ui--extract-preset-cookies "No presets here")))
      (should (equal (car result) "No presets here"))
      (should (null (cdr result))))
    (let ((result (ogent-ui--extract-preset-cookies "@summarize @code-review both")))
      (should (equal (car result) "both"))
      ;; Order matches registry order, both presets extracted
      (should (member "summarize" (cdr result)))
      (should (member "code-review" (cdr result)))
      (should (= 2 (length (cdr result)))))))

(ert-deftest ogent-ui-extract-default-preset-cookies ()
  "Default ogent presets can be used as @preset cookies."
  (let ((ogent-preset-registry nil)
        (ogent--presets-registered nil))
    ;; Default presets should be available
    (let ((result (ogent-ui--extract-preset-cookies "Review @ogent-code-review this")))
      (should (equal (car result) "Review this"))
      (should (equal (cdr result) '("ogent-code-review"))))
    (let ((result (ogent-ui--extract-preset-cookies "@ogent-explain the code")))
      (should (equal (car result) "the code"))
      (should (equal (cdr result) '("ogent-explain"))))
    (let ((result (ogent-ui--extract-preset-cookies "@ogent-refactor this function")))
      (should (equal (car result) "this function"))
      (should (equal (cdr result) '("ogent-refactor"))))))

(ert-deftest ogent-ui-apply-prompt-templates-prefixes ()
  "Selected templates are prefixed to the prompt."
  (let ((ogent-ui--selected-templates '("template-one")))
    (cl-letf (((symbol-function 'ogent-prompt-compose-with-params)
               (lambda (_ids &optional _params) "Template content")))
      (should (equal (ogent-ui--apply-prompt-templates "User prompt")
                     "Template content\n\nUser prompt")))))

(ert-deftest ogent-request-applies-preset ()
  "ogent-request applies presets from cookies and dispatcher."
  (ogent-test-with-fixture "data/fixture.org"
                           (lambda ()
                             (goto-char (point-min))
                             (search-forward "Details Block")
                             (org-back-to-heading t)
                             (let ((captured-request nil)
                                   (ogent-ui--selected-models '("gpt-4o-mini"))
                                   (ogent-ui--selected-preset nil)
                                   (ogent-preset-registry '((:name mypreset :spec (:description "test")))))
                               (cl-letf (((symbol-function 'ogent-ui--send-request)
                                          (lambda (request)
                                            (setq captured-request request))))
                                 (ogent-request "Test @mypreset prompt" '("gpt-4o-mini"))
                                 (should (equal (ogent-ui-request-preset captured-request) "mypreset")))))))

(ert-deftest ogent-ui-status-tracking ()
  "Request status transitions through wait -> type -> done."
  (ogent-test-with-fixture "data/fixture.org"
                           (lambda ()
                             (goto-char (point-min))
                             (search-forward "Details Block")
                             (org-back-to-heading t)
                             (let ((ogent-ui--selected-models '("gpt-4o-mini"))
                                   (callback nil))
                               (cl-letf (((symbol-function 'gptel-request)
                                          (lambda (_prompt &rest args)
                                            (setq callback (plist-get args :callback))
                                            'mock-request)))
                                 (ogent-request "Test prompt" '("gpt-4o-mini"))
                                 (let* ((request-id (format "ogent-request-%d" ogent-ui--request-seq))
                                        (request (gethash request-id ogent-ui--request-table)))
                                   ;; Initial status is wait
                                   (should (eq (ogent-ui-request-status request) 'wait))
                                   (should (ogent-ui-request-start-time request))
                                   ;; First text transitions to type
                                   (funcall callback "Hello" nil)
                                   (should (eq (ogent-ui-request-status request) 'type))
                                   ;; Done signal finalizes
                                   (funcall callback nil '(:done t))
                                   (should (eq (ogent-ui-request-status request) 'done))
                                   (should (ogent-ui-request-end-time request))))))))

(ert-deftest ogent-ui-callback-tool-pending-keeps-open ()
  "Callback does not close request when tool-pending is set."
  (with-temp-buffer
    (org-mode)
    (let ((ogent-ui--request-table (make-hash-table :test #'equal))
          (closed-called nil))
      (let* ((request (make-ogent-ui-request
                       :id "req-tool"
                       :buffer (current-buffer)
                       :marker (copy-marker (point-max))
                       :status 'wait))
             (callback (ogent-ui--make-callback "req-tool")))
        (puthash "req-tool" request ogent-ui--request-table)
        (cl-letf (((symbol-function 'ogent-ui--close-response)
                   (lambda (&rest _args) (setq closed-called t))))
          (funcall callback nil '(:tool-pending t)))
        (should (not closed-called))
        (should-not (ogent-ui-request-closed request))))))

(ert-deftest ogent-ui-callback-native-tool-use-does-not-execute-fallback ()
  "Native :tool-use turns mark tool status and wait for gptel continuation."
  (with-temp-buffer
    (org-mode)
    (let ((ogent-ui--request-table (make-hash-table :test #'equal))
          (handle-called nil)
          (close-called nil))
      (let* ((request (make-ogent-ui-request
                       :id "req-fb" :buffer (current-buffer)
                       :marker (copy-marker (point-max)) :status 'wait))
             (callback (ogent-ui--make-callback "req-fb"))
             (tool-use '((:name "bash" :args (:command "ls"))))
             (info (list :tool-use tool-use)))
        (puthash "req-fb" request ogent-ui--request-table)
        (cl-letf (((symbol-function 'ogent-ui--handle-tool-calls)
                   (lambda (&rest _) (setq handle-called t)))
                  ((symbol-function 'ogent-ui--close-response)
                   (lambda (&rest _) (setq close-called t))))
          (funcall callback nil info))
        (should-not handle-called)
        (should-not close-called)
        (should (eq (ogent-ui-request-status request) 'tool))
        (should (eq (ogent-ui-request-handled-tool-use request) tool-use))))))

(ert-deftest ogent-ui-callback-tool-result-does-not-close ()
  "A (tool-result ...) cons is intermediate and must not close the request."
  (with-temp-buffer
    (org-mode)
    (let ((ogent-ui--request-table (make-hash-table :test #'equal))
          (closed-called nil))
      (let* ((request (make-ogent-ui-request
                       :id "req-tr" :buffer (current-buffer)
                       :marker (copy-marker (point-max)) :status 'wait))
             (callback (ogent-ui--make-callback "req-tr")))
        (puthash "req-tr" request ogent-ui--request-table)
        (cl-letf (((symbol-function 'ogent-ui--close-response)
                   (lambda (&rest _) (setq closed-called t)))
                  ((symbol-function 'ogent-ui--insert-tool-block) #'ignore))
          (funcall callback '(tool-result . ((:name "bash" :args nil
                                                    :result "ok")))
                   nil))
        (should-not closed-called)
        ;; A real completion signal still closes.
        (cl-letf (((symbol-function 'ogent-ui--close-response)
                   (lambda (&rest _) (setq closed-called t))))
          (funcall callback nil nil))
        (should closed-called)))))

(ert-deftest ogent-ui-tool-deliveries-are-request-local ()
  "Deduplicate running and completed calls without merging distinct IDs."
  (with-temp-buffer
    (org-mode)
    (let* ((ogent-ui--request-table (make-hash-table :test #'equal))
           (ogent-ui-request-timeout nil)
           (starts 0) finishes continuations blocks
           (pending (list 'tool-call
                          (list 'probe nil (lambda (value) (push value continuations)))))
           (info '(:tool-use ((:id "one" :name "probe" :args nil)))))
      (cl-letf (((symbol-function 'gptel-tool-args) #'ignore)
                ((symbol-function 'gptel-tool-async) (lambda (_) t))
                ((symbol-function 'gptel-tool-function)
                 (lambda (_) (lambda (done) (cl-incf starts) (push done finishes))))
                ((symbol-function 'ogent-ui--insert-tool-block)
                 (lambda (_name _args result) (push result blocks))))
        (dolist (id '("request-a" "request-b"))
          (let* ((request (make-ogent-ui-request :id id :buffer (current-buffer)
                                                 :marker (point-marker) :status 'wait))
                 (callback (ogent-ui--make-callback id request))
                 (before starts))
            (puthash id request ogent-ui--request-table)
            (funcall callback pending info)
            (funcall callback pending info)
            ;; A rebuilt callback for the very same provider entry.
            (funcall callback '(tool-call (probe nil ignore)) (copy-sequence info))
            (should (= starts (1+ before)))
            (funcall (car finishes) "done")
            (funcall (car finishes) "late")
            (funcall callback pending info)
            (should (= starts (1+ before)))
            (funcall callback '(tool-result (probe nil "done")) info)
            (funcall callback '(tool-result (:name "probe" :id "one" :result "done")) nil)
            (funcall callback pending '(:tool-use ((:id "two" :name "probe"))))
            (should (= starts (+ before 2)))
            (funcall (car finishes) "done")
            (funcall callback '(tool-result (:name "probe" :id "two" :result "done")) nil)
            (should-not (ogent-ui-request-closed request)))))
      (should (equal continuations '("done" "done" "done" "done")))
      (should (equal blocks continuations)))))

(ert-deftest ogent-ui-callback-closes-on-error ()
  "Callback closes request when error info is supplied."
  (with-temp-buffer
    (org-mode)
    (let ((ogent-ui--request-table (make-hash-table :test #'equal))
          (closed-message nil))
      (let* ((request (make-ogent-ui-request
                       :id "req-error"
                       :buffer (current-buffer)
                       :marker (copy-marker (point-max))
                       :status 'wait))
             (callback (ogent-ui--make-callback "req-error")))
        (puthash "req-error" request ogent-ui--request-table)
        (cl-letf (((symbol-function 'ogent-ui--close-response)
                   (lambda (_req message) (setq closed-message message))))
          (funcall callback nil '(:error "Boom"))))
      (should (equal closed-message "Boom")))))

(ert-deftest ogent-ui-close-response-updates-status ()
  "Closing a request marks it done, closed, and removes it from table."
  (with-temp-buffer
    (org-mode)
    (let ((ogent-ui--request-table (make-hash-table :test #'equal))
          (ogent-ui--request-history nil))
      (let ((request (make-ogent-ui-request
                      :id "req-close"
                      :buffer (current-buffer)
                      :status 'type
                      :start-time (time-subtract (current-time) (seconds-to-time 1)))))
        (puthash "req-close" request ogent-ui--request-table)
        (cl-letf (((symbol-function 'ogent-theme-flash) (lambda (&rest _) nil)))
          (ogent-ui--close-response request))
        (should (ogent-ui-request-closed request))
        (should (eq (ogent-ui-request-status request) 'done))
        (should (ogent-ui-request-end-time request))
        (should (null (gethash "req-close" ogent-ui--request-table)))
        (should (member request ogent-ui--request-history))))))

(ert-deftest ogent-ui-response-body-text-extracts-streamed-body ()
  "Response body text is the content under the heading, sans heading."
  (with-temp-buffer
    (org-mode)
    (insert "*** Response (m)\n")
    (let ((pos (line-beginning-position 0)))
      (insert "hello world\nsecond line\n")
      (let ((request (make-ogent-ui-request
                      :id "rb" :buffer (current-buffer)
                      :response-pos pos
                      :marker (copy-marker (point) t))))
        (should (equal (ogent-ui--response-body-text request)
                       "hello world\nsecond line"))))))

(ert-deftest ogent-ui-close-response-records-analytics-completion ()
  "A successful close records a completion via the analytics eval loop."
  (with-temp-buffer
    (org-mode)
    (let ((ogent-ui--request-table (make-hash-table :test #'equal))
          (ogent-ui--request-history nil)
          (recorded nil))
      (goto-char (point-max))
      (let ((heading-pos (point)))
        (insert "*** Response (gpt-x)\nthe answer\n")
        (let ((request (make-ogent-ui-request
                        :id "req-an" :buffer (current-buffer) :status 'type
                        :model '(:id "gpt-x") :prompt "what is 2+2?"
                        :response-pos heading-pos
                        :marker (copy-marker (point) t)
                        :start-time (time-subtract (current-time)
                                                   (seconds-to-time 1)))))
          (puthash "req-an" request ogent-ui--request-table)
          (cl-letf (((symbol-function 'ogent-theme-flash) (lambda (&rest _) nil))
                    ((symbol-function 'ogent-analytics-record-completion)
                     (lambda (model prompt response &optional _tmpl)
                       (setq recorded (list model prompt response)))))
            (ogent-ui--close-response request))
          (should (equal (nth 0 recorded) "gpt-x"))
          (should (equal (nth 1 recorded) "what is 2+2?"))
          (should (equal (nth 2 recorded) "the answer")))))))

(ert-deftest ogent-ui-close-response-error-skips-analytics ()
  "A failed close does not record a completion."
  (with-temp-buffer
    (org-mode)
    (let ((ogent-ui--request-table (make-hash-table :test #'equal))
          (ogent-ui--request-history nil)
          (recorded nil))
      (let ((request (make-ogent-ui-request
                      :id "req-anerr" :buffer (current-buffer) :status 'type)))
        (puthash "req-anerr" request ogent-ui--request-table)
        (cl-letf (((symbol-function 'ogent-theme-flash) (lambda (&rest _) nil))
                  ((symbol-function 'ogent-ui--insert-error-block) #'ignore)
                  ((symbol-function 'ogent-ui--handle-provider-error) #'ignore)
                  ((symbol-function 'ogent-analytics-record-completion)
                   (lambda (&rest _) (setq recorded t))))
          (ogent-ui--close-response request "Boom"))
        (should-not recorded)))))

(ert-deftest ogent-ui-close-response-error-status ()
  "Closing with error marks status error and closes request."
  (with-temp-buffer
    (org-mode)
    (let ((ogent-ui--request-table (make-hash-table :test #'equal))
          (ogent-ui--request-history nil))
      (let ((request (make-ogent-ui-request
                      :id "req-error-close"
                      :buffer (current-buffer)
                      :status 'type)))
        (puthash "req-error-close" request ogent-ui--request-table)
        (cl-letf (((symbol-function 'ogent-ui--insert-error-block) (lambda (&rest _) nil))
                  ((symbol-function 'ogent-theme-flash) (lambda (&rest _) nil)))
          (ogent-ui--close-response request "failure"))
        (should (ogent-ui-request-closed request))
        (should (eq (ogent-ui-request-status request) 'error))
        (should (member request ogent-ui--request-history))))))

(ert-deftest ogent-ui-close-response-is-idempotent ()
  "Closing a request twice should run lifecycle side effects once."
  (with-temp-buffer
    (org-mode)
    (let ((ogent-ui--request-table (make-hash-table :test #'equal))
          (ogent-ui--request-history nil)
          (hook-count 0)
          (error-block-count 0))
      (let ((request (make-ogent-ui-request
                      :id "req-idempotent"
                      :context '(:source test)
                      :buffer (current-buffer)
                      :marker (copy-marker (point-max))
                      :status 'type
                      :start-time (current-time)))
            (ogent-after-request-hook
             (list (lambda (_context)
                     (setq hook-count (1+ hook-count))))))
        (puthash "req-idempotent" request ogent-ui--request-table)
        (cl-letf (((symbol-function 'ogent-ui--insert-error-block)
                   (lambda (&rest _)
                     (setq error-block-count (1+ error-block-count))))
                  ((symbol-function 'ogent-theme-flash)
                   (lambda (&rest _) nil))
                  ((symbol-function 'ogent-status-clear-request)
                   (lambda (&rest _) nil)))
          (ogent-ui--close-response request)
          (ogent-ui--close-response request "late error"))
        (should (ogent-ui-request-closed request))
        (should (eq (ogent-ui-request-status request) 'done))
        (should (= hook-count 1))
        (should (= error-block-count 0))
        (should (= (length ogent-ui--request-history) 1))
        (should (null (gethash "req-idempotent" ogent-ui--request-table)))))))

(ert-deftest ogent-ui-latency-formatting ()
  "Format latency shows seconds with one decimal."
  (let ((request (make-ogent-ui-request
                  :id "test"
                  :start-time (time-subtract (current-time) (seconds-to-time 2.5))
                  :end-time (current-time))))
    (should (string-match-p "^2\\.[0-9]s$" (ogent-ui--format-latency request)))))

(ert-deftest ogent-ui-abort-request ()
  "Abort marks request as closed with error."
  (let ((request (make-ogent-ui-request
                  :id "test-abort"
                  :buffer (current-buffer)
                  :status 'wait)))
    (puthash "test-abort" request ogent-ui--request-table)
    (ogent-ui--abort-request request)
    (should (ogent-ui-request-closed request))
    (should (null (gethash "test-abort" ogent-ui--request-table)))))

(ert-deftest ogent-ui-abort-request-preserves-aborted-status ()
  "Abort should close with terminal aborted status."
  (with-temp-buffer
    (org-mode)
    (let ((ogent-ui--request-table (make-hash-table :test #'equal))
          (ogent-ui--request-history nil))
      (let ((request (make-ogent-ui-request
                      :id "req-abort-status"
                      :buffer (current-buffer)
                      :marker (copy-marker (point-max))
                      :status 'wait
                      :start-time (current-time))))
        (puthash "req-abort-status" request ogent-ui--request-table)
        (cl-letf (((symbol-function 'ogent-ui--insert-error-block)
                   (lambda (&rest _) nil))
                  ((symbol-function 'ogent-theme-flash)
                   (lambda (&rest _) nil))
                  ((symbol-function 'ogent-status-clear-request)
                   (lambda (&rest _) nil)))
          (ogent-ui--abort-request request))
        (should (ogent-ui-request-closed request))
        (should (eq (ogent-ui-request-status request) 'aborted))
        (should (ogent-ui-request-end-time request))
        (should (member request ogent-ui--request-history))
        (should (null (gethash "req-abort-status" ogent-ui--request-table)))))))

(ert-deftest ogent-ui-request-history ()
  "Closed requests are added to history."
  (let ((ogent-ui--request-history nil)
        (request (make-ogent-ui-request
                  :id "test-history"
                  :buffer (current-buffer)
                  :marker (copy-marker (point))
                  :status 'type)))
    (puthash "test-history" request ogent-ui--request-table)
    (ogent-ui--close-response request)
    (should (member request ogent-ui--request-history))))

(ert-deftest ogent-ui-active-requests ()
  "Active requests only includes non-closed."
  (let ((active (make-ogent-ui-request :id "active" :closed nil))
        (closed (make-ogent-ui-request :id "closed" :closed t)))
    (clrhash ogent-ui--request-table)
    (puthash "active" active ogent-ui--request-table)
    (puthash "closed" closed ogent-ui--request-table)
    (let ((result (ogent-ui-active-requests)))
      (should (= 1 (length result)))
      (should (equal "active" (ogent-ui-request-id (car result)))))))

(ert-deftest ogent-ui-insert-tool-block ()
  "Tool blocks use Org drawer format with args and result blocks."
  (with-temp-buffer
    (org-mode)
    (ogent-ui--insert-tool-block "search" '(:query "test") "Result text")
    (goto-char (point-min))
    (should (search-forward ":TOOL:" nil t))
    (should (search-forward "search:" nil t))
    (should (search-forward "#+begin_src elisp :args" nil t))
    (should (search-forward ":query" nil t))
    (should (search-forward "#+end_src" nil t))
    (should (search-forward ":result" nil t))
    (should (search-forward "Result text" nil t))
    (should (search-forward ":END:" nil t))))

(ert-deftest ogent-ui-insert-reasoning-block ()
  "Reasoning blocks follow gptel format."
  (with-temp-buffer
    (org-mode)
    (ogent-ui--insert-reasoning-block "Thinking about this...")
    (goto-char (point-min))
    (should (search-forward "#+begin_reasoning" nil t))
    (should (search-forward "Thinking about this..." nil t))
    (should (search-forward "#+end_reasoning" nil t))))

;;; Tool Approval Tests

(ert-deftest ogent-tool-pattern-match-basic ()
  "Tool pattern matching for simple patterns."
  ;; Tool name only
  (should (ogent-tool--pattern-match-p "read-file" "read-file" nil))
  (should (ogent-tool--pattern-match-p "read-file" 'read-file nil))
  (should-not (ogent-tool--pattern-match-p "read-file" "write-file" nil))
  ;; Wildcard args
  (should (ogent-tool--pattern-match-p "bash(*)" "bash" '(:command "git status")))
  ;; No args required
  (should (ogent-tool--pattern-match-p "glob" "glob" '(:pattern "*.el"))))

(ert-deftest ogent-tool-pattern-match-with-args ()
  "Tool pattern matching with specific argument patterns."
  ;; Match specific arg value
  (should (ogent-tool--pattern-match-p
           "bash(command:git *)"
           "bash"
           '(:command "git status")))
  ;; Doesn't match different command
  (should-not (ogent-tool--pattern-match-p
               "bash(command:git *)"
               "bash"
               '(:command "rm -rf /"))))

(ert-deftest ogent-tool-glob-match ()
  "Glob pattern matching works correctly."
  (should (ogent-tool--glob-match-p "git *" "git status"))
  (should (ogent-tool--glob-match-p "git *" "git log"))
  (should-not (ogent-tool--glob-match-p "git *" "make test"))
  (should (ogent-tool--glob-match-p "*" "anything"))
  (should (ogent-tool--glob-match-p "make test:*" "make test:all")))

(ert-deftest ogent-tool-glob-match-does-not-match-inner-lines ()
  "Glob pattern matching anchors to the whole string, not line boundaries."
  (should-not (ogent-tool--glob-match-p "git *" "git log\nrm -rf ~"))
  (should-not (ogent-tool--glob-match-p "git *" "echo ok\ngit status")))

(ert-deftest ogent-tool-allow-list-check ()
  "Allow-list checking works correctly."
  (let ((ogent-tool-allow-list '("read-file" "bash(command:git *)")))
    (should (ogent-tool--allowed-p "read-file" nil))
    (should (ogent-tool--allowed-p 'read-file nil))
    (should (ogent-tool--allowed-p "bash" '(:command "git status")))
    (should-not (ogent-tool--allowed-p "write-file" nil))
    (should-not (ogent-tool--allowed-p "bash" '(:command "rm -rf /")))))

(ert-deftest ogent-tool-allow-list-rejects-newline-injected-command ()
  "Allow-listed shell commands do not approve later injected lines."
  (let ((ogent-tool-allow-list '("bash(command:git *)")))
    (should-not (ogent-tool--allowed-p
                 "bash"
                 '(:command "git status\nrm -rf ~")))))

(ert-deftest ogent-tool-approval-disabled ()
  "When approval is disabled, all tools are approved."
  (let ((ogent-tool-require-approval nil)
        (ogent-tool-allow-list nil))
    (should (eq (ogent-tool-approval-check "bash" '(:command "rm -rf /"))
                'approved))))

(ert-deftest ogent-tool-approval-allow-listed ()
  "Allow-listed tools are auto-approved."
  (let ((ogent-tool-require-approval t)
        (ogent-tool-allow-list '("read-file")))
    (should (eq (ogent-tool-approval-check "read-file" nil)
                'approved))
    (should (eq (ogent-tool-approval-check 'read-file nil)
                'approved))))

(ert-deftest ogent-tool-approval-read-effect-auto-approves ()
  "Read-only tool specs are auto-approved by policy."
  (let ((ogent-tool-require-approval t)
        (ogent-tool-allow-list nil))
    (cl-letf (((symbol-function 'ogent-tool-spec-get)
               (lambda (_name)
                 '(:name read-file
                         :effects ((:kind read :target file :scope workspace)))))
              ((symbol-function 'ogent-tool--prompt-approval)
               (lambda (&rest _)
                 (error "approval prompt should not be called"))))
      (should (eq (ogent-tool-approval-check "read-file" nil)
                  'approved)))))

(ert-deftest ogent-tool-approval-write-effect-prompts ()
  "Write effects require the approval prompt."
  (let ((ogent-tool-require-approval t)
        (ogent-tool-allow-list nil)
        (prompt-called nil))
    (cl-letf (((symbol-function 'ogent-tool-spec-get)
               (lambda (_name)
                 '(:name write-file
                         :effects ((:kind write :target file :scope workspace)))))
              ((symbol-function 'ogent-tool--prompt-approval)
               (lambda (&rest _)
                 (setq prompt-called t)
                 'deny)))
      (should (eq (ogent-tool-approval-check "write-file" nil)
                  'denied))
      (should prompt-called))))

(ert-deftest ogent-tool-deny-list-normalizes-tool-names ()
  "Session deny-list should treat string and symbol tool names alike."
  (let ((ogent-tool--denied-tools nil))
    (ogent-tool--add-to-deny-list 'bash)
    (should (ogent-tool--denied-p "bash"))
    (should (ogent-tool--denied-p 'bash))))

(ert-deftest ogent-ui-execute-tool-accepts-symbol-tool-names ()
  "Tool execution should accept symbol names from structured callbacks."
  (let ((ogent-tool-registry
         (list (list :name 'symbol-tool
                     :function (lambda (arg1) (format "got %s" arg1))
                     :description "Symbol tool"
                     :args '((:name "arg1" :type "string"))))))
    (should (equal (ogent-ui--execute-tool 'symbol-tool '(:arg1 "value"))
                   "got value"))))

(defmacro ogent-ui-tests--with-ledger (file &rest body)
  "Run BODY with a fresh enabled ledger written to FILE."
  (declare (indent 1))
  `(let* ((dir (ogent-test--provision-store-directory 'ui-ledger))
          (,file (expand-file-name "ledger.org" dir))
          (ogent-ledger-enabled t)
          (ogent-ledger-file ,file))
     ,@body))

(defun ogent-ui-tests--ledger-text (file)
  "Return the ledger FILE contents as a string."
  (if (file-exists-p file)
      (with-temp-buffer (insert-file-contents file) (buffer-string))
    ""))

(ert-deftest ogent-ui-execute-tool-records-ledger-start-and-finish ()
  "A synchronous tool execution writes tool-start and tool-finish events."
  (let ((ogent-tool-registry
         (list (list :name 'ledger-tool
                     :function (lambda (arg1) (format "got %s" arg1))
                     :description "Ledger tool"
                     :effects '((:kind write :target file :scope workspace
                                       :risk high))
                     :args '((:name "arg1" :type "string"))))))
    (ogent-ui-tests--with-ledger file
      (should (equal (ogent-ui--execute-tool 'ledger-tool '(:arg1 "v")) "got v"))
      (let ((text (ogent-ui-tests--ledger-text file)))
        (should (string-match-p "OGENT_LEDGER_TYPE: tool-start" text))
        (should (string-match-p "OGENT_LEDGER_TYPE: tool-finish" text))
        (should (string-match-p "ledger-tool" text))
        ;; finish records a result hash and the declared effects
        (should (string-match-p ":result-hash" text))
        (should (string-match-p ":effects" text))))))

(ert-deftest ogent-ui-execute-tool-records-error-finish ()
  "A failing tool records a tool-finish event carrying the error."
  (let ((ogent-tool-registry
         (list (list :name 'boom-tool
                     :function (lambda (_a) (error "kaboom"))
                     :description "Boom"
                     :args '((:name "a" :type "string"))))))
    (ogent-ui-tests--with-ledger file
      (should (string-match-p "Tool error"
                              (ogent-ui--execute-tool 'boom-tool '(:a "x"))))
      (let ((text (ogent-ui-tests--ledger-text file)))
        (should (string-match-p "OGENT_LEDGER_TYPE: tool-finish" text))
        (should (string-match-p "kaboom" text))))))

(ert-deftest ogent-ui-execute-tool-ledger-silent-when-disabled ()
  "No ledger file is written when the ledger is disabled."
  (let ((ogent-tool-registry
         (list (list :name 'quiet-tool
                     :function (lambda (a) a)
                     :description "Quiet"
                     :args '((:name "a" :type "string")))))
        (dir (ogent-test--provision-store-directory 'ui-ledger)))
    (let ((ogent-ledger-enabled nil)
          (ogent-ledger-file (expand-file-name "ledger.org" dir)))
      (ogent-ui--execute-tool 'quiet-tool '(:a "y"))
      (should-not (file-exists-p ogent-ledger-file)))))

(ert-deftest ogent-tool-format-preview ()
  "Tool preview formatting is human-readable."
  (let ((preview (ogent-tool--format-preview "bash" '(:command "git status"))))
    (should (string-match-p "Tool: bash" preview))
    (should (string-match-p "command" preview))
    (should (string-match-p "git status" preview))))

(ert-deftest ogent-request-writes-to-companion-buffer ()
  "Verify ogent-request writes to companion buffer when invoked from non-Org buffer."
  (let ((text-buffer (get-buffer-create "*test-source.txt*"))
        (companion-buffer nil)
        (request-buffer nil))
    (unwind-protect
        (progn
          (cl-letf (((symbol-function 'gptel-request)
                     (lambda (_prompt &rest _args)
                       ;; Capture the buffer where the request is created
                       (setq request-buffer (current-buffer))
                       nil)))
            (with-current-buffer text-buffer
              (fundamental-mode)
              ;; Set up companion with Org structure
              (let ((companion (ogent-companion-get-or-create)))
                (setq companion-buffer companion)
                (with-current-buffer companion
                  (erase-buffer)
                  (insert "#+title: Test\n\n* Session\n")
                  (goto-char (point-max)))
                ;; Call ogent-request from the text buffer
                (ogent-request "test prompt" '("gpt-4o-mini"))))
            ;; Verify request was created in the companion, not the source
            (should request-buffer)
            (should-not (eq request-buffer text-buffer))
            (should (eq request-buffer companion-buffer))
            (with-current-buffer request-buffer
              (should (derived-mode-p 'org-mode)))
            (when companion-buffer
              (kill-buffer companion-buffer))))
      (kill-buffer text-buffer))))

;;; Tests using new mocking utilities

(ert-deftest ogent-ui-error-response-handling ()
  "Test error handling when gptel returns an error."
  (ogent-test-with-fixture "data/fixture.org"
                           (lambda ()
                             (goto-char (point-min))
                             (search-forward "Details Block")
                             (org-back-to-heading t)
                             (let ((ogent-ui--selected-models '("gpt-4o-mini")))
                               (ogent-test-with-error-mock "API rate limit exceeded"
                                 (ogent-request "Test prompt" '("gpt-4o-mini"))
                                 ;; Verify request was captured
                                 (should (= 1 (ogent-test-request-count)))
                                 (let ((req (ogent-test-last-request)))
                                   (should (string-match-p "Test prompt" (plist-get req :prompt)))))))))

(ert-deftest ogent-ui-streaming-chunks ()
  "Test streaming response with multiple chunks."
  (ogent-test-with-fixture "data/fixture.org"
                           (lambda ()
                             (goto-char (point-min))
                             (search-forward "Details Block")
                             (org-back-to-heading t)
                             (let ((ogent-ui--selected-models '("gpt-4o-mini")))
                               (ogent-test-with-streaming-mock '("Hello " "world " "!")
                                 (ogent-request "Test prompt" '("gpt-4o-mini"))
                                 ;; Verify the streaming content was inserted
                                 (save-excursion
                                   (goto-char (point-min))
                                   (should (search-forward "Hello world !" nil t))))))))

(ert-deftest ogent-ui-request-capture ()
  "Test that requests are properly captured for inspection."
  (ogent-test-with-fixture "data/fixture.org"
                           (lambda ()
                             (goto-char (point-min))
                             (search-forward "Details Block")
                             (org-back-to-heading t)
                             (let ((ogent-ui--selected-models '("gpt-4o-mini")))
                               (ogent-test-with-mock-gptel
                                 (ogent-request "First request" '("gpt-4o-mini"))
                                 (ogent-request "Second request" '("gpt-4o-mini"))
                                 ;; Two requests should be captured
                                 (should (= 2 (ogent-test-request-count)))
                                 ;; Most recent is first in list.  With multi-turn
                                 ;; history the prompt may be a conversation list
                                 ;; whose final element is the current prompt.
                                 (let ((p (plist-get (ogent-test-last-request) :prompt)))
                                   (should (string-match-p
                                            "Second"
                                            (if (listp p) (car (last p)) p)))))))))

;;; Interactive function tests (require with-simulated-input)

(ert-deftest ogent-ui-read-prompt-interactive ()
  "Test reading prompt with simulated input."
  (ogent-test-with-input "Hello world RET"
    (let ((prompt (ogent-ui--read-prompt)))
      (should (equal prompt "Hello world")))))

(ert-deftest ogent-ui-read-prompt-uses-region ()
  "Test that read-prompt uses region when active."
  (with-temp-buffer
    (insert "This is selected text")
    (set-mark (point-min))
    (goto-char (point-max))
    (activate-mark)
    (let ((prompt (ogent-ui--read-prompt)))
      (should (equal prompt "This is selected text")))))

(ert-deftest ogent-ui-ask-here-description-names-org-subtree ()
  "Dispatcher inline ask label names the current Org subtree."
  (with-temp-buffer
    (org-mode)
    (insert "* Parent\n** Target subtree\nBody\n")
    (goto-char (point-min))
    (search-forward "Target subtree")
    (let* ((ogent-ask-include-buffer t)
           (description (substring-no-properties (ogent--desc-ask-here))))
      (should (string-match-p
               "Ask here about subtree \"Target subtree\""
               description)))))

(ert-deftest ogent-ui-quick-ask-description-names-org-subtree ()
  "Dispatcher popup ask label names the current Org subtree."
  (with-temp-buffer
    (org-mode)
    (insert "* Parent\n** Target subtree\nBody\n")
    (goto-char (point-min))
    (search-forward "Target subtree")
    (let* ((ogent-ask-include-buffer t)
           (description (substring-no-properties (ogent--desc-quick-ask))))
      (should (string-match-p
               "Ask popup about subtree \"Target subtree\""
               description)))))

(ert-deftest ogent-ui-ask-menu-scope-line-advertises-inline-action ()
  "Ask menu tells users how to ask in the active subtree."
  (with-temp-buffer
    (org-mode)
    (insert "* Parent\n** Target subtree\nBody\n")
    (goto-char (point-min))
    (search-forward "Target subtree")
    (let ((line (substring-no-properties (ogent-ask-menu--scope-line))))
      (should (string-match-p "Scope: subtree \"Target subtree\"" line))
      (should (string-match-p "q = inline Request/Response here" line))
      (should (string-match-p "c = preview ask context" line)))))

(ert-deftest ogent-ui-ask-menu-scope-line-climbs-from-bodyless-leaf ()
  "Ask menu names the expanded parent for a bodyless leaf."
  (with-temp-buffer
    (org-mode)
    (insert "* Parent\n** Useful sibling\nForm DE 4 controls California withholding.\n** Bodyless leaf\n")
    (goto-char (point-min))
    (search-forward "Bodyless leaf")
    (let ((line (substring-no-properties (ogent-ask-menu--scope-line))))
      (should (string-match-p "Scope: subtree \"Parent\"" line)))))

(ert-deftest ogent-ui-ask-context-preview-uses-ask-scope ()
  "Ask context preview uses the same expanded parent scope as ask."
  (with-temp-buffer
    (org-mode)
    (insert "* Parent\n** Useful sibling\nForm DE 4 controls California withholding.\n** Bodyless leaf\n")
    (goto-char (point-min))
    (search-forward "Bodyless leaf")
    (let* ((ogent-context-preview-buffer-name "*test-ogent-ask-context*")
           (ogent-ui--context-preview-window nil)
           (preview-buffer (get-buffer-create ogent-context-preview-buffer-name)))
      (unwind-protect
          (progn
            (ogent-ask-context-preview-toggle)
            (with-current-buffer preview-buffer
              (let ((payload (buffer-string)))
                (should (string-match-p "## Root: Parent" payload))
                (should (string-match-p
                         "Form DE 4 controls California withholding"
                         payload)))))
        (when (window-live-p ogent-ui--context-preview-window)
          (delete-window ogent-ui--context-preview-window))
        (when (buffer-live-p preview-buffer)
          (kill-buffer preview-buffer))))))

(ert-deftest ogent-ui-preview-uses-dispatch-heading ()
  "Resolve both previews at the Zen heading even when point is elsewhere."
  (with-temp-buffer
    (org-mode)
    (insert "* Target\n:PROPERTIES:\n:OGENT_MODEL: small\n:END:\nBody\n"
            "* Elsewhere\n:PROPERTIES:\n:OGENT_MODEL: large\n:END:\nOther\n")
    (let ((ogent-model-registry '((:id "small" :context-window 1)
                                  (:id "large" :context-window 100000)))
          (ogent-ui--context-preview-window nil)
          (ogent-context-preview-buffer-name (generate-new-buffer-name "*Preview*")))
      (setq-local ogent-zen-mode t)
      (unwind-protect
          (cl-letf (((symbol-function 'ogent-zen--heading-point) #'point-min)
                    ((symbol-function 'ogent-zen--context-transform)
                     (lambda (context _) context))
                    ((symbol-function 'display-buffer) #'ignore))
            (dolist (preview '(ogent-context-preview ogent-context-preview-toggle))
              (goto-char (point-max))
              (funcall preview)
              (with-current-buffer ogent-context-preview-buffer-name
                (should (string-match-p "small" header-line-format)))))
        (when-let* ((buffer (get-buffer ogent-context-preview-buffer-name)))
          (kill-buffer buffer))))))

(ert-deftest ogent-ui-ask-preview-uses-sent-model ()
  "Show the single Ask model even under an Org override and fan-out selection."
  (with-temp-buffer
    (org-mode)
    (insert "* Target\n:PROPERTIES:\n:OGENT_MODEL: large\n:END:\nBody\n")
    (let ((ogent-model-registry '((:id "small" :context-window 1)
                                  (:id "large" :context-window 100000)))
          (ogent-ui--selected-models '("large" "small"))
          (ogent-ui--context-preview-window nil)
          (ogent-ask--streaming-response "")
          (ogent-ask--is-streaming nil)
          (ogent-context-preview-buffer-name (generate-new-buffer-name "*Ask*"))
          sent)
      (setq-local gptel-model 'small)
      (unwind-protect
          (cl-letf (((symbol-function 'display-buffer) #'ignore)
                    ((symbol-function 'gptel-request)
                     (lambda (&rest _)
                       (setq sent (ogent-gptel-model-display-name gptel-model)))))
            (ogent-ask-context-preview-toggle)
            (ogent-ask "Explain")
            (with-current-buffer ogent-context-preview-buffer-name
              (should (equal header-line-format
                             (ogent-ui-token-budget-line (buffer-string) (ogent-models-get sent))))))
        (when-let* ((buffer (get-buffer ogent-context-preview-buffer-name)))
          (kill-buffer buffer))))))

(ert-deftest ogent-ui-ask-preview-matches-popup-payload ()
  "Preview and send only the selection, or just the question when disabled."
  (dolist (ogent-ask-include-buffer '(t nil))
    (with-temp-buffer
      (insert "before selected after")
      (setq-local transient-mark-mode t)
      (goto-char (point-min))
      (search-forward "before ")
      (set-mark (point))
      (search-forward "selected")
      (activate-mark)
      (let ((ogent--transient-prompt "Explain")
            (ogent-ask--streaming-response "")
            (ogent-ask--is-streaming nil)
            (ogent-context-preview-buffer-name (generate-new-buffer-name "*Ask*"))
            (ogent-ui--context-preview-window nil)
            sent)
        (unwind-protect
            (cl-letf (((symbol-function 'display-buffer) #'ignore)
                      ((symbol-function 'gptel-request)
                       (lambda (prompt &rest _) (setq sent prompt))))
              (ogent-ask-context-preview-toggle)
              (ogent-ask ogent--transient-prompt)
              (should (equal sent (with-current-buffer ogent-context-preview-buffer-name
                                    (buffer-string))))
              (if ogent-ask-include-buffer
                  (progn
                    (should (equal sent "# Selected region\nselected\n\n# Question\nExplain"))
                    (should-not (string-match-p "before\\|after" sent)))
                (should (equal sent "Explain"))))
          (when-let* ((preview (get-buffer ogent-context-preview-buffer-name)))
            (kill-buffer preview)))))))

(ert-deftest ogent-ui-ask-subtree-failure-stops-send ()
  "Refuse to send buffer or sibling content on an Org lookup failure."
  (with-temp-buffer
    (org-mode)
    (insert "* A\nHere\n* B\nSibling\n")
    (goto-char (point-min))
    (search-forward "Here")
    (let ((ogent-ask-include-buffer t)
          (ogent-ask--is-streaming nil)
          (ogent-ui--context-preview-window nil)
          sent)
      (dolist (build (list #'ignore (lambda (&rest _) (error "Lookup failed"))))
        (cl-letf (((symbol-function 'ogent-context-build-filtered) build)
                  ((symbol-function 'gptel-request)
                   (lambda (&rest _) (setq sent t))))
          (should-error (ogent-ask-context-preview-toggle) :type 'user-error)
          (should-error (ogent-ask "Explain") :type 'user-error)
          (should-not ogent-ask--is-streaming)
          (should-not sent))))))

(ert-deftest ogent-ui-ask-here-sends-inline-request-in-org-subtree ()
  "Inline ask delegates to the normal request pipeline inside an Org heading."
  (with-temp-buffer
    (org-mode)
    (insert "* Parent\n** Target subtree\nBody\n")
    (goto-char (point-min))
    (search-forward "Target subtree")
    (let (called)
      (cl-letf (((symbol-function 'ogent-request)
                 (lambda (question &rest _args)
                   (setq called question))))
        (ogent-ask-here "What should I do next?"))
      (should (equal called "What should I do next?")))))

(ert-deftest ogent-ui-ask-here-falls-back-before-first-org-heading ()
  "Inline ask falls back to popup ask when an Org buffer has no insertion heading."
  (with-temp-buffer
    (org-mode)
    (insert "Loose notes before any heading\n")
    (let (popup-called)
      (cl-letf (((symbol-function 'ogent-request)
                 (lambda (&rest _)
                   (error "ogent-request should not be called")))
                ((symbol-function 'ogent-ask)
                 (lambda (question)
                   (setq popup-called question))))
        (ogent-ask-here "What is this?"))
      (should (equal popup-called "What is this?")))))

;;; Inline Diff Display Tests

(ert-deftest ogent-ui-generate-diff-write ()
  "Test diff generation for write-file operations."
  (let* ((dir (ogent-test--provision-store-directory 'ui))
         (test-file (expand-file-name "diff-write.txt" dir)))
    ;; Write initial content
    (with-temp-file test-file
      (insert "line 1\nline 2\nline 3\n"))
    ;; Generate diff for new content
    (let ((diff (ogent-ui--generate-diff test-file "line 1\nline 2 modified\nline 3\n")))
      (should (stringp diff))
      (should (string-match-p "-line 2" diff))
      (should (string-match-p "\\+line 2 modified" diff)))))

(ert-deftest ogent-ui-generate-diff-edit ()
  "Test diff generation for edit-file operations."
  (let* ((dir (ogent-test--provision-store-directory 'ui))
         (test-file (expand-file-name "diff-edit.txt" dir)))
    ;; Write initial content
    (with-temp-file test-file
      (insert "function foo() {\n  return 42;\n}\n"))
    ;; Generate diff for string replacement
    (let ((diff (ogent-ui--generate-diff test-file nil
                                         "return 42;"
                                         "return 100;")))
      (should (stringp diff))
      (should (string-match-p "-.*return 42" diff))
      (should (string-match-p "\\+.*return 100" diff)))))

(ert-deftest ogent-ui-generate-diff-shows-every-change ()
  "Show changes to files containing NUL or invalid text in previews."
  (let ((test-file (make-temp-file "ogent-diff-bytes")))
    (unwind-protect
        (dolist (bytes '("a\0 one\n" "a\377\200 one\n"))
          (let ((coding-system-for-write 'no-conversion))
            (write-region bytes nil test-file nil 'silent))
          (let ((diff (ogent-ui--generate-diff test-file nil "one" "two")))
            (should (string-match-p "^-a.* one$" diff))
            (should (string-match-p "^\\+a.* two$" diff))))
      (delete-file test-file))))

(ert-deftest ogent-ui-generate-diff-new-file ()
  "Test diff generation for new file creation."
  (let* ((dir (ogent-test--provision-store-directory 'ui))
         ;; A never-created path simulates new file creation.
         (test-file (expand-file-name "diff-new-file.txt" dir)))
    ;; Generate diff for new content
    (let ((diff (ogent-ui--generate-diff test-file "new file content\n")))
      (should (stringp diff))
      (should (string-match-p "\\+new file content" diff)))))

(ert-deftest ogent-ui-insert-diff-block ()
  "Test diff block insertion."
  (with-temp-buffer
    (org-mode)
    (ogent-ui--insert-diff-block "test-diff-1" "/tmp/test.el"
                                 "--- a\n+++ b\n@@ -1 +1 @@\n-old\n+new\n"
                                 'pending)
    (goto-char (point-min))
    (should (search-forward "#+begin_diff test-diff-1" nil t))
    (should (search-forward "File: /tmp/test.el" nil t))
    (should (search-forward "[PENDING" nil t))
    (should (search-forward "#+end_diff" nil t))))

(ert-deftest ogent-ui-diff-fontification ()
  "Test diff syntax highlighting."
  (let ((fontified (ogent-ui--fontify-diff "--- a\n+++ b\n@@ -1 +1 @@\n-removed\n+added\n")))
    (should (stringp fontified))
    ;; Check that face properties were added
    (should (text-property-any 0 (length fontified) 'face 'ogent-diff-removed fontified))
    (should (text-property-any 0 (length fontified) 'face 'ogent-diff-added fontified))))

(ert-deftest ogent-ui-is-edit-tool-p ()
  "Test edit tool detection."
  (should (ogent-ui--is-edit-tool-p "write-file"))
  (should (ogent-ui--is-edit-tool-p "edit-file"))
  (should-not (ogent-ui--is-edit-tool-p "read-file"))
  (should-not (ogent-ui--is-edit-tool-p "bash"))
  (should-not (ogent-ui--is-edit-tool-p "glob")))

(ert-deftest ogent-ui-show-diff-for-tool ()
  "Test showing diff preview for edit tools."
  (let* ((dir (ogent-test--provision-store-directory 'ui))
         (test-file (expand-file-name "show-diff.txt" dir)))
    ;; Write initial content
    (with-temp-file test-file
      (insert "original content\n"))
    ;; Show diff in an org buffer
    (with-temp-buffer
      (org-mode)
      (let ((diff-id (ogent-ui--show-diff-for-tool
                      "write-file"
                      (list :file_path test-file
                            :content "new content\n"))))
        (should diff-id)
        (should (string-match-p "^ogent-diff-" diff-id))
        ;; Check diff info was stored
        (let ((info (gethash diff-id ogent-ui--pending-diffs)))
          (should info)
          (should (eq (plist-get info :status) 'pending))
          (should (equal (plist-get info :file-path) test-file)))
        ;; Check block was inserted
        (goto-char (point-min))
        (should (search-forward "#+begin_diff" nil t))))))

(ert-deftest ogent-ui-show-diff-for-tool-inline-diff ()
  "Inline diff preview path is selected when configured."
  (let ((ogent-ui-edit-preview-style 'inline-diff)
        (captured nil))
    (cl-letf (((symbol-function 'ogent-ui--inline-diff-available-p)
               (lambda () t))
              ((symbol-function 'ogent-ui--show-inline-diff-for-tool)
               (lambda (tool-name tool-args)
                 (setq captured (list tool-name tool-args))
                 "inline-diff-id")))
      (with-temp-buffer
        (org-mode)
        (let ((diff-id (ogent-ui--show-diff-for-tool
                        "write-file"
                        (list :file_path "/tmp/example.txt"
                              :content "new content\n"))))
          (should (equal diff-id "inline-diff-id"))
          (should (equal captured
                         (list "write-file"
                               (list :file_path "/tmp/example.txt"
                                     :content "new content\n"))))
          (goto-char (point-min))
          (should-not (search-forward "#+begin_diff" nil t)))))))

(ert-deftest ogent-ui-tool-edits-for-inline-diff-edit-file-replace-all ()
  "Inline diff edit builder expands replace-all edits."
  (let* ((dir (ogent-test--provision-store-directory 'ui))
         (test-file (expand-file-name "inline-edit.txt" dir)))
    (unwind-protect
        (progn
          (with-temp-file test-file
            (insert "foo\nbar\nfoo\n"))
          (let ((buffer (find-file-noselect test-file)))
            (with-current-buffer buffer
              (let ((edits (ogent-ui--tool-edits-for-inline-diff
                            "edit-file"
                            (list :file_path test-file
                                  :old_string "foo"
                                  :new_string "baz"
                                  :replace_all t)
                            buffer)))
                (should (= 2 (length edits)))
                (dolist (edit edits)
                  (should (equal (ogent-edit-old-text edit) "foo"))
                  (should (equal (ogent-edit-new-text edit) "baz"))
                  (let ((start (ogent-edit-start-pos edit))
                        (end (ogent-edit-end-pos edit)))
                    (should start)
                    (should end)
                    (should (string= (buffer-substring-no-properties start end)
                                     "foo"))))))))
      (when-let ((buf (get-file-buffer test-file)))
        (kill-buffer buf)))))

(ert-deftest ogent-ui-diff-accept ()
  "Test accepting a diff."
  (let* ((dir (ogent-test--provision-store-directory 'ui))
         (test-file (expand-file-name "diff-accept.txt" dir)))
    ;; Write initial content
    (with-temp-file test-file
      (insert "old content\n"))
    ;; Create and accept a diff
    (with-temp-buffer
      (org-mode)
      ;; Set up tool registry with write-file tool
      (let ((ogent-tool-registry
             '((:name write-file
                      :function ogent-tool--write-file
                      :description "Write file"
                      :args ((:name "file_path" :type "string")
                             (:name "content" :type "string"))))))
        (let ((diff-id (ogent-ui--show-diff-for-tool
                        "write-file"
                        (list :file_path test-file
                              :content "new content\n"))))
          ;; Move point into the diff block
          (goto-char (point-min))
          (search-forward "#+begin_diff")
          ;; Accept the diff
          (ogent-diff-accept)
          ;; Check status updated
          (let ((info (gethash diff-id ogent-ui--pending-diffs)))
            (should (eq (plist-get info :status) 'applied)))
          ;; Check file was updated
          (with-temp-buffer
            (insert-file-contents test-file)
            (should (string= (buffer-string) "new content\n"))))))))

(ert-deftest ogent-ui-diff-reject ()
  "Test rejecting a diff."
  (let* ((dir (ogent-test--provision-store-directory 'ui))
         (test-file (expand-file-name "diff-reject.txt" dir)))
    ;; Write initial content
    (with-temp-file test-file
      (insert "original content\n"))
    ;; Create and reject a diff
    (with-temp-buffer
      (org-mode)
      (let ((diff-id (ogent-ui--show-diff-for-tool
                      "write-file"
                      (list :file_path test-file
                            :content "modified content\n"))))
        ;; Move point into the diff block
        (goto-char (point-min))
        (search-forward "#+begin_diff")
        ;; Reject the diff
        (ogent-diff-reject)
        ;; Check status updated
        (let ((info (gethash diff-id ogent-ui--pending-diffs)))
          (should (eq (plist-get info :status) 'rejected)))
        ;; Check file was NOT modified
        (with-temp-buffer
          (insert-file-contents test-file)
          (should (string= (buffer-string) "original content\n")))))))

(ert-deftest ogent-ui-pending-diffs ()
  "Test listing pending diffs."
  (clrhash ogent-ui--pending-diffs)
  (let* ((dir (ogent-test--provision-store-directory 'ui))
         (test-file (expand-file-name "pending-diffs.txt" dir)))
    (with-temp-file test-file
      (insert "content\n"))
    (with-temp-buffer
      (org-mode)
      ;; Create two diffs
      (ogent-ui--show-diff-for-tool
       "write-file"
       (list :file_path test-file :content "a\n"))
      (ogent-ui--show-diff-for-tool
       "write-file"
       (list :file_path test-file :content "b\n"))
      ;; Both should be pending
      (should (= 2 (length (ogent-ui-pending-diffs)))))))

;;; Context Diff Tests

(ert-deftest ogent-ui-diff-strings-added ()
  "Detect added lines in context diff."
  (let* ((old "line 1\nline 2\nline 3")
         (new "line 1\nline 2\nline 2.5\nline 3")
         (diff (ogent-ui--diff-strings old new)))
    (should diff)
    (let ((added (seq-find (lambda (d) (eq (plist-get d :type) :added)) diff)))
      (should added)
      (should (equal (plist-get added :lines) '("line 2.5")))
      (should (= (plist-get added :line-number) 3)))))

(ert-deftest ogent-ui-diff-strings-removed ()
  "Detect removed lines in context diff."
  (let* ((old "line 1\nline 2\nline 3")
         (new "line 1\nline 3")
         (diff (ogent-ui--diff-strings old new)))
    (should diff)
    (let ((removed (seq-find (lambda (d) (eq (plist-get d :type) :removed)) diff)))
      (should removed)
      (should (equal (plist-get removed :lines) '("line 2")))
      (should (= (plist-get removed :line-number) 2)))))

(ert-deftest ogent-ui-diff-strings-no-change ()
  "No diff when strings are identical."
  (let* ((text "line 1\nline 2\nline 3")
         (diff (ogent-ui--diff-strings text text)))
    (should-not diff)))

(ert-deftest ogent-ui-diff-strings-multiple-changes ()
  "Detect multiple changes in one diff."
  (let* ((old "line 1\nline 2\nline 3\nline 4")
         (new "line 1\nline 2 modified\nline 3\nline 5")
         (diff (ogent-ui--diff-strings old new)))
    (should diff)
    ;; Should have both removed and added entries
    (should (seq-find (lambda (d) (eq (plist-get d :type) :removed)) diff))
    (should (seq-find (lambda (d) (eq (plist-get d :type) :added)) diff))))

(ert-deftest ogent-ui-apply-diff-overlays ()
  "Apply diff overlays to buffer."
  (with-temp-buffer
    (org-mode)
    (insert "line 1\nline 2\nline 3\n")
    (let ((diff '((:type :added :lines ("line 2") :line-number 2))))
      (ogent-ui--apply-diff-overlays diff)
      (should ogent-ui--diff-overlays)
      (should (= 1 (length ogent-ui--diff-overlays)))
      (let ((ov (car ogent-ui--diff-overlays)))
        (should (overlay-get ov 'ogent-diff))
        (should (eq (overlay-get ov 'face) 'ogent-context-diff-added))))))

(ert-deftest ogent-ui-clear-diff-overlays ()
  "Clear all diff overlays."
  (with-temp-buffer
    (org-mode)
    (insert "line 1\nline 2\nline 3\n")
    (let ((diff '((:type :added :lines ("line 2") :line-number 2))))
      (ogent-ui--apply-diff-overlays diff)
      (should ogent-ui--diff-overlays)
      (ogent-ui--clear-diff-overlays)
      (should-not ogent-ui--diff-overlays)
      ;; Overlays should be deleted from buffer
      (should-not (seq-find (lambda (ov) (overlay-get ov 'ogent-diff))
                            (overlays-in (point-min) (point-max)))))))

(ert-deftest ogent-ui-diff-overlays-multiple-lines ()
  "Apply overlays for multiple consecutive lines."
  (with-temp-buffer
    (org-mode)
    (insert "line 1\nline 2\nline 3\nline 4\n")
    (let ((diff '((:type :removed :lines ("line 2" "line 3") :line-number 2))))
      (ogent-ui--apply-diff-overlays diff)
      (should (= 2 (length ogent-ui--diff-overlays)))
      (dolist (ov ogent-ui--diff-overlays)
        (should (eq (overlay-get ov 'face) 'ogent-context-diff-removed))))))

(ert-deftest ogent-ui-context-preview-tracks-previous ()
  "Context preview stores previous context."
  (with-temp-buffer
    (org-mode)
    (insert "* Test\n")
    (let* ((ogent-context-preview-buffer-name "*test-context*")
           (buffer (get-buffer-create ogent-context-preview-buffer-name)))
      (unwind-protect
          (progn
            (with-current-buffer buffer
              (org-mode)
              (setq ogent-ui--previous-context nil)
              ;; First update
              (erase-buffer)
              (setq ogent-ui--previous-context nil)
              (insert "Root: test")
              (setq ogent-ui--previous-context "Root: test")
              (should (equal ogent-ui--previous-context "Root: test"))
              ;; Second update with diff
              (erase-buffer)
              (let ((previous ogent-ui--previous-context))
                (insert "Root: modified")
                (let ((diff (ogent-ui--diff-strings previous "Root: modified")))
                  (should diff)
                  (should (seq-find (lambda (d) (eq (plist-get d :type) :removed)) diff))
                  (should (seq-find (lambda (d) (eq (plist-get d :type) :added)) diff)))
                (setq ogent-ui--previous-context "Root: modified"))))
        (kill-buffer buffer)))))

(ert-deftest ogent-ui-context-preview-renders-send-payload ()
  "Context preview uses the same hydrated renderer as request dispatch."
  (ogent-test-with-fixture "data/fixture.org"
                           (lambda ()
                             (goto-char (point-min))
                             (search-forward "Root Overview")
                             (org-back-to-heading t)
                             (let* ((ogent-context-preview-buffer-name "*test-ogent-context-payload*")
                                    (ogent--transient-prompt "Preview prompt")
                                    (preview-buffer (get-buffer-create ogent-context-preview-buffer-name)))
                               (unwind-protect
                                   (progn
                                     (ogent-context-preview)
                                     (with-current-buffer preview-buffer
                                       (let ((payload (buffer-string)))
                                         (should (string-match-p "# User Prompt" payload))
                                         (should (string-match-p "Preview prompt" payload))
                                         (should (string-match-p "# Resolved @handles" payload))
                                         (should (string-match-p "Final supporting text" payload)))))
                                 (when (buffer-live-p preview-buffer)
                                   (kill-buffer preview-buffer)))))))

;;; Token Budget Preview Tests (bead ogent-3im)

(ert-deftest ogent-ui-token-budget-line-renders-estimate ()
  "Budget line labels the heuristic estimate with '~'."
  (let ((ogent-analytics-chars-per-token 4.0))
    (should (equal (ogent-ui-token-budget-line (make-string 40 ?x) nil)
                   "~10 tokens"))))

(ert-deftest ogent-ui-token-budget-line-warns-at-window-boundary ()
  "Warning fires exactly when the estimate reaches :context-window."
  (let ((ogent-analytics-chars-per-token 4.0)
        (model '(:id "tiny" :context-window 10)))
    ;; 9 tokens: one below the window - silent.
    (should (equal (ogent-ui-token-budget-line (make-string 36 ?x) model)
                   "~9 tokens"))
    ;; 10 tokens: at the boundary - warns.
    (should (equal (ogent-ui-token-budget-line (make-string 40 ?x) model)
                   "~10 tokens (may exceed tiny's 10-token context window)"))))

(ert-deftest ogent-ui-token-budget-line-unknown-window-stays-silent ()
  "A model without :context-window never produces a warning."
  (let ((ogent-analytics-chars-per-token 4.0))
    (should (equal (ogent-ui-token-budget-line (make-string 4000 ?x)
                                               '(:id "unbounded"))
                   "~1000 tokens"))
    (should (equal (ogent-ui-token-budget-line (make-string 4000 ?x) nil)
                   "~1000 tokens"))))

(ert-deftest ogent-ui-token-budget-line-multiplies-fanout-members ()
  "A fan-out member count multiplies the displayed estimate."
  (let ((ogent-analytics-chars-per-token 4.0))
    (should (equal (ogent-ui-token-budget-line (make-string 40 ?x) nil 3)
                   "3 x ~10 tokens"))
    ;; A single member renders like a plain request.
    (should (equal (ogent-ui-token-budget-line (make-string 40 ?x) nil 1)
                   "~10 tokens"))
    ;; The per-member estimate still drives the window warning.
    (should (equal (ogent-ui-token-budget-line
                    (make-string 40 ?x) '(:id "tiny" :context-window 10) 3)
                   "3 x ~10 tokens (may exceed tiny's 10-token context window)"))))

(ert-deftest ogent-ui-token-budget-model-picks-tightest-window ()
  "Tightest declared window wins; windowless sets return nil."
  (let ((wide '(:id "wide" :context-window 100))
        (tight '(:id "tight" :context-window 10))
        (unknown '(:id "unknown")))
    (should (eq tight (ogent-ui-token-budget-model
                       (list wide tight unknown))))
    (should (eq tight (ogent-ui-token-budget-model (list tight wide))))
    (should-not (ogent-ui-token-budget-model (list unknown)))
    (should-not (ogent-ui-token-budget-model nil))))

(ert-deftest ogent-ui-context-preview-header-shows-token-estimate ()
  "Preview header line carries the '~N tokens' estimate, nothing more.
The shipped default model's documented window dwarfs the fixture
payload, so the anchored match also proves no spurious warning."
  (ogent-test-with-fixture "data/fixture.org"
                           (lambda ()
                             (goto-char (point-min))
                             (search-forward "Root Overview")
                             (org-back-to-heading t)
                             (let* ((ogent-context-preview-buffer-name "*test-ogent-context-budget*")
                                    (ogent--transient-prompt "Preview prompt")
                                    (ogent-ui--selected-models nil)
                                    (gptel-model nil)
                                    (preview-buffer (get-buffer-create ogent-context-preview-buffer-name)))
                               (unwind-protect
                                   (progn
                                     (ogent-context-preview)
                                     (with-current-buffer preview-buffer
                                       (should (stringp header-line-format))
                                       (should (string-match-p "\\`~[0-9]+ tokens\\'"
                                                               header-line-format))))
                                 (when (buffer-live-p preview-buffer)
                                   (kill-buffer preview-buffer)))))))

(ert-deftest ogent-ui-context-preview-header-warns-past-model-window ()
  "Preview header warns once the estimate reaches the model's window."
  (ogent-test-with-fixture "data/fixture.org"
                           (lambda ()
                             (goto-char (point-min))
                             (search-forward "Root Overview")
                             (org-back-to-heading t)
                             (let* ((ogent-model-registry
                                     '((:id "tiny-window" :backend gptel-openai :stream? t
                                            :context-window 1)))
                                    (ogent-default-model "tiny-window")
                                    (ogent-model-roles nil)
                                    (ogent-ui--selected-models nil)
                                    (gptel-model nil)
                                    (ogent-context-preview-buffer-name "*test-ogent-context-warn*")
                                    (ogent--transient-prompt "Preview prompt")
                                    (preview-buffer (get-buffer-create ogent-context-preview-buffer-name)))
                               (unwind-protect
                                   (progn
                                     (ogent-context-preview)
                                     (with-current-buffer preview-buffer
                                       (should (string-match-p
                                                "may exceed tiny-window's 1-token context window"
                                                header-line-format))))
                                 (when (buffer-live-p preview-buffer)
                                   (kill-buffer preview-buffer)))))))

(ert-deftest ogent-ui-context-preview-header-silent-without-window ()
  "An effective model without :context-window never warns in the header."
  (ogent-test-with-fixture "data/fixture.org"
                           (lambda ()
                             (goto-char (point-min))
                             (search-forward "Root Overview")
                             (org-back-to-heading t)
                             (let* ((ogent-model-registry
                                     '((:id "no-window" :backend gptel-openai :stream? t)))
                                    (ogent-default-model "no-window")
                                    (ogent-model-roles nil)
                                    (ogent-ui--selected-models nil)
                                    (gptel-model nil)
                                    (ogent-context-preview-buffer-name "*test-ogent-context-silent*")
                                    (ogent--transient-prompt "Preview prompt")
                                    (preview-buffer (get-buffer-create ogent-context-preview-buffer-name)))
                               (unwind-protect
                                   (progn
                                     (ogent-context-preview)
                                     (with-current-buffer preview-buffer
                                       (should (string-match-p "\\`~[0-9]+ tokens\\'"
                                                               header-line-format))))
                                 (when (buffer-live-p preview-buffer)
                                   (kill-buffer preview-buffer)))))))

(ert-deftest ogent-ui-context-preview-header-multiplies-selected-models ()
  "A live fan-out selection multiplies the preview estimate."
  (ogent-test-with-fixture "data/fixture.org"
                           (lambda ()
                             (goto-char (point-min))
                             (search-forward "Root Overview")
                             (org-back-to-heading t)
                             (let* ((ogent-ui--selected-models
                                     '("gpt-5.6-sol" "claude-sonnet-5"))
                                    (gptel-model nil)
                                    (ogent-context-preview-buffer-name "*test-ogent-context-fanout*")
                                    (ogent--transient-prompt "Preview prompt")
                                    (preview-buffer (get-buffer-create ogent-context-preview-buffer-name)))
                               (unwind-protect
                                   (progn
                                     (ogent-context-preview)
                                     (with-current-buffer preview-buffer
                                       (should (string-match-p "\\`2 x ~[0-9]+ tokens"
                                                               header-line-format))))
                                 (when (buffer-live-p preview-buffer)
                                   (kill-buffer preview-buffer)))))))

;;; Error Collection and Display Tests

(ert-deftest ogent-ui-record-error ()
  "Test error recording."
  (let ((ogent-ui--error-history nil))
    (with-temp-buffer
      (org-mode)
      (let* ((request (make-ogent-ui-request
                       :id "test-error-req"
                       :model '(:id "gpt-4o-mini")
                       :context '(:root nil)
                       :prompt "Test prompt"
                       :buffer (current-buffer)
                       :marker (point-marker)))
             (record (ogent-ui--record-error request "API rate limit exceeded")))
        (should record)
        (should (= 1 (length ogent-ui--error-history)))
        (should (equal (plist-get record :error) "API rate limit exceeded"))
        (should (equal (plist-get record :model) "gpt-4o-mini"))
        (should (equal (plist-get record :request-id) "test-error-req"))
        (should (equal (plist-get record :prompt) "Test prompt"))
        (should (plist-get record :timestamp))))))

(ert-deftest ogent-ui-error-history-limit ()
  "Test error history is limited to 50 entries."
  (let ((ogent-ui--error-history nil))
    (with-temp-buffer
      (org-mode)
      (dotimes (i 60)
        (let ((request (make-ogent-ui-request
                        :id (format "req-%d" i)
                        :model '(:id "test-model")
                        :context '(:root nil)
                        :prompt "test"
                        :buffer (current-buffer)
                        :marker (point-marker))))
          (ogent-ui--record-error request (format "Error %d" i))))
      ;; Should be capped at 50
      (should (= 50 (length ogent-ui--error-history)))
      ;; Most recent error should be first
      (should (string-match-p "Error 59" (plist-get (car ogent-ui--error-history) :error))))))

(ert-deftest ogent-ui-format-error-for-display ()
  "Test error formatting for display."
  (let* ((timestamp (encode-time 0 30 12 13 12 2025))
         (record (list :timestamp timestamp
                       :model "claude-3.5-sonnet"
                       :error "Connection timeout"
                       :request-id "req-123"
                       :prompt "This is a test prompt that is quite long and should be truncated"))
         (formatted (ogent-ui--format-error-for-display record)))
    (should (stringp formatted))
    (should (string-match-p "\\*\\* \\[2025-12-13 12:30:00\\]" formatted))
    (should (string-match-p "claude-3.5-sonnet" formatted))
    (should (string-match-p "Connection timeout" formatted))
    (should (string-match-p "req-123" formatted))))

(ert-deftest ogent-ui-surface-error-creates-buffer ()
  "Test that surfacing error creates and displays buffer."
  (let ((ogent-ui--error-history nil)
        (ogent-errors-buffer-name "*test-ogent-errors*"))
    (unwind-protect
        (with-temp-buffer
          (org-mode)
          (let ((request (make-ogent-ui-request
                          :id "surface-test"
                          :model '(:id "test-model")
                          :context '(:root nil)
                          :prompt "test"
                          :buffer (current-buffer)
                          :marker (point-marker))))
            (ogent-ui--surface-error request "Test error message")
            ;; Error should be recorded
            (should (= 1 (length ogent-ui--error-history)))
            ;; Buffer should exist
            (let ((error-buffer (get-buffer ogent-errors-buffer-name)))
              (should error-buffer)
              (with-current-buffer error-buffer
                (goto-char (point-min))
                (should (search-forward "* Error History" nil t))
                (should (search-forward "Test error message" nil t))))))
      ;; Cleanup
      (when-let ((buf (get-buffer ogent-errors-buffer-name)))
        (kill-buffer buf)))))

(ert-deftest ogent-ui-clear-errors ()
  "Test clearing error history."
  (let ((ogent-ui--error-history '((:error "test")))
        (ogent-errors-buffer-name "*test-ogent-errors*"))
    (unwind-protect
        (progn
          (ogent-ui--update-error-buffer)
          ;; Simulate yes-or-no-p returning t
          (cl-letf (((symbol-function 'yes-or-no-p) (lambda (_) t)))
            (ogent-clear-errors))
          ;; History should be cleared
          (should (null ogent-ui--error-history))
          ;; Buffer should show no errors
          (let ((buffer (get-buffer ogent-errors-buffer-name)))
            (when buffer
              (with-current-buffer buffer
                (goto-char (point-min))
                (should (search-forward "No errors recorded" nil t))))))
      ;; Cleanup
      (when-let ((buf (get-buffer ogent-errors-buffer-name)))
        (kill-buffer buf)))))

(ert-deftest ogent-ui-show-errors ()
  "Test show-errors command."
  (let ((ogent-ui--error-history nil)
        (ogent-errors-buffer-name "*test-ogent-errors*"))
    (unwind-protect
        (with-temp-buffer
          (org-mode)
          (let ((request (make-ogent-ui-request
                          :id "show-test"
                          :model '(:id "test-model")
                          :context '(:root nil)
                          :prompt "test"
                          :buffer (current-buffer)
                          :marker (point-marker))))
            (ogent-ui--record-error request "Error to show")
            ;; Show errors should display buffer and select window
            (ogent-show-errors)
            ;; Window should be selected
            (should ogent-ui--error-window)
            (should (window-live-p ogent-ui--error-window))
            (should (equal (buffer-name (window-buffer ogent-ui--error-window))
                           ogent-errors-buffer-name))))
      ;; Cleanup
      (when (and ogent-ui--error-window (window-live-p ogent-ui--error-window))
        (delete-window ogent-ui--error-window))
      (when-let ((buf (get-buffer ogent-errors-buffer-name)))
        (kill-buffer buf)))))

(ert-deftest ogent-ui-insert-error-block-surfaces-error ()
  "Test that inserting error block also surfaces it."
  (let ((ogent-ui--error-history nil)
        (ogent-errors-buffer-name "*test-ogent-errors*"))
    (unwind-protect
        (with-temp-buffer
          (org-mode)
          (insert "* Test\n\n")
          (let ((request (make-ogent-ui-request
                          :id "insert-test"
                          :model '(:id "test-model")
                          :context '(:root nil)
                          :prompt "test"
                          :buffer (current-buffer)
                          :marker (copy-marker (point) t))))
            (ogent-ui--insert-error-block request "Insertion test error")
            ;; Error block should be inserted
            (goto-char (point-min))
            (should (search-forward "#+begin_quote ogent-error" nil t))
            (should (search-forward "Insertion test error" nil t))
            ;; Error should also be surfaced
            (should (= 1 (length ogent-ui--error-history)))
            (let ((error-buffer (get-buffer ogent-errors-buffer-name)))
              (should error-buffer)
              (with-current-buffer error-buffer
                (goto-char (point-min))
                (should (search-forward "Insertion test error" nil t))))))
      ;; Cleanup
      (when-let ((buf (get-buffer ogent-errors-buffer-name)))
        (kill-buffer buf)))))

(ert-deftest ogent-ui-session-buffer-appends-at-end ()
  "Session buffers always append new requests at point-max."
  (let ((text-buffer (get-buffer-create "*test-append-end*")))
    (unwind-protect
        (with-current-buffer text-buffer
          (fundamental-mode)
          (let ((companion (ogent-companion-get-or-create)))
            (with-current-buffer companion
              ;; Verify it's marked as session buffer
              (should ogent-session-buffer-p)
              ;; Add initial content
              (goto-char (point-max))
              (insert "* First Request\n** Response\nFirst response here\n\n")
              (let ((first-request-pos (save-excursion
                                         (goto-char (point-min))
                                         (search-forward "* First Request")
                                         (line-beginning-position))))
                ;; Move point to beginning (simulating user scrolling up)
                (goto-char (point-min))
                (should (= (point) (point-min)))
                ;; Create a new response block
                (let* ((model '(:id "test-model" :backend gptel-openai))
                       (_block (ogent-ui--create-response-block
                                "Second request" '() model)))
                  ;; New content should be at end, after First Request
                  (goto-char (point-min))
                  (search-forward "* First Request")
                  (should (search-forward "** Request: Second request"))
                  ;; Verify First Request position hasn't changed
                  (goto-char (point-min))
                  (search-forward "* First Request")
                  (should (= (line-beginning-position) first-request-pos)))))
            (kill-buffer companion)))
      (kill-buffer text-buffer))))

(ert-deftest ogent-ui-session-buffer-appends-regardless-of-point ()
  "New requests append at end even when point is in middle of buffer."
  (let ((text-buffer (get-buffer-create "*test-append-middle*")))
    (unwind-protect
        (with-current-buffer text-buffer
          (fundamental-mode)
          (let ((companion (ogent-companion-get-or-create)))
            (with-current-buffer companion
              (should ogent-session-buffer-p)
              ;; Add multiple requests
              (goto-char (point-max))
              (insert "** Request 1\n*** Response\nResponse 1\n\n")
              (insert "** Request 2\n*** Response\nResponse 2\n\n")
              ;; Position in the middle
              (goto-char (point-min))
              (search-forward "Request 1")
              (let ((middle-point (point)))
                ;; Create new request (point is in middle)
                (let* ((model '(:id "test-model"))
                       (_block (ogent-ui--create-response-block
                                "Request 3" '() model)))
                  ;; Should be at end, after Request 2
                  (goto-char (point-min))
                  (search-forward "** Request 1")
                  (search-forward "** Request 2")
                  (should (search-forward "** Request: Request 3"))
                  ;; Middle content position should be unchanged
                  (goto-char (point-min))
                  (search-forward "Request 1")
                  (should (= (point) middle-point)))))
            (kill-buffer companion)))
      (kill-buffer text-buffer))))

(ert-deftest ogent-ui-regular-org-respects-current-position ()
  "Regular Org buffers insert requests as children of the current heading."
  (ogent-test-with-fixture "data/fixture.org"
                           (lambda ()
                             ;; Regular org file should not be marked as session buffer
                             (should-not ogent-session-buffer-p)
                             ;; Find a specific heading
                             (goto-char (point-min))
                             (search-forward "Root Overview")
                             (org-back-to-heading t)
                             (let ((start-pos (point)))
                               ;; Create response block
                               (let* ((model '(:id "test-model"))
                                      (_block (ogent-ui--create-response-block
                                               "Test at heading" '() model)))
                                 ;; Should insert after current subtree (Root Overview + children)
                                 ;; Verify it comes after Deep Note (end of subtree)
                                 (goto-char start-pos)
                                 (should (search-forward "Deep Note"))
                                 (should (search-forward "** Request: Test at heading"))
                                 ;; But before Appendix Note (next top-level heading)
                                 (should (search-forward "* Appendix Note")))))))

(ert-deftest ogent-ui-request-under-nested-task-keeps-next-sibling-heading ()
  "Nested task requests do not merge streamed text with the following sibling."
  (with-temp-buffer
    (org-mode)
    (insert "* Parent\n"
            "** TODO Submit California DE 4 to employer\n"
            "Owner downloads Form DE 4.\n"
            "** TODO Decide California withholding catch-up amount\n"
            "After employer confirms the switch.\n")
    (goto-char (point-min))
    (search-forward "Submit California DE 4")
    (org-back-to-heading t)
    (let ((ogent-ui--selected-models '("gpt-4o-mini")))
      (cl-letf (((symbol-function 'gptel-request)
                 (lambda (_prompt &rest args)
                   (when-let ((callback (plist-get args :callback)))
                     (funcall callback "Direct PDF link for DE 4" nil)
                     (funcall callback nil '(:done t)))
                   'mock-request)))
        (ogent-request "get me a download link for de 4" '("gpt-4o-mini"))))
    (goto-char (point-min))
    (should (re-search-forward
             "^\\*\\*\\* Request: get me a download link for de 4"
             nil t))
    (should (re-search-forward "^\\*\\*\\*\\* Response (gpt-4o-mini)" nil t))
    (should (re-search-forward
             "^\\*\\* TODO Decide California withholding catch-up amount"
             nil t))
    (should-not (string-match-p
                 "DE 4\\*\\* TODO Decide"
                 (buffer-string)))))

(ert-deftest ogent-ui-session-buffer-multiple-requests ()
  "Session buffer correctly handles multiple sequential requests."
  (let ((text-buffer (get-buffer-create "*test-multi-append*")))
    (unwind-protect
        (with-current-buffer text-buffer
          (fundamental-mode)
          (let ((companion (ogent-companion-get-or-create)))
            (with-current-buffer companion
              (should ogent-session-buffer-p)
              ;; Create multiple requests from different cursor positions
              (goto-char (point-min))
              (let* ((model '(:id "test-model"))
                     (_block1 (ogent-ui--create-response-block "First" '() model)))
                (goto-char (point-min))  ; Reset to top
                (let ((_block2 (ogent-ui--create-response-block "Second" '() model)))
                  (goto-char (1+ (point-min)))  ; Some random position
                  (let ((_block3 (ogent-ui--create-response-block "Third" '() model)))
                    ;; All should be in order at end (after * Session heading)
                    (goto-char (point-min))
                    (search-forward "* Session")
                    (should (search-forward "** Request: First"))
                    (should (search-forward "** Request: Second"))
                    (should (search-forward "** Request: Third"))
                    ;; No more requests after Third
                    (should-not (search-forward "** Request:" nil t))))))
            (kill-buffer companion)))
      (kill-buffer text-buffer))))

(ert-deftest ogent-ui-auto-scroll-enabled-on-request ()
  "Auto-scroll is enabled when a new request starts."
  (ogent-test-with-fixture "data/fixture.org"
                           (lambda ()
                             (goto-char (point-min))
                             (search-forward "Details Block")
                             (org-back-to-heading t)
                             (let ((ogent-auto-scroll t)
                                   (ogent-ui--selected-models '("gpt-4o-mini")))
                               (cl-letf (((symbol-function 'gptel-request)
                                          (lambda (_prompt &rest args)
                                            ;; Verify auto-scroll was enabled when request registered
                                            (should ogent--auto-scroll-enabled)
                                            (when-let ((callback (plist-get args :callback)))
                                              (funcall callback "Test" nil)
                                              (funcall callback nil '(:done t)))
                                            'mock-request)))
                                 (ogent-request "Test prompt" '("gpt-4o-mini")))))))

(ert-deftest ogent-ui-auto-scroll-respects-global-disable ()
  "Auto-scroll is not enabled when globally disabled."
  (ogent-test-with-fixture "data/fixture.org"
                           (lambda ()
                             (goto-char (point-min))
                             (search-forward "Details Block")
                             (org-back-to-heading t)
                             (let ((ogent-auto-scroll nil)
                                   (ogent-ui--selected-models '("gpt-4o-mini")))
                               (cl-letf (((symbol-function 'gptel-request)
                                          (lambda (_prompt &rest args)
                                            ;; Verify auto-scroll was NOT enabled
                                            (should-not ogent--auto-scroll-enabled)
                                            (when-let ((callback (plist-get args :callback)))
                                              (funcall callback "Test" nil)
                                              (funcall callback nil '(:done t)))
                                            'mock-request)))
                                 (ogent-request "Test prompt" '("gpt-4o-mini")))))))

(ert-deftest ogent-ui-at-window-bottom-p-detects-position ()
  "ogent-ui--at-window-bottom-p correctly detects if at bottom."
  (with-temp-buffer
    (insert "Line 1\nLine 2\nLine 3\nLine 4\nLine 5\n")
    (goto-char (point-max))
    (should (ogent-ui--at-window-bottom-p))))

(ert-deftest ogent-ui-streaming-preserves-scrolled-away-window ()
  "Streaming does not pull a scrolled-away window to the response tail."
  (with-temp-buffer
    (switch-to-buffer (current-buffer))
    (org-mode)
    (dotimes (i 120)
      (insert (format "line %03d\n" i)))
    (let* ((win (selected-window))
           (marker (copy-marker (point-max) t))
           (request (make-ogent-ui-request
                     :id "scroll-away"
                     :model (list :id "test-model")
                     :buffer (current-buffer)
                     :marker marker)))
      (set-window-start win (point-min) t)
      (set-window-point win (point-min))
      (let ((before-start (window-start win))
            (before-point (window-point win))
            (ogent-auto-scroll t)
            (ogent--auto-scroll-enabled t))
        (ogent-ui--append-response request "streamed text\n")
        (should (= (window-start win) before-start))
        (should (= (window-point win) before-point))
        (should-not ogent--auto-scroll-enabled)))))

(ert-deftest ogent-ui-streaming-follows-visible-response-tail ()
  "Streaming keeps following when the response tail is visible."
  (with-temp-buffer
    (switch-to-buffer (current-buffer))
    (org-mode)
    (dotimes (i 20)
      (insert (format "line %03d\n" i)))
    (let* ((win (selected-window))
           (marker (copy-marker (point-max) t))
           (request (make-ogent-ui-request
                     :id "scroll-follow"
                     :model (list :id "test-model")
                     :buffer (current-buffer)
                     :marker marker)))
      (goto-char (point-max))
      (set-window-point win (point-max))
      (let ((ogent-auto-scroll t)
            (ogent--auto-scroll-enabled t))
        (ogent-ui--append-response request "streamed text\n")
        (should (= (window-point win) (marker-position marker)))
        (should ogent--auto-scroll-enabled)))))

;;; Heading Shift Tests

(defun ogent-ui-tests--shift (text &optional level)
  "Return TEXT as streamed under a Response heading at LEVEL."
  (with-temp-buffer
    (ogent-ui--insert-streamed-text text level)
    (buffer-string)))

(ert-deftest ogent-ui-shift-org-headings-basic ()
  "Shift single-level org headings by response heading level."
  (let ((ogent-shift-response-headings t))
    ;; Level 1 heading becomes level 4 (1 + 3)
    (should (equal (ogent-ui-tests--shift "* Heading\n")
                   "**** Heading\n"))
    ;; Level 2 heading becomes level 5 (2 + 3)
    (should (equal (ogent-ui-tests--shift "** Subheading\n")
                   "***** Subheading\n"))
    ;; Level 3 heading becomes level 6 (3 + 3)
    (should (equal (ogent-ui-tests--shift "*** Deep\n")
                   "****** Deep\n"))
    ;; Nested task responses shift by their actual Response heading depth.
    (should (equal (ogent-ui-tests--shift "* Heading\n" 4)
                   "***** Heading\n"))))

(ert-deftest ogent-ui-shift-org-headings-mixed-content ()
  "Shift headings in mixed content without affecting other text."
  (let ((ogent-shift-response-headings t))
    (should (equal (ogent-ui-tests--shift
                    "Some text\n* Heading\nMore text\n** Another\n")
                   "Some text\n**** Heading\nMore text\n***** Another\n"))))

(ert-deftest ogent-ui-shift-org-headings-keeps-blocks-whole ()
  "Keep heading-like text inside blocks across chunk boundaries."
  (let* ((ogent-shift-response-headings t)
         (code (concat "* item\n** nested\n*bold*\n#+begin_src c\n* ptr;\n"
                       "#+end_src\n* last\n"))
         (text (concat "* #+begin_src usage\n#+begin_example\n" code
                       "#+END_EXAMPLE\n* After\n")))
    (dolist (chunks (list (list text) (mapcar #'char-to-string text)))
      (with-temp-buffer
        (org-mode)
        (dolist (chunk chunks)
          (ogent-ui--insert-streamed-text chunk 3))
        (should (equal (org-map-entries
                        (lambda ()
                          (list (org-current-level) (org-get-heading t t t t))))
                       '((4 "#+begin_src usage") (4 "After"))))
        (should (equal (org-element-map (org-element-parse-buffer)
                           'example-block
                         (lambda (block) (org-element-property :value block)))
                       (list code)))))))

(ert-deftest ogent-ui-shift-org-headings-preserves-emphasis ()
  "Don't shift emphasis markers like *bold* or **strong**."
  (let ((ogent-shift-response-headings t))
    ;; Inline emphasis should not be affected
    (should (equal (ogent-ui-tests--shift "This is *bold* text\n")
                   "This is *bold* text\n"))
    ;; Emphasis at start of line but not a heading (no space after)
    (should (equal (ogent-ui-tests--shift "*bold* at start\n")
                   "*bold* at start\n"))))

(ert-deftest ogent-ui-shift-org-headings-disabled ()
  "When disabled, headings are not shifted."
  (let ((ogent-shift-response-headings nil))
    (should (equal (ogent-ui-tests--shift "* Heading\n")
                   "* Heading\n"))))

(ert-deftest ogent-ui-shift-org-headings-empty-heading ()
  "Handle headings with no title (just stars and newline)."
  (let ((ogent-shift-response-headings t))
    ;; Heading with just stars and newline
    (should (equal (ogent-ui-tests--shift "*\n")
                   "****\n"))
    (should (equal (ogent-ui-tests--shift "**\n")
                   "*****\n"))))

(ert-deftest ogent-ui-streaming-shifts-headings ()
  "Streaming response chunks have headings shifted."
  (ogent-test-with-fixture "data/fixture.org"
                           (lambda ()
                             (goto-char (point-min))
                             (search-forward "Details Block")
                             (org-back-to-heading t)
                             (let ((ogent-shift-response-headings t)
                                   (ogent-ui--selected-models '("gpt-4o-mini")))
                               (cl-letf (((symbol-function 'gptel-request)
                                          (lambda (_prompt &rest args)
                                            (when-let ((callback (plist-get args :callback)))
                                              ;; Simulate LLM returning an org heading
                                              (funcall callback "Here's a heading:\n* My Heading\nContent\n" nil)
                                              (funcall callback nil '(:done t)))
                                            'mock-request)))
                                 (ogent-request "Test prompt" '("gpt-4o-mini"))
                                 (save-excursion
                                   (goto-char (point-min))
                                   ;; The heading should be shifted to level 4
                                   (should (search-forward "**** My Heading" nil t))
                                   ;; Original level 1 heading should NOT exist
                                   (goto-char (point-min))
                                   (should-not (search-forward "\n* My Heading" nil t))))))))

;;; Streaming Edge Cases

(ert-deftest ogent-ui-streaming-empty-chunks ()
  "Test streaming with empty chunks interspersed."
  (ogent-test-with-fixture "data/fixture.org"
                           (lambda ()
                             (goto-char (point-min))
                             (search-forward "Details Block")
                             (org-back-to-heading t)
                             (let ((ogent-ui--selected-models '("gpt-4o-mini")))
                               (ogent-test-with-streaming-mock '("Hello" "" " " "world" "" "!")
                                 (ogent-request "Test prompt" '("gpt-4o-mini"))
                                 (save-excursion
                                   (goto-char (point-min))
                                   ;; Empty chunks should be handled gracefully
                                   (should (search-forward "Hello world!" nil t))))))))

(ert-deftest ogent-ui-streaming-unicode-chunks ()
  "Test streaming with unicode characters split across chunks."
  (ogent-test-with-fixture "data/fixture.org"
                           (lambda ()
                             (goto-char (point-min))
                             (search-forward "Details Block")
                             (org-back-to-heading t)
                             (let ((ogent-ui--selected-models '("gpt-4o-mini")))
                               (ogent-test-with-streaming-mock '("Hello " "world " "from " "Emacs")
                                 (ogent-request "Test prompt" '("gpt-4o-mini"))
                                 (save-excursion
                                   (goto-char (point-min))
                                   (should (search-forward "Hello world from Emacs" nil t))))))))

(ert-deftest ogent-ui-streaming-large-response ()
  "Test streaming with many small chunks."
  (ogent-test-with-fixture "data/fixture.org"
                           (lambda ()
                             (goto-char (point-min))
                             (search-forward "Details Block")
                             (org-back-to-heading t)
                             (let ((ogent-ui--selected-models '("gpt-4o-mini"))
                                   ;; Generate 100 small chunks
                                   (chunks (make-list 100 "x")))
                               (ogent-test-with-streaming-mock chunks
                                 (ogent-request "Test prompt" '("gpt-4o-mini"))
                                 (save-excursion
                                   (goto-char (point-min))
                                   ;; Should have 100 x's concatenated
                                   (should (search-forward (make-string 100 ?x) nil t))))))))

(ert-deftest ogent-ui-streaming-error-mid-stream ()
  "Test error occurring after partial response."
  (ogent-test-with-fixture "data/fixture.org"
                           (lambda ()
                             (goto-char (point-min))
                             (search-forward "Details Block")
                             (org-back-to-heading t)
                             (let ((ogent-ui--selected-models '("gpt-4o-mini")))
                               (cl-letf (((symbol-function 'gptel-request)
                                          (lambda (_prompt &rest args)
                                            (when-let ((callback (plist-get args :callback)))
                                              ;; First some content arrives
                                              (funcall callback "Partial response..." nil)
                                              ;; Then an error occurs
                                              (funcall callback nil '(:error "Connection reset")))
                                            'mock-request)))
                                 (ogent-request "Test prompt" '("gpt-4o-mini"))
                                 (save-excursion
                                   (goto-char (point-min))
                                   ;; Partial content should still be present
                                   (should (search-forward "Partial response..." nil t))
                                   ;; Error should be recorded
                                   (should (>= (length ogent-ui--error-history) 1))))))))

(ert-deftest ogent-ui-streaming-newlines-preserved ()
  "Test that newlines in streamed content are preserved."
  (ogent-test-with-fixture "data/fixture.org"
                           (lambda ()
                             (goto-char (point-min))
                             (search-forward "Details Block")
                             (org-back-to-heading t)
                             (let ((ogent-ui--selected-models '("gpt-4o-mini")))
                               (ogent-test-with-streaming-mock '("Line 1\n" "Line 2\n" "Line 3")
                                 (ogent-request "Test prompt" '("gpt-4o-mini"))
                                 (save-excursion
                                   (goto-char (point-min))
                                   (should (search-forward "Line 1\nLine 2\nLine 3" nil t))))))))

(ert-deftest ogent-ui-streaming-code-block-content ()
  "Test streaming content that includes org code blocks."
  (ogent-test-with-fixture "data/fixture.org"
                           (lambda ()
                             (goto-char (point-min))
                             (search-forward "Details Block")
                             (org-back-to-heading t)
                             (let ((ogent-ui--selected-models '("gpt-4o-mini")))
                               (ogent-test-with-streaming-mock
                                   '("Here's code:\n" "#+begin_src elisp\n" "(message \"hi\")\n" "#+end_src")
                                 (ogent-request "Test prompt" '("gpt-4o-mini"))
                                 (save-excursion
                                   (goto-char (point-min))
                                   ;; The nested code block should be preserved
                                   (should (search-forward "#+begin_src elisp" nil t))
                                   (should (search-forward "(message \"hi\")" nil t))))))))

;;; Error Injection Tests

(ert-deftest ogent-ui-error-api-rate-limit ()
  "Test handling of API rate limit error."
  (ogent-test-with-fixture "data/fixture.org"
                           (lambda ()
                             (goto-char (point-min))
                             (search-forward "Details Block")
                             (org-back-to-heading t)
                             (let ((ogent-ui--selected-models '("gpt-4o-mini"))
                                   (ogent-ui--error-history nil))
                               (ogent-test-with-error-mock "Rate limit exceeded. Please retry after 60 seconds."
                                 (ogent-request "Test prompt" '("gpt-4o-mini"))
                                 ;; Error should be recorded in history
                                 (should (= 1 (length ogent-ui--error-history)))
                                 (should (string-match-p "Rate limit"
                                                         (plist-get (car ogent-ui--error-history) :error))))))))

(ert-deftest ogent-ui-error-invalid-api-key ()
  "Test handling of invalid API key error."
  (ogent-test-with-fixture "data/fixture.org"
                           (lambda ()
                             (goto-char (point-min))
                             (search-forward "Details Block")
                             (org-back-to-heading t)
                             (let ((ogent-ui--selected-models '("gpt-4o-mini"))
                                   (ogent-ui--error-history nil))
                               (ogent-test-with-error-mock "Invalid API key provided"
                                 (ogent-request "Test prompt" '("gpt-4o-mini"))
                                 (should (= 1 (length ogent-ui--error-history)))
                                 (should (string-match-p "Invalid API key"
                                                         (plist-get (car ogent-ui--error-history) :error))))))))

(ert-deftest ogent-ui-provider-access-error-detection ()
  "Provider access error detection is narrow enough for retries."
  (should (ogent-ui--provider-access-error-p "Invalid API key provided"))
  (should (ogent-ui--provider-access-error-p
           "You do not have access to model claude-opus"))
  (should (ogent-ui--provider-access-error-p "model_not_found"))
  (should (ogent-ui--provider-access-error-p "Quota exceeded"))
  (should (ogent-ui--provider-access-error-p "Your credits are exhausted"))
  (should-not (ogent-ui--provider-access-error-p "Connection timed out"))
  (should-not (ogent-ui--provider-access-error-p "Rate limit exceeded")))

(ert-deftest ogent-ui-invalid-api-key-offers-provider-login ()
  "Access failures offer to log in to a different provider."
  (ogent-test-with-fixture "data/fixture.org"
                           (lambda ()
                             (goto-char (point-min))
                             (search-forward "Details Block")
                             (org-back-to-heading t)
                             (let ((ogent-ui--selected-models '("gpt-4o-mini"))
                                   ;; Single-provider registry: no failover
                                   ;; candidate, so the auth failure reaches
                                   ;; the login-offer tail.
                                   (ogent-model-registry
                                    '((:id "gpt-4o-mini" :backend gptel-openai
                                           :stream? t)))
                                   (ogent-ui--error-history nil)
                                   (ogent-prompt-provider-login-on-access-error t)
                                   (ogent-provider--login-prompt-active nil)
                                   (noninteractive nil)
                                   (captured-backend :unset)
                                   (captured-prompt nil))
                               (cl-letf (((symbol-function 'run-at-time)
                                          (lambda (_secs _repeat function &rest args)
                                            (when (eq function 'ogent-provider-offer-login)
                                              (apply function args))
                                            (timer-create)))
                                         ((symbol-function 'ogent-theme-flash)
                                          (lambda (&rest _) nil))
                                         ((symbol-function 'y-or-n-p)
                                          (lambda (prompt)
                                            (setq captured-prompt prompt)
                                            t))
                                         ((symbol-function
                                           'ogent-onboard-login-different-provider)
                                          (lambda (backend)
                                            (setq captured-backend backend))))
                                 (ogent-test-with-error-mock
                                     "Invalid API key provided"
                                   (ogent-request "Test prompt" '("gpt-4o-mini")))
                                 (should (eq captured-backend 'gptel-openai))
                                 (should (string-match-p
                                          "Login to a different provider"
                                          captured-prompt)))))))

(ert-deftest ogent-ui-non-access-error-does-not-offer-provider-login ()
  "Transient failures do not trigger provider login."
  (ogent-test-with-fixture "data/fixture.org"
                           (lambda ()
                             (goto-char (point-min))
                             (search-forward "Details Block")
                             (org-back-to-heading t)
                             (let ((ogent-ui--selected-models '("gpt-4o-mini"))
                                   (ogent-ui--error-history nil)
                                   (ogent-prompt-provider-login-on-access-error t)
                                   (noninteractive nil)
                                   (scheduled nil)
                                   (login-called nil))
                               (cl-letf (((symbol-function 'run-at-time)
                                          (lambda (_secs _repeat function &rest args)
                                            (when (eq function 'ogent-provider-offer-login)
                                              (setq scheduled t)
                                              (apply function args))
                                            (timer-create)))
                                         ((symbol-function 'ogent-theme-flash)
                                          (lambda (&rest _) nil))
                                         ((symbol-function
                                           'ogent-onboard-login-different-provider)
                                          (lambda (&rest _)
                                            (setq login-called t))))
                                 (ogent-test-with-error-mock
                                     "Connection timed out"
                                   (ogent-request "Test prompt" '("gpt-4o-mini")))
                                 (should-not scheduled)
                                 (should-not login-called))))))

(ert-deftest ogent-ui-provider-login-prompt-can-be-disabled ()
  "The access-error provider prompt obeys its customization switch."
  (ogent-test-with-fixture "data/fixture.org"
                           (lambda ()
                             (goto-char (point-min))
                             (search-forward "Details Block")
                             (org-back-to-heading t)
                             (let ((ogent-ui--selected-models '("gpt-4o-mini"))
                                   (ogent-ui--error-history nil)
                                   (ogent-prompt-provider-login-on-access-error nil)
                                   (noninteractive nil)
                                   (scheduled nil))
                               (cl-letf (((symbol-function 'run-at-time)
                                          (lambda (_secs _repeat function &rest args)
                                            (when (eq function 'ogent-provider-offer-login)
                                              (setq scheduled t)
                                              (apply function args))
                                            (timer-create)))
                                         ((symbol-function 'ogent-theme-flash)
                                          (lambda (&rest _) nil)))
                                 (ogent-test-with-error-mock
                                     "Invalid API key provided"
                                   (ogent-request "Test prompt" '("gpt-4o-mini")))
                                 (should-not scheduled))))))

(ert-deftest ogent-ui-error-builds-fallback-context ()
  "A failed request hands `ogent-provider-handle-error' a full context."
  (with-temp-buffer
    (org-mode)
    (let ((ogent-ui--request-table (make-hash-table :test #'equal))
          (ogent-ui--request-history nil)
          (captured nil))
      (let ((request (make-ogent-ui-request
                      :id "req-fb-ctx" :buffer (current-buffer) :status 'type
                      :model '(:id "gpt-4o-mini" :backend gptel-openai)
                      :prompt "Test prompt"
                      :context '(:provider-fallback
                                 (:attempt 1 :tried ("other-model"))))))
        (puthash "req-fb-ctx" request ogent-ui--request-table)
        (cl-letf (((symbol-function 'ogent-theme-flash) (lambda (&rest _) nil))
                  ((symbol-function 'ogent-ui--insert-error-block) #'ignore)
                  ((symbol-function 'ogent-provider-handle-error)
                   (lambda (context) (setq captured context) 'retry)))
          (ogent-ui--close-response request "429 too many requests"))
        (should captured)
        (should (equal (plist-get captured :model) "gpt-4o-mini"))
        (should (eq (plist-get captured :backend) 'gptel-openai))
        (should (equal (plist-get captured :error) "429 too many requests"))
        (should (functionp (plist-get captured :dispatch)))
        (should (= (plist-get captured :attempt) 1))
        (should (equal (plist-get captured :tried) '("other-model")))))))

(ert-deftest ogent-ui-abort-skips-provider-fallback ()
  "A user abort never enters the provider fallback pipeline."
  (with-temp-buffer
    (org-mode)
    (let ((ogent-ui--request-table (make-hash-table :test #'equal))
          (ogent-ui--request-history nil)
          (handled nil))
      (let ((request (make-ogent-ui-request
                      :id "req-fb-abort" :buffer (current-buffer)
                      :status 'type
                      :model '(:id "gpt-4o-mini" :backend gptel-openai))))
        (puthash "req-fb-abort" request ogent-ui--request-table)
        (cl-letf (((symbol-function 'ogent-theme-flash) (lambda (&rest _) nil))
                  ((symbol-function 'ogent-ui--insert-error-block) #'ignore)
                  ((symbol-function 'ogent-provider-handle-error)
                   (lambda (_context) (setq handled t))))
          (ogent-ui--close-response request "Request aborted by user"
                                    'aborted))
        (should-not handled)
        (should (eq (ogent-ui-request-status request) 'aborted))))))

(ert-deftest ogent-ui-fallback-dispatch-reissues-with-substitute-model ()
  "Retry a saved payload without rebuilding context at the moved point."
  (with-temp-buffer
    (org-mode)
    (insert "* Original\nOriginal context\n* Unrelated\n")
    (let* ((sent nil)
           (request (make-ogent-ui-request
                     :id "req-fb-dispatch" :buffer (current-buffer)
                     :source-buffer (current-buffer)
                     :model '(:id "gpt-4o-mini" :backend gptel-openai)
                     :context '(:snapshot "Original context")
                     :wire-prompt "Original immutable payload"
                     :send-args '(:stream t)
                     :prompt "Test prompt" :preset 'coding)))
      (goto-char (point-max))
      (cl-letf (((symbol-function 'ogent-ui--send-request)
                 (lambda (next) (setq sent next)))
                ((symbol-function 'ogent-context-build-with-source)
                 (lambda (&rest _) (error "Retry must not rebuild context"))))
        (funcall (ogent-ui--fallback-dispatch request)
		 "claude-fable-5" '(:attempt 1 :tried ("gpt-4o-mini"))))
      (should (equal (ogent-ui-request-wire-prompt sent) "Original immutable payload"))
      (should (equal (ogent-ui-request-prompt sent) "Test prompt"))
      (should (equal (plist-get (ogent-ui-request-model sent) :id) "claude-fable-5"))
      (should (equal (plist-get (ogent-ui-request-context sent) :snapshot) "Original context"))
      (should (equal (plist-get (plist-get (ogent-ui-request-context sent)
                                           :provider-fallback) :attempt) 1))
      (ogent-ui--cancel-watchdog sent))))

(ert-deftest ogent-ui-register-request-records-fallback-state ()
  "Registration stashes bound fallback state into the request context."
  (with-temp-buffer
    (let ((ogent-ui--request-table (make-hash-table :test #'equal))
          (ogent-ui--fallback-state '(:attempt 2 :tried ("m1")))
          (ogent-ui-request-timeout nil)
          (request (make-ogent-ui-request :id "req-fb-reg"
                                          :buffer (current-buffer)
                                          :context '(:source test))))
      (cl-letf (((symbol-function 'ogent-ledger-record-request-start)
                 #'ignore))
        (ogent-ui-register-request request))
      (should (equal (plist-get (ogent-ui-request-context request)
                                :provider-fallback)
                     '(:attempt 2 :tried ("m1"))))
      ;; Existing context keys survive the merge.
      (should (eq (plist-get (ogent-ui-request-context request) :source)
                  'test)))))

(ert-deftest ogent-ui-provider-recovery-respects-tool-effects ()
  "Block retries and failover after writes or external calls, but allow reads."
  (dolist (kind '(write network read denied none))
    (with-temp-buffer
      (org-mode)
      (insert "* Project\n")
      (let* ((ogent-ui--request-table (make-hash-table :test #'equal))
             (ogent-ui--request-history nil)
             (ogent-ui--error-history nil)
             (ogent-ui-request-timeout nil)
             (ogent-tools-enabled nil)
             (ogent-provider-max-retries (if (eq kind 'network) 0 1))
             (ogent-model-registry '((:id "first" :backend gptel-openai)
                                     (:id "other" :backend gptel-anthropic)))
             (ogent-tool-registry
              (list (list :name 'probe :effects (list (list :kind kind)))))
             (effects 0) prompts scheduled callback)
        (cl-letf (((symbol-function 'ogent-theme-flash) #'ignore)
                  ((symbol-function 'ogent-ui--update-error-buffer) #'ignore)
                  ((symbol-function 'ogent-ui--insert-tool-block) #'ignore)
                  ((symbol-function 'gptel-tool-args) #'ignore)
                  ((symbol-function 'gptel-tool-async) #'ignore)
                  ((symbol-function 'gptel-tool-function)
                   (lambda (_) (lambda () (cl-incf effects) "done")))
                  ((symbol-function 'gptel-request)
                   (lambda (prompt &rest args)
                     (push prompt prompts)
                     (setq callback (plist-get args :callback))))
                  ((symbol-function 'run-at-time)
                   (lambda (_delay _repeat function &rest args)
                     (when (eq function 'ogent-provider--dispatch)
                       (push (cons function args) scheduled))
                     (timer-create))))
          (let* ((request (ogent-request "Use the tool" '("first")))
                 (dispatch (ogent-ui--fallback-dispatch request)))
            (pcase kind
              ('write
               ;; The continuation can fail before a result event arrives.
               (funcall callback '(tool-call (probe nil ignore))
                        '(:tool-use ((:id "write" :name "probe"))))
               (should (= effects 1)))
              ('denied
               (let* ((ogent-tool-require-approval t)
                      (ogent-tool--denied-tools '("probe"))
                      (tool (ogent-tool-execution-wrapper (car ogent-tool-registry) 'text)))
                 (funcall callback `(tool-result (probe nil ,(funcall tool))) nil)
                 (should-not (ogent-ui-tool-state-unsafe-tools
                              (ogent-ui-request-tool-state request)))))
              ((or 'network 'read)
               (funcall callback '(tool-result (:id "call" :name "probe" :result "done")) nil)))
            (funcall callback nil '(:error "503 Service unavailable"))
            (should (eq (ogent-ui-request-status request) 'error))
            (if (memq kind '(write network))
                (progn
                  (should-not scheduled)
                  (should (string-match-p "Automatic retry stopped.*probe" (buffer-string)))
                  (should-error (funcall dispatch "other" nil) :type 'user-error)
                  (should (= 1 (length prompts)))
                  (ogent-retry-request (ogent-ui-request-id request)))
              (should (= 1 (length scheduled)))
              (apply (caar scheduled) (cdar scheduled)))
            (should (= 2 (length prompts)))
            (should (equal (car prompts) (cadr prompts)))
            (funcall callback t nil)
            (should (zerop (hash-table-count ogent-ui--request-table)))))))))

(ert-deftest ogent-ui-provider-recovery-stops-during-external-execution ()
  "Record an approved external effect before a deferred result can arrive."
  (with-temp-buffer
    (let* ((ogent-ui--request-table (make-hash-table :test #'equal))
           (ogent-ui-request-timeout nil)
           (ogent-tool-require-approval nil)
           (ogent-tools-result-format 'text)
           (request (make-ogent-ui-request :id "running" :buffer (current-buffer)))
           (callback (ogent-ui--make-callback "running" request))
           (dispatch (ogent-ui--fallback-dispatch request))
           finish
           (spec (list :name 'submit :async t :effects '(network)
                       :function (lambda (done) (setq finish done))))
           (ogent-tool-registry (list spec)))
      (puthash "running" request ogent-ui--request-table)
      (cl-letf (((symbol-function 'gptel-tool-args) #'ignore)
                ((symbol-function 'gptel-tool-async) (lambda (_) t))
                ((symbol-function 'gptel-tool-function)
                 (lambda (_) (ogent-tool-execution-wrapper spec))))
        (funcall callback '(tool-call (submit nil ignore)) nil)
        (should (functionp finish))
        (should-error (funcall dispatch "first" nil) :type 'user-error)
        (funcall finish "done")
        (should-error (funcall dispatch "first" nil) :type 'user-error)))))

(ert-deftest ogent-ui-transient-error-retries-then-succeeds ()
  "A transient failure retries headlessly and the retry completes."
  (ogent-test-with-fixture "data/fixture.org"
                           (lambda ()
                             (goto-char (point-min))
                             (search-forward "Details Block")
                             (org-back-to-heading t)
                             (let ((ogent-model-registry
                                    '((:id "gpt-4o-mini" :backend gptel-openai)))
                                   (ogent-ui--selected-models '("gpt-4o-mini"))
                                   (ogent-ui--request-table
                                    (make-hash-table :test #'equal))
                                   (ogent-ui--request-history nil)
                                   (ogent-ui--error-history nil)
                                   (ogent-provider-max-retries 2)
                                   (request-count 0)
                                   (login-offered nil))
                               (cl-letf (((symbol-function 'gptel-request)
                                          (lambda (_prompt &rest args)
                                            (setq request-count (1+ request-count))
                                            (when-let ((callback (plist-get args :callback)))
                                              (if (= request-count 1)
                                                  (funcall callback nil '(:error "rate limit exceeded"))
                                                (funcall callback "Recovered response" nil)
                                                (funcall callback nil '(:done t))))
                                            'mock-request))
                                         ((symbol-function 'ogent-theme-flash)
                                          (lambda (&rest _) nil))
                                         ;; Run scheduled fallback dispatches
                                         ;; immediately; record login offers
                                         ;; instead of prompting.
                                         ((symbol-function 'run-at-time)
                                          (lambda (_secs _repeat function &rest args)
                                            (cond
                                             ((eq function 'ogent-provider--dispatch)
                                              (apply function args))
                                             ((eq function 'ogent-provider-offer-login)
                                              (setq login-offered t)))
                                            (timer-create))))
                                 (ogent-request "Test prompt" '("gpt-4o-mini"))
                                 (should (= 2 request-count))
                                 (should-not login-offered)
                                 ;; No zombie rows: both the failed and the
                                 ;; retried request left the live table.
                                 (should (= 0 (hash-table-count
                                               ogent-ui--request-table)))
                                 (let ((done (seq-find
                                              (lambda (r)
                                                (eq (ogent-ui-request-status r)
                                                    'done))
                                              ogent-ui--request-history)))
                                   (should done)
                                   (should (equal (plist-get
                                                   (ogent-ui-request-model done)
                                                   :id)
                                                  "gpt-4o-mini")))
                                 (save-excursion
                                   (goto-char (point-min))
                                   (should (search-forward "Recovered response"
                                                           nil t))))))))

(ert-deftest ogent-ui-retry-updates-block-header-in-place ()
  "A scheduled retry rewrites the failed block's header in place.
The header shows the retry ordinal, budget, and backoff delay, and the
successful retry's own block clears to the normal done status format."
  (ogent-test-with-fixture "data/fixture.org"
                           (lambda ()
                             (goto-char (point-min))
                             (search-forward "Details Block")
                             (org-back-to-heading t)
                             (let ((ogent-model-registry
                                    '((:id "gpt-4o-mini" :backend gptel-openai)))
                                   (ogent-ui--selected-models '("gpt-4o-mini"))
                                   (ogent-ui--request-table
                                    (make-hash-table :test #'equal))
                                   (ogent-ui--request-history nil)
                                   (ogent-ui--error-history nil)
                                   (ogent-provider-max-retries 2)
                                   (ogent-provider-retry-base-delay 1.0)
                                   (request-count 0))
                               (cl-letf (((symbol-function 'gptel-request)
                                          (lambda (_prompt &rest args)
                                            (setq request-count (1+ request-count))
                                            (when-let ((callback (plist-get args :callback)))
                                              (if (= request-count 1)
                                                  (funcall callback nil '(:error "rate limit exceeded"))
                                                (funcall callback "Recovered response" nil)
                                                (funcall callback nil '(:done t))))
                                            'mock-request))
                                         ((symbol-function 'ogent-theme-flash)
                                          (lambda (&rest _) nil))
                                         ((symbol-function 'run-at-time)
                                          (lambda (_secs _repeat function &rest args)
                                            (when (eq function 'ogent-provider--dispatch)
                                              (apply function args))
                                            (timer-create))))
                                 (ogent-request "Test prompt" '("gpt-4o-mini"))
                                 (should (= 2 request-count))
                                 ;; The failed request's own header carries the
                                 ;; retry ordinal, budget, and backoff delay.
                                 (save-excursion
                                   (goto-char (point-min))
                                   (should (search-forward
                                            ":status retrying (1/2) in 1s"
                                            nil t)))
                                 ;; The successful retry's block shows the
                                 ;; normal done status format, untouched by the
                                 ;; threaded recovery state.
                                 (save-excursion
                                   (goto-char (point-min))
                                   (should (re-search-forward
                                            (concat "^#\\+begin_src text"
                                                    " :model gpt-4o-mini"
                                                    " :backend gptel-openai"
                                                    " :status done"
                                                    " :latency [0-9.]+s$")
                                            nil t))))))))

(ert-deftest ogent-ui-provider-user-error-allows-failover ()
  "Try the next provider when gptel signals a credential error."
  (with-temp-buffer
    (org-mode)
    (insert "* Project\n")
    (let ((ogent-model-registry '((:id "first" :backend gptel-openai)
                                  (:id "other" :backend gptel-anthropic)))
          (ogent-ui--request-table (make-hash-table :test #'equal))
          (ogent-ui--request-history nil)
          (ogent-ui--error-history nil)
          (ogent-tools-enabled nil)
          sent)
      (cl-letf (((symbol-function 'gptel-request)
                 (lambda (_prompt &rest args)
                   (push gptel-model sent)
                   (if (equal gptel-model "first")
                       (user-error "Invalid API key provided")
                     (funcall (plist-get args :callback) t nil))))
                ((symbol-function 'run-at-time)
                 (lambda (_delay _repeat function &rest args)
                   (when (eq function 'ogent-provider--dispatch)
                     (apply function args))
                   (timer-create))))
        (ogent-request "Explain" '("first"))
        (should (equal sent '("other" "first")))))))

(ert-deftest ogent-ui-failover-marks-old-block-terminal ()
  "Failover leaves the old block terminally naming the substitute model.
The re-dispatch creates its normal new request block for the substitute
with no cross-links back to the failed one."
  (ogent-test-with-fixture "data/fixture.org"
                           (lambda ()
                             (goto-char (point-min))
                             (search-forward "Details Block")
                             (org-back-to-heading t)
                             (let ((ogent-model-registry
                                    '((:id "gpt-4o-mini" :backend gptel-openai)
                                      (:id "claude-fable-5" :backend gptel-anthropic)))
                                   (ogent-ui--selected-models '("gpt-4o-mini"))
                                   (ogent-ui--request-table
                                    (make-hash-table :test #'equal))
                                   (ogent-ui--request-history nil)
                                   (ogent-ui--error-history nil)
                                   (request-count 0))
                               (cl-letf (((symbol-function 'gptel-request)
                                          (lambda (_prompt &rest args)
                                            (setq request-count (1+ request-count))
                                            (when-let ((callback (plist-get args :callback)))
                                              (if (= request-count 1)
                                                  (funcall callback nil '(:error "Invalid API key provided"))
                                                (funcall callback "Failover response" nil)
                                                (funcall callback nil '(:done t))))
                                            'mock-request))
                                         ((symbol-function 'ogent-theme-flash)
                                          (lambda (&rest _) nil))
                                         ((symbol-function 'run-at-time)
                                          (lambda (_secs _repeat function &rest args)
                                            (when (eq function 'ogent-provider--dispatch)
                                              (apply function args))
                                            (timer-create))))
                                 (ogent-request "Test prompt" '("gpt-4o-mini"))
                                 (should (= 2 request-count))
                                 ;; The failed block's terminal status names
                                 ;; the substitute model.
                                 (save-excursion
                                   (goto-char (point-min))
                                   (should (search-forward
                                            ":status failed over -> claude-fable-5"
                                            nil t)))
                                 ;; The substitute's request block is a normal
                                 ;; new block that completes on its own.
                                 (save-excursion
                                   (goto-char (point-min))
                                   (should (re-search-forward
                                            (concat "^#\\+begin_src text"
                                                    " :model claude-fable-5"
                                                    " :backend gptel-anthropic"
                                                    " :status done"
                                                    " :latency [0-9.]+s$")
                                            nil t)))
                                 (save-excursion
                                   (goto-char (point-min))
                                   (should (search-forward "Failover response"
                                                           nil t))))))))

(ert-deftest ogent-ui-error-context-too-long ()
  "Test handling of context length exceeded error."
  (ogent-test-with-fixture "data/fixture.org"
                           (lambda ()
                             (goto-char (point-min))
                             (search-forward "Details Block")
                             (org-back-to-heading t)
                             (let ((ogent-ui--selected-models '("gpt-4o-mini"))
                                   (ogent-ui--error-history nil))
                               (ogent-test-with-error-mock "This model's maximum context length is 128000 tokens"
                                 (ogent-request "Test prompt" '("gpt-4o-mini"))
                                 (should (= 1 (length ogent-ui--error-history)))
                                 (should (string-match-p "context length"
                                                         (plist-get (car ogent-ui--error-history) :error))))))))

(ert-deftest ogent-ui-error-network-timeout ()
  "Test handling of network timeout."
  (ogent-test-with-fixture "data/fixture.org"
                           (lambda ()
                             (goto-char (point-min))
                             (search-forward "Details Block")
                             (org-back-to-heading t)
                             (let ((ogent-ui--selected-models '("gpt-4o-mini"))
                                   (ogent-ui--error-history nil))
                               (ogent-test-with-error-mock "Connection timed out"
                                 (ogent-request "Test prompt" '("gpt-4o-mini"))
                                 (should (= 1 (length ogent-ui--error-history))))))))

(ert-deftest ogent-ui-error-malformed-response ()
  "Test handling of malformed JSON response."
  (ogent-test-with-fixture "data/fixture.org"
                           (lambda ()
                             (goto-char (point-min))
                             (search-forward "Details Block")
                             (org-back-to-heading t)
                             (let ((ogent-ui--selected-models '("gpt-4o-mini"))
                                   (ogent-ui--error-history nil))
                               (ogent-test-with-error-mock "JSON parse error: unexpected character at position 0"
                                 (ogent-request "Test prompt" '("gpt-4o-mini"))
                                 (should (= 1 (length ogent-ui--error-history))))))))

(ert-deftest ogent-ui-multiple-errors-recorded ()
  "Test that multiple errors are recorded in history."
  (ogent-test-with-fixture "data/fixture.org"
                           (lambda ()
                             (goto-char (point-min))
                             (search-forward "Details Block")
                             (org-back-to-heading t)
                             (let ((ogent-ui--selected-models '("gpt-4o-mini"))
                                   (ogent-ui--error-history nil))
                               ;; First error
                               (ogent-test-with-error-mock "Error 1"
                                 (ogent-request "Test prompt 1" '("gpt-4o-mini")))
                               ;; Second error
                               (ogent-test-with-error-mock "Error 2"
                                 (ogent-request "Test prompt 2" '("gpt-4o-mini")))
                               ;; Both should be recorded
                               (should (= 2 (length ogent-ui--error-history)))))))

;;; Multi-Model Fan-Out Tests

(ert-deftest ogent-ui-multi-model-request-count ()
  "Test that each model in a multi-model request gets its own gptel request."
  (ogent-test-with-fixture "data/fixture.org"
                           (lambda ()
                             (goto-char (point-min))
                             (search-forward "Details Block")
                             (org-back-to-heading t)
                             (let ((ogent-model-registry '((:id "test-model-1" :backend gptel-openai)
                                                           (:id "test-model-2" :backend gptel-anthropic)))
                                   (ogent-ui--selected-models '("test-model-1" "test-model-2")))
                               (ogent-test-with-mock-gptel
                                 (ogent-request "Test prompt" '("test-model-1" "test-model-2"))
                                 ;; Should have made 2 separate requests
                                 (should (= 2 (ogent-test-request-count))))))))

(ert-deftest ogent-ui-multi-model-distinct-backends ()
  "Test that each model request uses the correct backend."
  (ogent-test-with-fixture "data/fixture.org"
                           (lambda ()
                             (goto-char (point-min))
                             (search-forward "Details Block")
                             (org-back-to-heading t)
                             (let ((ogent-model-registry '((:id "test-model-1" :backend gptel-openai)
                                                           (:id "test-model-2" :backend gptel-anthropic)))
                                   (ogent-ui--selected-models '("test-model-1" "test-model-2"))
                                   (captured-backends nil))
                               (cl-letf (((symbol-function 'gptel-request)
                                          (lambda (_prompt &rest args)
                                            (push (list :backend gptel-backend :model gptel-model) captured-backends)
                                            (when-let ((callback (plist-get args :callback)))
                                              (funcall callback "Response" nil)
                                              (funcall callback nil '(:done t)))
                                            'mock-request)))
                                 (ogent-request "Test prompt" '("test-model-1" "test-model-2"))
                                 ;; Should capture 2 distinct backend configurations
                                 (should (= 2 (length captured-backends)))
                                 ;; One should be OpenAI, one should be Anthropic
                                 (let ((backends (mapcar (lambda (b) (plist-get b :backend)) captured-backends)))
                                   (should (member 'gptel-openai backends))
                                   (should (member 'gptel-anthropic backends))))))))

(ert-deftest ogent-ui-multi-model-independent-responses ()
  "Test that each model's response is recorded separately in buffer."
  (ogent-test-with-fixture "data/fixture.org"
                           (lambda ()
                             (goto-char (point-min))
                             (search-forward "Details Block")
                             (org-back-to-heading t)
                             (let ((ogent-model-registry '((:id "test-model-1" :backend gptel-openai)
                                                           (:id "test-model-2" :backend gptel-anthropic)))
                                   (ogent-ui--selected-models '("test-model-1" "test-model-2"))
                                   (response-count 0))
                               (cl-letf (((symbol-function 'gptel-request)
                                          (lambda (_prompt &rest args)
                                            (setq response-count (1+ response-count))
                                            (let ((model-response (format "Response from model %d" response-count)))
                                              (when-let ((callback (plist-get args :callback)))
                                                (funcall callback model-response nil)
                                                (funcall callback nil '(:done t))))
                                            'mock-request)))
                                 (ogent-request "Test prompt" '("test-model-1" "test-model-2"))
                                 (save-excursion
                                   (goto-char (point-min))
                                   ;; Both responses should appear in buffer
                                   (should (search-forward "Response from model 1" nil t))
                                   (goto-char (point-min))
                                   (should (search-forward "Response from model 2" nil t))))))))

(ert-deftest ogent-ui-multi-model-streaming-concurrent ()
  "Test that multiple models can stream responses concurrently."
  (ogent-test-with-fixture "data/fixture.org"
                           (lambda ()
                             (goto-char (point-min))
                             (search-forward "Details Block")
                             (org-back-to-heading t)
                             (let ((ogent-model-registry '((:id "test-model-1" :backend gptel-openai)
                                                           (:id "test-model-2" :backend gptel-anthropic)))
                                   (ogent-ui--selected-models '("test-model-1" "test-model-2"))
                                   (callbacks nil))
                               ;; Capture callbacks without immediately calling them
                               (cl-letf (((symbol-function 'gptel-request)
                                          (lambda (_prompt &rest args)
                                            (push (plist-get args :callback) callbacks)
                                            'mock-request)))
                                 (ogent-request "Test prompt" '("test-model-1" "test-model-2"))
                                 ;; Both requests should be initiated
                                 (should (= 2 (length callbacks)))
                                 ;; Simulate concurrent streaming by interleaving callback invocations
                                 (let ((cb1 (nth 1 callbacks))
                                       (cb2 (nth 0 callbacks)))
                                   (funcall cb1 "First chunk from model 1" nil)
                                   (funcall cb2 "First chunk from model 2" nil)
                                   (funcall cb1 " second chunk from model 1" nil)
                                   (funcall cb2 " second chunk from model 2" nil)
                                   (funcall cb1 nil '(:done t))
                                   (funcall cb2 nil '(:done t)))
                                 (save-excursion
                                   (goto-char (point-min))
                                   ;; Both response streams should be present
                                   (should (search-forward "First chunk from model 1 second chunk from model 1" nil t))
                                   (goto-char (point-min))
                                   (should (search-forward "First chunk from model 2 second chunk from model 2" nil t))))))))

(ert-deftest ogent-ui-multi-model-partial-failure ()
  "Test that one model failing doesn't prevent other models from responding."
  (ogent-test-with-fixture "data/fixture.org"
                           (lambda ()
                             (goto-char (point-min))
                             (search-forward "Details Block")
                             (org-back-to-heading t)
                             (let ((ogent-model-registry '((:id "test-model-1" :backend gptel-openai)
                                                           (:id "test-model-2" :backend gptel-anthropic)))
                                   (ogent-ui--selected-models '("test-model-1" "test-model-2"))
                                   (ogent-ui--error-history nil)
                                   (request-count 0))
                               (cl-letf (((symbol-function 'gptel-request)
                                          (lambda (_prompt &rest args)
                                            (setq request-count (1+ request-count))
                                            (when-let ((callback (plist-get args :callback)))
                                              (if (= request-count 1)
                                                  ;; First model fails
                                                  (funcall callback nil '(:error "Model temporarily unavailable"))
                                                ;; Second model succeeds
                                                (progn
                                                  (funcall callback "Successful response" nil)
                                                  (funcall callback nil '(:done t)))))
                                            'mock-request)))
                                 (ogent-request "Test prompt" '("test-model-1" "test-model-2"))
                                 ;; Both requests were made
                                 (should (= 2 request-count))
                                 ;; Error was recorded
                                 (should (= 1 (length ogent-ui--error-history)))
                                 ;; Successful response is in buffer
                                 (save-excursion
                                   (goto-char (point-min))
                                   (should (search-forward "Successful response" nil t))))))))

(ert-deftest ogent-ui-single-model-no-fanout ()
  "Test that single model request only makes one gptel request."
  (ogent-test-with-fixture "data/fixture.org"
                           (lambda ()
                             (goto-char (point-min))
                             (search-forward "Details Block")
                             (org-back-to-heading t)
                             (let ((ogent-ui--selected-models '("gpt-4o-mini")))
                               (ogent-test-with-mock-gptel
                                 (ogent-request "Test prompt" '("gpt-4o-mini"))
                                 ;; Should have made exactly 1 request
                                 (should (= 1 (ogent-test-request-count))))))))

;;; Large Context Handling Tests

(ert-deftest ogent-ui-large-prompt-headline-truncation ()
  "Test that very long prompts are truncated in headline but preserved in body."
  (ogent-test-with-fixture "data/fixture.org"
                           (lambda ()
                             (goto-char (point-min))
                             (search-forward "Details Block")
                             (org-back-to-heading t)
                             (let ((ogent-ui--selected-models '("gpt-4o-mini"))
                                   ;; Create a 500 character prompt
                                   (long-prompt (make-string 500 ?A)))
                               (ogent-test-with-mock-gptel
                                 (ogent-request long-prompt '("gpt-4o-mini"))
                                 (save-excursion
                                   (goto-char (point-min))
                                   ;; Headline should be truncated (max ~60 chars visible)
                                   (should (search-forward "*** Request: AAAA" nil t))
                                   (should (search-forward "..." nil t))
                                   ;; But full prompt should be in the src block
                                   (should (search-forward "#+begin_src text" nil t))
                                   (should (search-forward long-prompt nil t))))))))

(ert-deftest ogent-ui-large-context-passed-to-gptel ()
  "Test that large context is properly passed through to gptel-request."
  (ogent-test-with-fixture "data/fixture.org"
                           (lambda ()
                             (goto-char (point-min))
                             (search-forward "Root Overview")
                             (org-back-to-heading t)
                             (let ((ogent-ui--selected-models '("gpt-4o-mini"))
                                   (captured-prompt nil))
                               (cl-letf (((symbol-function 'gptel-request)
                                          (lambda (prompt &rest args)
                                            (setq captured-prompt prompt)
                                            (when-let ((callback (plist-get args :callback)))
                                              (funcall callback "Response" nil)
                                              (funcall callback nil '(:done t)))
                                            'mock-request)))
                                 ;; The fixture has context - make a request
                                 (ogent-request "Test prompt" '("gpt-4o-mini"))
                                 ;; Captured prompt should include both context and user prompt
                                 (should captured-prompt)
                                 (should (stringp captured-prompt))
                                 (should (> (length captured-prompt) 10)))))))

(ert-deftest ogent-ui-streaming-very-large-response ()
  "Test streaming with a very large response (1000+ chunks)."
  (ogent-test-with-fixture "data/fixture.org"
                           (lambda ()
                             (goto-char (point-min))
                             (search-forward "Details Block")
                             (org-back-to-heading t)
                             (let ((ogent-ui--selected-models '("gpt-4o-mini"))
                                   ;; Generate 1000 chunks
                                   (chunks (make-list 1000 "chunk")))
                               (ogent-test-with-streaming-mock chunks
                                 (ogent-request "Test prompt" '("gpt-4o-mini"))
                                 (save-excursion
                                   (goto-char (point-min))
                                   (should (search-forward "**** Response" nil t))
                                   ;; Response should contain all chunks concatenated
                                   ;; Just verify it's there and reasonably sized
                                   (let ((response-start (point)))
                                     (should (search-forward "chunk" nil t))
                                     ;; Count occurrences - should have many
                                     (goto-char response-start)
                                     (let ((count 0))
                                       (while (search-forward "chunk" nil t)
                                         (setq count (1+ count)))
                                       ;; Should have all 1000 chunks
                                       (should (= 1000 count))))))))))

(ert-deftest ogent-ui-large-prompt-with-newlines ()
  "Test handling of large prompts with embedded newlines."
  (ogent-test-with-fixture "data/fixture.org"
                           (lambda ()
                             (goto-char (point-min))
                             (search-forward "Details Block")
                             (org-back-to-heading t)
                             (let ((ogent-ui--selected-models '("gpt-4o-mini"))
                                   ;; Multi-line prompt
                                   (multi-line-prompt (mapconcat #'identity
                                                                 (make-list 50 "This is a line of the prompt")
                                                                 "\n")))
                               (ogent-test-with-mock-gptel
                                 (ogent-request multi-line-prompt '("gpt-4o-mini"))
                                 (save-excursion
                                   (goto-char (point-min))
                                   ;; Headline should use first line only
                                   (should (search-forward "*** Request: This is a line of the prompt" nil t))
                                   ;; Full prompt with newlines should be in src block
                                   (should (search-forward "#+begin_src text" nil t))
                                   (should (search-forward "This is a line of the prompt" nil t))))))))

(ert-deftest ogent-ui-empty-prompt-handling ()
  "Test that empty prompts are handled gracefully."
  (ogent-test-with-fixture "data/fixture.org"
                           (lambda ()
                             (goto-char (point-min))
                             (search-forward "Details Block")
                             (org-back-to-heading t)
                             (let ((ogent-ui--selected-models '("gpt-4o-mini")))
                               ;; Empty prompt should be rejected or handled gracefully
                               (condition-case err
                                   (ogent-test-with-mock-gptel
                                     (ogent-request "" '("gpt-4o-mini")))
                                 (error
                                  ;; Expected - empty prompts may be rejected
                                  (should (stringp (error-message-string err)))))))))

(ert-deftest ogent-ui-whitespace-only-prompt ()
  "Test handling of whitespace-only prompts."
  (ogent-test-with-fixture "data/fixture.org"
                           (lambda ()
                             (goto-char (point-min))
                             (search-forward "Details Block")
                             (org-back-to-heading t)
                             (let ((ogent-ui--selected-models '("gpt-4o-mini")))
                               ;; Whitespace-only prompt should be handled
                               (condition-case err
                                   (ogent-test-with-mock-gptel
                                     (ogent-request "   \n\t  " '("gpt-4o-mini")))
                                 (error
                                  ;; May be rejected - that's fine
                                  (should (stringp (error-message-string err)))))))))

;;; Transient Suffix Definition Tests

(ert-deftest ogent-ui-suffix-send-action-is-transient-suffix ()
  "Test that ogent--suffix-send-action is properly defined as a transient suffix.
Regression test: plain defun with inline shorthand caused macro expansion error."
  ;; The suffix should have transient metadata attached
  (let ((suffix-obj (get 'ogent--suffix-send-action 'transient--suffix)))
    (should suffix-obj)
    ;; Should be a transient-suffix object
    (should (cl-typep suffix-obj 'transient-suffix))
    ;; Should have the correct key binding
    (should (equal (oref suffix-obj key) "RET"))
    ;; Should have a description (function reference)
    (should (oref suffix-obj description))))

(ert-deftest ogent-ui-prompt-dispatch-loads-without-error ()
  "Test that ogent-prompt-dispatch transient prefix loads without macro errors.
Regression test: inline suffix shorthand with plain defun caused 'Need keyword' error."
  ;; Simply loading the transient should not error
  (should (fboundp 'ogent-prompt-dispatch))
  ;; The prefix should be defined as a transient command
  (should (get 'ogent-prompt-dispatch 'transient--prefix)))

(ert-deftest ogent-ui-prompt-dispatch-sets-up-without-error ()
  "Prompt dispatcher should render under Transient in clean sessions."
  (let ((gptel-backend nil)
        (gptel-model nil))
    (unwind-protect
        (progn
          (transient-setup 'ogent-prompt-dispatch)
          (should (get 'ogent-prompt-dispatch 'transient--prefix)))
      (when transient-current-prefix
        (transient-quit-one)))))

(ert-deftest ogent-ui-prompt-dispatch-visible-keys-are-unique ()
  "Prompt dispatcher should not bind duplicate visible keys."
  (let ((seen (make-hash-table :test #'equal))
        duplicates)
    (dolist (suffix (transient-suffixes 'ogent-prompt-dispatch))
      (let ((key (oref suffix key)))
        (unless (string-prefix-p "C-" key)
          (let ((existing (gethash key seen)))
            (if existing
                (push (list key existing (oref suffix command)) duplicates)
              (puthash key (oref suffix command) seen))))))
    (should-not duplicates)))

(defun ogent-ui-tests--contains-private-use-char-p (text)
  "Return non-nil when TEXT contains a private-use glyph."
  (catch 'found
    (mapc (lambda (char)
            (when (and (>= char #xe000)
                       (<= char #xf8ff))
              (throw 'found t)))
          text)
    nil))

(ert-deftest ogent-ui-prompt-dispatch-renders-without-icon-glyphs ()
  "Prompt dispatcher should render as compact text without icon glyphs."
  (let ((gptel-backend nil)
        (gptel-model nil))
    (unwind-protect
        (progn
          (transient-setup 'ogent-prompt-dispatch)
          (let ((text (with-current-buffer (get-buffer transient--buffer-name)
                        (buffer-substring-no-properties (point-min) (point-max)))))
            (should (string-match-p "Send" text))
            (should (string-match-p "Model" text))
            (should (string-match-p "Context" text))
            (should-not (ogent-ui-tests--contains-private-use-char-p text))))
      (when transient-current-prefix
        (transient-quit-one)))))

(ert-deftest ogent-ui-prompt-dispatch-model-and-codemap-keys-are-distinct ()
  "Model selection and codemap commands should use separate keys."
  (let ((model (cl-find-if (lambda (suffix)
                             (equal (oref suffix key) "m"))
                           (transient-suffixes 'ogent-prompt-dispatch)))
        (codemap (cl-find-if (lambda (suffix)
                               (equal (oref suffix key) "C"))
                             (transient-suffixes 'ogent-prompt-dispatch))))
    (should model)
    (should codemap)
    (should (eq (oref model command) 'ogent--infix-provider))
    (should (eq (oref codemap command) 'ogent-codemap-buffer))))

(ert-deftest ogent-ui-prompt-dispatch-ai-speed-edit-key ()
  "Prompt dispatcher exposes AI speed edit on v."
  (let ((speed-edit (cl-find-if (lambda (suffix)
                                  (equal (oref suffix key) "v"))
                                (transient-suffixes
                                 'ogent-prompt-dispatch))))
    (should speed-edit)
    (should (eq (oref speed-edit command) 'ogent-ai-speed-edit))))

(ert-deftest ogent-ui-provider-infix-does-not-persist-backend-objects ()
  "Provider selection should not store backend structs in Transient history."
  (let* ((backend (ogent-ui-test-provider-create))
         (model 'audit-model)
         (gptel--known-backends `(("Audit" . ,backend)))
         (transient-history nil))
    (cl-letf (((symbol-function 'gptel-backend-models)
               (lambda (_backend) (list model)))
              ((symbol-function 'gptel--model-name)
               (lambda (candidate) (symbol-name candidate)))
              ((symbol-function 'completing-read)
               (lambda (_prompt choices &rest _)
                 (caar choices)))
              ((symbol-function 'transient--show)
               #'ignore))
      (let* ((obj (ogent-provider-variable
                   :command 'ogent--infix-provider
                   :variable 'gptel-backend
                   :model 'gptel-model
                   :set-value #'ogent--set-with-scope
                   :key "m"
                   :reader #'ogent--read-provider))
             (selection (transient-infix-read obj)))
        (should (equal selection (list backend model)))
        (should-not (alist-get 'ogent--infix-provider transient-history))))))

;;; Transcript Navigation Tests

(ert-deftest ogent-ui-next-response-finds-response ()
  "Next response should move point to the following Response heading."
  (with-temp-buffer
    (org-mode)
    (insert "* Request: test\n"
            "** Response\n"
            "Some content\n"
            "** Response\n"
            "More content\n")
    (goto-char (point-min))
    (ogent-next-response)
    (should (looking-at "\\*\\* Response"))))

(ert-deftest ogent-ui-next-response-stays-put-when-none ()
  "Next response should not move point when no response follows."
  (with-temp-buffer
    (org-mode)
    (insert "* Request: test\n"
            "No responses here\n")
    (goto-char (point-min))
    (ogent-next-response)
    (should (= (point) (point-min)))))

(ert-deftest ogent-ui-prev-response-finds-response ()
  "Previous response should move point to the preceding Response heading."
  (with-temp-buffer
    (org-mode)
    (insert "* Request: test\n"
            "** Response\n"
            "First response\n"
            "** Response\n"
            "Second response\n")
    (goto-char (point-max))
    (ogent-prev-response)
    (should (looking-at "\\*\\* Response"))))

(ert-deftest ogent-ui-next-request-finds-request ()
  "Next request should move point to the following Request heading."
  (with-temp-buffer
    (org-mode)
    (insert "* Request: first\n"
            "** Response\n"
            "* Request: second\n"
            "** Response\n")
    (goto-char (point-min))
    (forward-line 1)
    (ogent-next-request)
    (should (looking-at "\\* Request: second"))))

(ert-deftest ogent-ui-prev-request-finds-request ()
  "Previous request should move point to the preceding Request heading."
  (with-temp-buffer
    (org-mode)
    (insert "* Request: first\n"
            "** Response\n"
            "* Request: second\n"
            "** Response\n")
    (goto-char (point-max))
    (ogent-prev-request)
    (should (looking-at "\\* Request: second"))))

(ert-deftest ogent-ui-navigate-is-transient-prefix ()
  "ogent-navigate should be a defined transient prefix command."
  (should (fboundp 'ogent-navigate))
  (should (commandp 'ogent-navigate))
  (should (get 'ogent-navigate 'transient--prefix)))

;;; Conversation History Tests

(ert-deftest ogent-ui-prompt-property-round-trips ()
  "Encoding a prompt for an org property decodes back exactly."
  (dolist (prompt '("simple"
                    "two\nlines"
                    "literal \\n backslash-n"
                    "mix\n\\n and \\\\ tail\n"))
    (should (equal (ogent-ui--decode-prompt-property
                    (ogent-ui--encode-prompt-property prompt))
                   prompt)))
  (should-not (string-match-p "\n" (ogent-ui--encode-prompt-property "a\nb"))))

(defun ogent-ui-tests--insert-exchange (prompt response &optional model summary)
  "Insert a completed Request/Response exchange into the current buffer.
PROMPT goes into the OGENT_PROMPT property unless nil; SUMMARY (or
PROMPT) becomes the headline text; RESPONSE is the body under a
Response heading for MODEL (default \"m\")."
  (insert (format "** Request: %s\n" (or summary prompt)))
  (when prompt
    (insert ":PROPERTIES:\n"
            (format ":OGENT_PROMPT: %s\n"
                    (ogent-ui--encode-prompt-property prompt))
            ":END:\n"))
  (insert (format "*** Response (%s)\n" (or model "m")))
  (when response
    (insert response "\n")))

(ert-deftest ogent-ui-conversation-history-collects-completed-exchanges ()
  "Walker returns alternating turns, skipping the in-flight exchange."
  (with-temp-buffer
    (org-mode)
    (insert "* Session\n")
    (ogent-ui-tests--insert-exchange "p1" "r1")
    (ogent-ui-tests--insert-exchange "p2" "r2")
    (let ((bound (point)))
      ;; In-flight third request: empty response, must not appear.
      (ogent-ui-tests--insert-exchange "p3" nil)
      (should (equal (ogent-ui--conversation-history (current-buffer) bound "m")
                     '("p1" "r1" "p2" "r2"))))))

(ert-deftest ogent-ui-conversation-history-falls-back-to-summary ()
  "Exchanges without OGENT_PROMPT use the headline summary."
  (with-temp-buffer
    (org-mode)
    (insert "* Session\n")
    (ogent-ui-tests--insert-exchange nil "old answer" "m" "legacy summary…")
    (should (equal (ogent-ui--conversation-history
                    (current-buffer) (point) "m")
                   '("legacy summary…" "old answer")))))

(ert-deftest ogent-ui-conversation-history-prefers-matching-model ()
  "Fan-out requests replay the response of the requesting model."
  (with-temp-buffer
    (org-mode)
    (insert "* Session\n"
            "** Request: fan\n"
            ":PROPERTIES:\n:OGENT_PROMPT: fan\n:END:\n"
            "*** Response (a)\nanswer-a\n"
            "*** Response (b)\nanswer-b\n")
    (let ((bound (point)))
      (should (equal (ogent-ui--conversation-history (current-buffer) bound "b")
                     '("fan" "answer-b")))
      (should (equal (ogent-ui--conversation-history (current-buffer) bound "a")
                     '("fan" "answer-a")))
      ;; Unknown model falls back to the first response.
      (should (equal (ogent-ui--conversation-history (current-buffer) bound "zz")
                     '("fan" "answer-a"))))))

(ert-deftest ogent-ui-conversation-history-reads-nested-task-transcripts ()
  "History replay handles Request/Response pairs below task headings."
  (with-temp-buffer
    (org-mode)
    (insert "* Parent\n"
            "** TODO Submit California DE 4 to employer\n"
            "*** Request: get link\n"
            ":PROPERTIES:\n:OGENT_PROMPT: get link\n:END:\n"
            "**** Response (m)\n"
            "direct link\n"
            "** TODO Next sibling\n")
    (should (equal (ogent-ui--conversation-history (current-buffer) (point-max) "m")
                   '("get link" "direct link")))))

(ert-deftest ogent-ui-conversation-history-reads-zen-transcripts ()
  "History replay treats Zen Request/Response headings as normal turns."
  (with-temp-buffer
    (org-mode)
    (insert "* Parent\n"
            "** Task\n"
            "*** Request: run bullet\n"
            ":PROPERTIES:\n"
            ":OGENT_STYLE: zen\n"
            ":OGENT_KIND: request\n"
            ":OGENT_PROMPT: run bullet\n"
            ":END:\n"
            "**** Response (m)\n"
            "zen answer\n")
    (should (equal (ogent-ui--conversation-history (current-buffer)
                                                   (point-max) "m")
                   '("run bullet" "zen answer")))))

(ert-deftest ogent-ui-compact-history-evicts-oldest-pairs ()
  "Compaction drops whole oldest pairs and preserves alternation."
  (let* ((history (list "u1-aaaaaaaaaaaaaaaa" "r1-aaaaaaaaaaaaaaaa"
                        "u2-bbbbbbbbbbbbbbbb" "r2-bbbbbbbbbbbbbbbb"))
         (total (apply #'+ (mapcar #'ogent-analytics-estimate-tokens history))))
    ;; Fits exactly: untouched.
    (should (equal (ogent-ui--compact-history history total) history))
    ;; One token short: oldest pair evicted together.
    (let ((compacted (ogent-ui--compact-history history (1- total))))
      (should (equal compacted (list "u2-bbbbbbbbbbbbbbbb" "r2-bbbbbbbbbbbbbbbb")))
      (should (cl-evenp (length compacted))))
    ;; Nothing fits: empty list, not an error.
    (should (null (ogent-ui--compact-history history 0)))))

(ert-deftest ogent-ui-second-request-sends-conversation-list ()
  "A follow-up request replays the prior exchange as a 3-element PROMPT."
  (ogent-test-with-fixture "data/fixture.org"
                           (lambda ()
                             (let ((prompts nil))
                               (cl-letf (((symbol-function 'gptel-request)
                                          (lambda (prompt &rest args)
                                            (push prompt prompts)
                                            (when-let ((callback (plist-get args :callback)))
                                              (funcall callback "First answer\n" nil)
                                              (funcall callback nil '(:done t)))
                                            'mock-request)))
                                 (goto-char (point-min))
                                 (search-forward "Details Block")
                                 (org-back-to-heading t)
                                 (ogent-request "First prompt" '("gpt-4o-mini"))
                                 ;; Follow up from the response, as a user
                                 ;; continuing the conversation would.
                                 (goto-char (point-min))
                                 (re-search-forward "^\\*+ Response (gpt-4o-mini)")
                                 (org-back-to-heading t)
                                 (ogent-request "Second prompt" '("gpt-4o-mini"))
                                 (let ((first (cadr prompts))
                                       (second (car prompts)))
                                   (should (stringp first))
                                   (should (listp second))
                                   (should (= (length second) 3))
                                   (should (equal (nth 0 second) "First prompt"))
                                   (should (equal (nth 1 second) "First answer"))
                                   (should (string-match-p "Second prompt" (nth 2 second)))))))))

(ert-deftest ogent-ui-multi-turn-disabled-sends-plain-string ()
  "With `ogent-multi-turn-history' nil the PROMPT stays a string."
  (ogent-test-with-fixture "data/fixture.org"
                           (lambda ()
                             (let ((ogent-multi-turn-history nil)
                                   (prompts nil))
                               (cl-letf (((symbol-function 'gptel-request)
                                          (lambda (prompt &rest args)
                                            (push prompt prompts)
                                            (when-let ((callback (plist-get args :callback)))
                                              (funcall callback "Answer" nil)
                                              (funcall callback nil '(:done t)))
                                            'mock-request)))
                                 (goto-char (point-min))
                                 (search-forward "Details Block")
                                 (org-back-to-heading t)
                                 (ogent-request "First prompt" '("gpt-4o-mini"))
                                 (goto-char (point-min))
                                 (search-forward "Details Block")
                                 (org-back-to-heading t)
                                 (ogent-request "Second prompt" '("gpt-4o-mini"))
                                 (should (= (length prompts) 2))
                                 (dolist (p prompts)
                                   (should (stringp p))))))))

;;; Request watchdog (stuck-run recovery)

(ert-deftest ogent-ui-watchdog-closes-stuck-request ()
  "The watchdog force-closes a request stuck in a non-terminal state.
Reproduces a dropped/hung backend: the request never reaches a terminal
status, so the timeout path must abort and close it."
  (let ((ogent-ui--request-table (make-hash-table :test #'equal))
        (ogent-ui-request-timeout 60)
        (closed nil) (close-status nil) (close-msg nil))
    (let ((request (make-ogent-ui-request
                    :id "stuck-1" :buffer (current-buffer) :status 'wait)))
      (puthash "stuck-1" request ogent-ui--request-table)
      (cl-letf (((symbol-function 'ogent-ui--close-response)
                 (lambda (_req &optional msg status)
                   (setq closed t close-msg msg close-status status)))
                ((symbol-function 'gptel-abort) #'ignore))
        (ogent-ui--watchdog-timeout "stuck-1"))
      (should closed)
      (should (eq close-status 'error))
      (should (stringp close-msg))
      (should (string-match-p "timed out" close-msg))
      ;; The stale timer reference is cleared.
      (should-not (ogent-ui-request-watchdog request)))))

(ert-deftest ogent-ui-watchdog-ignores-finished-request ()
  "The watchdog never re-closes a finished, closed, or unknown request."
  (let ((ogent-ui--request-table (make-hash-table :test #'equal))
        (closed nil))
    (cl-letf (((symbol-function 'ogent-ui--close-response)
               (lambda (&rest _) (setq closed t))))
      ;; A request already at a terminal status is left untouched.
      (let ((done-req (make-ogent-ui-request :id "d" :status 'done)))
        (puthash "d" done-req ogent-ui--request-table)
        (ogent-ui--watchdog-timeout "d")
        (should-not closed))
      ;; A request flagged closed is left untouched.
      (let ((closed-req (make-ogent-ui-request :id "c" :status 'type :closed t)))
        (puthash "c" closed-req ogent-ui--request-table)
        (ogent-ui--watchdog-timeout "c")
        (should-not closed))
      ;; An id that already left the table is a silent no-op.
      (ogent-ui--watchdog-timeout "missing")
      (should-not closed))))

(ert-deftest ogent-ui-watchdog-timer-lifecycle ()
  "Arming sets a live timer, re-arming replaces it, nil timeout disables it."
  (let ((request (make-ogent-ui-request :id "wd-life" :status 'wait)))
    (unwind-protect
        (progn
          ;; Disabled when the timeout is nil.
          (let ((ogent-ui-request-timeout nil))
            (ogent-ui--start-watchdog request)
            (should-not (ogent-ui-request-watchdog request)))
          ;; Armed when the timeout is a positive number.
          (let ((ogent-ui-request-timeout 60))
            (ogent-ui--start-watchdog request)
            (let ((first (ogent-ui-request-watchdog request)))
              (should (timerp first))
              (should (memq first timer-list))
              ;; Re-arming cancels the previous timer and installs a new one.
              (ogent-ui--start-watchdog request)
              (should-not (memq first timer-list))
              (should (timerp (ogent-ui-request-watchdog request)))))
          ;; Cancelling clears the slot and unschedules the timer.
          (let ((current (ogent-ui-request-watchdog request)))
            (ogent-ui--cancel-watchdog request)
            (should-not (ogent-ui-request-watchdog request))
            (when (timerp current)
              (should-not (memq current timer-list)))))
      (ogent-ui--cancel-watchdog request))))

(ert-deftest ogent-ui-terminal-status-cancels-watchdog ()
  "Reaching a terminal or paused status cancels the inactivity watchdog."
  (cl-letf (((symbol-function 'ogent-ui--update-block-header) #'ignore)
            ((symbol-function 'ogent-status-update-indicator) #'ignore))
    (dolist (status '(done error aborted paused))
      (let ((request (make-ogent-ui-request :id "wd-term" :status 'type))
            (ogent-ui-request-timeout 60))
        (unwind-protect
            (progn
              (ogent-ui--start-watchdog request)
              (should (ogent-ui-request-watchdog request))
              (ogent-ui--update-status request status)
              (should-not (ogent-ui-request-watchdog request)))
          (ogent-ui--cancel-watchdog request))))))

(ert-deftest ogent-ui-watchdog-uses-model-request-timeout ()
  "The watchdog arms with a model's :request-timeout override.
Models without the property keep the global `ogent-ui-request-timeout'."
  (let ((armed nil))
    (cl-letf (((symbol-function 'run-with-timer)
               (lambda (secs &rest _) (push secs armed) 'stub-timer)))
      ;; The registry property replaces the global timeout.
      (let ((ogent-ui-request-timeout 180)
            (request (make-ogent-ui-request
                      :id "wd-model" :status 'wait
                      :model '(:id "slow-local" :backend gptel-openai
                                   :request-timeout 42))))
        (ogent-ui--start-watchdog request)
        (should (equal armed '(42))))
      ;; Absent the property, the global default still applies.
      (let ((ogent-ui-request-timeout 180)
            (request (make-ogent-ui-request
                      :id "wd-global" :status 'wait
                      :model '(:id "api-fast" :backend gptel-openai))))
        (ogent-ui--start-watchdog request)
        (should (equal (car armed) 180)))
      ;; A model override arms the watchdog even when the global is
      ;; disabled; a disabled global without an override stays off.
      (let ((ogent-ui-request-timeout nil))
        (let ((request (make-ogent-ui-request
                        :id "wd-override" :status 'wait
                        :model '(:id "slow-local" :backend gptel-openai
                                     :request-timeout 42))))
          (ogent-ui--start-watchdog request)
          (should (equal (car armed) 42)))
        (let ((before (length armed))
              (request (make-ogent-ui-request
                        :id "wd-off" :status 'wait
                        :model '(:id "api-fast" :backend gptel-openai))))
          (ogent-ui--start-watchdog request)
          (should (= (length armed) before))
          (should-not (ogent-ui-request-watchdog request)))))))

(ert-deftest ogent-ui-watchdog-timeout-reports-effective-timeout ()
  "The stall message names the request's effective timeout.
A model :request-timeout shows up in the message; models without the
property report the global default."
  (let ((ogent-ui--request-table (make-hash-table :test #'equal))
        (ogent-ui-request-timeout 180)
        (close-msg nil))
    (cl-letf (((symbol-function 'ogent-ui--close-response)
               (lambda (_req &optional msg _status) (setq close-msg msg)))
              ((symbol-function 'gptel-abort) #'ignore))
      (let ((request (make-ogent-ui-request
                      :id "wd-msg-model" :buffer (current-buffer)
                      :status 'wait
                      :model '(:id "slow-local" :backend gptel-openai
                                   :request-timeout 42))))
        (puthash "wd-msg-model" request ogent-ui--request-table)
        (ogent-ui--watchdog-timeout "wd-msg-model")
        (should (equal close-msg
                       "Request timed out after 42s of inactivity")))
      (let ((request (make-ogent-ui-request
                      :id "wd-msg-global" :buffer (current-buffer)
                      :status 'wait
                      :model '(:id "api-fast" :backend gptel-openai))))
        (puthash "wd-msg-global" request ogent-ui--request-table)
        (ogent-ui--watchdog-timeout "wd-msg-global")
        (should (equal close-msg
                       "Request timed out after 180s of inactivity"))))))

(ert-deftest ogent-ui-watchdog-cleanup-failure-blocks-recovery ()
  "Close a failed cleanup visibly and prevent overlapping recovery attempts."
  (with-temp-buffer
    (org-mode)
    (let* ((ogent-ui--request-table (make-hash-table :test #'equal))
           (ogent-ui-request-timeout nil)
           (request (ogent-ui-prepare-response-block "Original" nil
                                                     (ogent-models-ensure "gpt-4o-mini")))
           (recoveries 0))
      (cl-letf (((symbol-function 'ogent-gptel-cancel)
                 (lambda (&rest _) (error "fixture cleanup failure")))
                ((symbol-function 'ogent-ui--handle-provider-error)
                 (lambda (&rest _) (cl-incf recoveries))))
        (ogent-ui--watchdog-timeout (ogent-ui-request-id request))
        (should (ogent-ui-request-closed request))
        (should (= recoveries 0))
        (should (string-match-p "Recovery is blocked" (buffer-string)))
        (should-error (funcall (ogent-ui--fallback-dispatch request) "gpt-4o-mini" nil))
        (should (= 0 (hash-table-count ogent-ui--request-table)))))))

(provide 'ogent-ui-tests)
;;; ogent-ui-tests.el ends here
