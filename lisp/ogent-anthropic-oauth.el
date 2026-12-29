;;; ogent-anthropic-oauth.el --- OAuth authentication for Claude Max -*- lexical-binding: t; -*-

;; Copyright (C) 2025

;; Author: Jake Miller
;; Keywords: convenience, anthropic, oauth
;; Package-Requires: ((emacs "29.1") (gptel "0.9.9.5"))

;;; Commentary:

;; OAuth authentication support for Anthropic Claude Max/Pro plans.
;; Enables browser-based authentication instead of manual API key management.
;;
;; Implementation based on:
;; - OpenCode's opencode-anthropic-auth plugin
;; - Anthropic's OAuth 2.0 + PKCE flow for Claude Code
;;
;; Usage:
;;   (require 'ogent-anthropic-oauth)
;;   M-x ogent-anthropic-login
;;
;; Two authentication modes:
;; - max: OAuth bearer tokens with auto-refresh (Claude Pro/Max subscription)
;; - console: Creates a static API key via OAuth (standard API access)
;;
;; Tokens are stored in `ogent-anthropic-oauth-tokens-dir' and
;; automatically restored across Emacs sessions.

;;; Code:

(require 'cl-lib)
(require 'url)
(require 'json)
(require 'ogent-file)

;; Forward declarations for gptel
(declare-function gptel-backend-name "ext:gptel-request" t t)
(declare-function gptel-anthropic-p "ext:gptel-anthropic" t t)
(declare-function gptel--get-api-key "ext:gptel-request")
(defvar gptel-backend)
(defvar gptel--known-backends)
(defvar gptel--system-message)

;;; OAuth Constants

(defconst ogent-anthropic-oauth--client-id
  "9d1c250a-e61b-44d9-88ed-5944d1962f5e"
  "Anthropic OAuth client ID (shared with Claude Code/OpenCode).")

(defconst ogent-anthropic-oauth--redirect-uri
  "https://console.anthropic.com/oauth/code/callback"
  "OAuth redirect URI.")

(defconst ogent-anthropic-oauth--scope
  "org:create_api_key user:profile user:inference"
  "OAuth scopes to request.")

(defconst ogent-anthropic-oauth--token-url
  "https://console.anthropic.com/v1/oauth/token"
  "OAuth token exchange endpoint.")

(defconst ogent-anthropic-oauth--api-key-url
  "https://api.anthropic.com/api/oauth/claude_cli/create_api_key"
  "Endpoint to create static API key from OAuth token.")

(defconst ogent-anthropic-oauth--beta-features
  "oauth-2025-04-20,claude-code-20250219,interleaved-thinking-2025-05-14,fine-grained-tool-streaming-2025-05-14"
  "Required beta features header for OAuth requests.")

(defconst ogent-anthropic-oauth--system-prefix
  "You are Claude Code, Anthropic's official CLI for Claude."
  "System message prefix required for OAuth tokens to work.")

;;; Configuration

(defgroup ogent-anthropic-oauth nil
  "OAuth authentication for Anthropic Claude."
  :group 'ogent)

(defcustom ogent-anthropic-oauth-tokens-dir
  (expand-file-name "ogent/anthropic-oauth/" user-emacs-directory)
  "Directory where Anthropic OAuth tokens are stored."
  :type 'directory
  :group 'ogent-anthropic-oauth)

(defvar ogent-anthropic-oauth--token-file nil
  "File where tokens are cached.  Set from `ogent-anthropic-oauth-tokens-dir'.")

(defvar ogent-anthropic-oauth--known-token-paths
  '("~/.emacs.d/ogent/anthropic-oauth/tokens.el"
    "~/.emacs.d/.local/cache/ogent/anthropic-oauth/tokens.el"
    "~/.config/emacs/ogent/anthropic-oauth/tokens.el"
    "~/.config/doom/ogent/anthropic-oauth/tokens.el"
    "~/.doom.d/ogent/anthropic-oauth/tokens.el"
    ;; Jake's custom Doom location
    "~/vault/projects/config/nixconfig/home-nixpkgs/doom-emacs/.local/cache/ogent/anthropic-oauth/tokens.el")
  "Known paths where OAuth tokens might be stored.")

(defun ogent-anthropic-oauth--find-existing-token-file ()
  "Find existing token file in known locations.
Checks multiple possible locations for Doom/Spacemacs compatibility."
  (let ((candidates
         (append
          (list
           ;; Primary location from customization
           (expand-file-name "tokens.el" ogent-anthropic-oauth-tokens-dir)
           ;; Doom Emacs cache location (bound variable)
           (when (bound-and-true-p doom-cache-dir)
             (expand-file-name "ogent/anthropic-oauth/tokens.el" doom-cache-dir))
           ;; Doom Emacs cache location (standard path)
           (expand-file-name ".local/cache/ogent/anthropic-oauth/tokens.el"
                             user-emacs-directory)
           ;; XDG location
           (expand-file-name "emacs/ogent/anthropic-oauth/tokens.el"
                             (or (getenv "XDG_DATA_HOME")
                                 (expand-file-name "~/.local/share")))
           ;; Doom with custom DOOMDIR
           (when (getenv "DOOMDIR")
             (expand-file-name ".local/cache/ogent/anthropic-oauth/tokens.el"
                               (getenv "DOOMDIR"))))
          ;; Known paths (expanded)
          (mapcar #'expand-file-name ogent-anthropic-oauth--known-token-paths))))
    (cl-find-if #'file-exists-p (delq nil candidates))))

(defun ogent-anthropic-oauth--token-file ()
  "Return the path to the token file, creating directory if needed."
  (unless ogent-anthropic-oauth--token-file
    (setq ogent-anthropic-oauth--token-file
          (or (ogent-anthropic-oauth--find-existing-token-file)
              (expand-file-name "tokens.el" ogent-anthropic-oauth-tokens-dir))))
  ogent-anthropic-oauth--token-file)

;;; State Storage

(defvar ogent-anthropic-oauth--tokens nil
  "Current OAuth tokens plist, or nil if not authenticated.")

(defvar ogent-anthropic-oauth--pending-save nil
  "Unsaved (TOKENS . PREVIOUS-TOKENS) pair for a conditional retry.")

(defvar ogent-anthropic-oauth--mode nil
  "Current auth mode: `max' for bearer tokens, `console' for API key.")

;;; PKCE Implementation (RFC 7636)

(defun ogent-anthropic-oauth--random-bytes (length)
  "Generate LENGTH random bytes as a unibyte string."
  (let ((bytes (make-string length 0)))
    (dotimes (i length)
      (aset bytes i (random 256)))
    bytes))

(defun ogent-anthropic-oauth--base64url-encode (string)
  "Encode STRING as base64url per RFC 4648.
URL-safe characters, no padding."
  (let ((b64 (base64-encode-string string t)))
    (setq b64 (replace-regexp-in-string "+" "-" b64))
    (setq b64 (replace-regexp-in-string "/" "_" b64))
    (replace-regexp-in-string "=" "" b64)))

(defun ogent-anthropic-oauth--sha256 (string)
  "Compute SHA-256 hash of STRING as raw bytes."
  (secure-hash 'sha256 string nil nil t))

(defun ogent-anthropic-oauth--generate-pkce ()
  "Generate PKCE verifier and challenge.
Return plist (:verifier VERIFIER :challenge CHALLENGE)."
  (let* ((verifier (ogent-anthropic-oauth--base64url-encode
                    (ogent-anthropic-oauth--random-bytes 63)))
         (challenge (ogent-anthropic-oauth--base64url-encode
                     (ogent-anthropic-oauth--sha256 verifier))))
    (list :verifier verifier :challenge challenge)))

;;; Token Storage

(defun ogent-anthropic-oauth--restore-tokens ()
  "Restore saved tokens from file.  Return tokens plist or nil."
  (let ((file (ogent-anthropic-oauth--token-file)))
    (when (file-exists-p file)
      (condition-case nil
          (let ((coding-system-for-read 'utf-8-auto-dos))
            (with-temp-buffer
              (insert-file-contents-literally file)
              (goto-char (point-min))
              (read (current-buffer))))
        (error nil)))))

(defun ogent-anthropic-oauth--save-tokens (tokens)
  "Save TOKENS to file.  Return TOKENS."
  (let ((file (ogent-anthropic-oauth--token-file))
        (print-length nil)
        (print-level nil)
        (coding-system-for-write 'utf-8-unix))
    (make-directory (file-name-directory file) t)
    (with-temp-buffer
      (insert ";; Anthropic OAuth tokens - do not edit manually\n")
      (insert ";; Generated by ogent-anthropic-oauth.el\n\n")
      (prin1 tokens (current-buffer))
      (ogent-file-write-atomically file #o600))
    tokens))

(defun ogent-anthropic-oauth--store-state ()
  "Return the token file and both credential records before prompting."
  (let ((file (ogent-anthropic-oauth--token-file))
        (disk (ogent-anthropic-oauth--restore-tokens)))
    (when (and (not disk) (file-exists-p file))
      (user-error "Cannot read token file"))
    (list file ogent-anthropic-oauth--tokens disk)))

(defun ogent-anthropic-oauth--update-login (state &optional tokens)
  "Save TOKENS or log out if the store still matches STATE."
  (ogent-file-call-with-lock
   (car state)
   (lambda ()
     (unless (equal state (ogent-anthropic-oauth--store-state))
       (user-error "Credentials changed during authorization"))
     (if tokens
         (prog1 (ogent-anthropic-oauth--save-tokens tokens)
           (setq ogent-anthropic-oauth--pending-save nil))
       (ogent-anthropic-oauth--clear-tokens)))))

(defun ogent-anthropic-oauth--clear-tokens ()
  "Clear all stored tokens."
  (let ((file (ogent-anthropic-oauth--token-file)))
    (when (file-exists-p file)
      (delete-file file)))
  (setq ogent-anthropic-oauth--tokens nil
        ogent-anthropic-oauth--pending-save nil)
  (setq ogent-anthropic-oauth--mode nil))

;;; HTTP Helpers

(defun ogent-anthropic-oauth--url-retrieve-sync (url method headers data)
  "Send a synchronous HTTP request to URL with METHOD, HEADERS, and DATA.
Return parsed JSON response as plist."
  (let* ((url-request-method method)
         (url-request-extra-headers
          (append '(("Content-Type" . "application/json")
                    ("Accept" . "application/json"))
                  headers))
         (url-request-data (when data
                             (encode-coding-string
                              (json-encode data) 'utf-8)))
         (buffer (url-retrieve-synchronously url t t 30)))
    (unless buffer
      (error "Failed to connect to %s" url))
    (unwind-protect
        (with-current-buffer buffer
          (goto-char (point-min))
          ;; Skip HTTP headers
          (re-search-forward "\r?\n\r?\n" nil t)
          (let ((json-object-type 'plist)
                (json-array-type 'list)
                (json-key-type 'keyword))
            (condition-case err
                (json-read)
              (error
               (error "Failed to parse response: %s" (error-message-string err))))))
      (kill-buffer buffer))))

;;; OAuth Flow

(defun ogent-anthropic-oauth--authorization-url (mode)
  "Generate OAuth authorization URL for MODE (`max' or `console').
Return plist (:url URL :verifier VERIFIER)."
  (let* ((pkce (ogent-anthropic-oauth--generate-pkce))
         (verifier (plist-get pkce :verifier))
         (challenge (plist-get pkce :challenge))
         (base-url (if (eq mode 'console)
                       "https://console.anthropic.com"
                     "https://claude.ai"))
         (params `(("code" . "true")
                   ("client_id" . ,ogent-anthropic-oauth--client-id)
                   ("response_type" . "code")
                   ("redirect_uri" . ,ogent-anthropic-oauth--redirect-uri)
                   ("scope" . ,ogent-anthropic-oauth--scope)
                   ("code_challenge" . ,challenge)
                   ("code_challenge_method" . "S256")
                   ("state" . ,verifier)))
         (query-string (mapconcat
                        (lambda (p)
                          (concat (url-hexify-string (car p))
                                  "="
                                  (url-hexify-string (cdr p))))
                        params "&")))
    (list :url (concat base-url "/oauth/authorize?" query-string)
          :verifier verifier)))

(defun ogent-anthropic-oauth--exchange-code (code verifier)
  "Exchange authorization CODE using VERIFIER.
Return token plist with :access-token, :refresh-token, :expires-at."
  (let* ((code-parts (split-string code "#"))
         (auth-code (car code-parts))
         (state (cadr code-parts))
         (response (ogent-anthropic-oauth--url-retrieve-sync
                    ogent-anthropic-oauth--token-url
                    "POST" nil
                    `(:grant_type "authorization_code"
                                  :code ,auth-code
                                  :state ,state
                                  :client_id ,ogent-anthropic-oauth--client-id
                                  :redirect_uri ,ogent-anthropic-oauth--redirect-uri
                                  :code_verifier ,verifier))))
    (unless (plist-get response :access_token)
      (error "Token exchange failed: %s"
             (or (plist-get response :error_description)
                 (plist-get response :error)
                 "Unknown error")))
    (list :access-token (plist-get response :access_token)
          :refresh-token (plist-get response :refresh_token)
          :expires-at (+ (floor (float-time))
                         (or (plist-get response :expires_in) 3600)))))

(define-error 'ogent-anthropic-oauth-refresh-rejected
              "OAuth refresh token rejected")

(defun ogent-anthropic-oauth--refresh-token (refresh-token)
  "Refresh access token using REFRESH-TOKEN.
Return updated token plist."
  (let ((response (ogent-anthropic-oauth--url-retrieve-sync
                   ogent-anthropic-oauth--token-url
                   "POST" nil
                   `(:grant_type "refresh_token"
                                 :refresh_token ,refresh-token
                                 :client_id ,ogent-anthropic-oauth--client-id))))
    (unless (and (stringp (plist-get response :access_token))
                 (not (equal (plist-get response :access_token) "")))
      (when (member (plist-get response :error)
                    '("invalid_grant" "invalid_token" "invalid_refresh_token"))
        (signal 'ogent-anthropic-oauth-refresh-rejected nil))
      (error "Token refresh failed: %s"
             (or (plist-get response :error_description)
                 (plist-get response :error)
                 "Unknown error")))
    (list :access-token (plist-get response :access_token)
          :refresh-token (let ((rotated (plist-get response :refresh_token)))
                           (if (and (stringp rotated) (not (equal rotated "")))
                               rotated
                             refresh-token))
          :expires-at (+ (floor (float-time))
                         (or (plist-get response :expires_in) 3600)))))

(defun ogent-anthropic-oauth--create-api-key (access-token)
  "Create static API key using ACCESS-TOKEN (console mode).
Return API key string."
  (let ((response (ogent-anthropic-oauth--url-retrieve-sync
                   ogent-anthropic-oauth--api-key-url
                   "POST"
                   `(("Authorization" . ,(concat "Bearer " access-token)))
                   nil)))
    (or (plist-get response :raw_key)
        (error "Failed to create API key: %s"
               (or (plist-get response :error) "Unknown error")))))

;;; Token Management

(defun ogent-anthropic-oauth--sync-refresh (previous &optional updated)
  "Replace PREVIOUS credentials with UPDATED or clear a rejected grant.
Compare the full record because access tokens can change without rotation."
  (let ((file (ogent-anthropic-oauth--token-file)))
    (condition-case nil
        (ogent-file-call-with-lock
         file
         (lambda ()
           (let ((disk (ogent-anthropic-oauth--restore-tokens))
                 (memory ogent-anthropic-oauth--tokens))
             (cond
              ;; A nested request or login replaced our in-memory grant.
              ((not (eq memory (or updated previous))))
              ((and (not disk) (file-exists-p file))
               (error "Cannot read token file"))
              ((not (equal disk previous))
               (setq ogent-anthropic-oauth--tokens disk
                     ogent-anthropic-oauth--mode (plist-get disk :mode)
                     ogent-anthropic-oauth--pending-save nil))
              (updated
               (ogent-anthropic-oauth--save-tokens updated)
               (setq ogent-anthropic-oauth--pending-save nil))
              (t
               (ogent-anthropic-oauth--clear-tokens)
               (message "Token refresh failed.  Run M-x ogent-anthropic-login"))))))
      (error
       (message "Could not update the token file.  Credentials retained for retry")))))

(defun ogent-anthropic-oauth--expired-p (tokens)
  "Return non-nil when TOKENS require a refresh."
  (and (eq (plist-get tokens :type) 'auth/oauth)
       (plist-get tokens :expires-at)
       (>= (float-time) (plist-get tokens :expires-at))))

(defun ogent-anthropic-oauth--ensure-valid-token ()
  "Return a valid access token, refreshing expired credentials as needed.
Retry once if a rejected grant was concurrently replaced and the
replacement has also expired.  Keep unsaved rotations in memory."
  (ogent-anthropic-oauth--ensure-tokens-loaded)
  (when-let* ((pending ogent-anthropic-oauth--pending-save))
    (ogent-anthropic-oauth--sync-refresh (cdr pending) (car pending)))
  (let ((attempts 2))
    (while (and (> attempts 0)
                (ogent-anthropic-oauth--expired-p ogent-anthropic-oauth--tokens))
      (let* ((tokens ogent-anthropic-oauth--tokens)
             (previous (if ogent-anthropic-oauth--pending-save
                           (cdr ogent-anthropic-oauth--pending-save)
                         (and (file-exists-p (ogent-anthropic-oauth--token-file))
                              tokens)))
             (refresh (plist-get tokens :refresh-token)))
        (condition-case nil
            (let ((new (ogent-anthropic-oauth--refresh-token refresh))
                  (updated (copy-sequence tokens)))
              (setq attempts 0)
              (when (eq tokens ogent-anthropic-oauth--tokens)
                (setf (plist-get updated :api-key) (plist-get new :access-token)
                      (plist-get updated :refresh-token) (plist-get new :refresh-token)
                      (plist-get updated :expires-at) (plist-get new :expires-at))
                (setq ogent-anthropic-oauth--tokens updated
                      ogent-anthropic-oauth--pending-save (cons updated previous))
                (ogent-anthropic-oauth--sync-refresh previous updated)))
          (ogent-anthropic-oauth-refresh-rejected
           (ogent-anthropic-oauth--sync-refresh tokens)
           (setq attempts (if (equal tokens ogent-anthropic-oauth--tokens)
                              0
                            (1- attempts))))
          (error
           (setq attempts 0)
           (message "Token refresh failed.  Credentials retained for retry")))))
    (unless (ogent-anthropic-oauth--expired-p ogent-anthropic-oauth--tokens)
      (plist-get ogent-anthropic-oauth--tokens :api-key))))

;;; Public API

(defun ogent-anthropic-oauth-authenticated-p ()
  "Return non-nil if OAuth authentication is active."
  (ogent-anthropic-oauth--ensure-valid-token))

(defun ogent-anthropic-oauth-mode ()
  "Return current auth mode (`max', `console') or nil."
  (ogent-anthropic-oauth--ensure-valid-token)
  ogent-anthropic-oauth--mode)

(defun ogent-anthropic-oauth-get-headers ()
  "Return OAuth headers for Anthropic API requests, or nil.
For max mode: Bearer token with beta headers.
For console mode: Standard x-api-key header."
  (when-let* ((api-key (ogent-anthropic-oauth--ensure-valid-token)))
    (if (eq (plist-get ogent-anthropic-oauth--tokens :type) 'auth/oauth)
        `(("Authorization" . ,(concat "Bearer " api-key))
          ("anthropic-version" . "2023-06-01")
          ("anthropic-beta" . ,ogent-anthropic-oauth--beta-features))
      `(("x-api-key" . ,api-key)
        ("anthropic-version" . "2023-06-01")))))

(defun ogent-anthropic-oauth-using-bearer-p ()
  "Return non-nil if using OAuth bearer tokens (max mode)."
  (and (ogent-anthropic-oauth--ensure-valid-token)
       (eq (plist-get ogent-anthropic-oauth--tokens :type) 'auth/oauth)))

;;; User Commands

;;;###autoload
(defun ogent-anthropic-login (&optional mode)
  "Log in to Anthropic via OAuth.

Prompts for login MODE if not provided:
- `max': Use refresh tokens with auto-refresh (Claude Pro/Max subscription)
- `console': Create static API key (standard API access)

Opens browser for authorization, then prompts for the authorization code."
  (interactive
   (list (intern (completing-read
                  "Anthropic login mode: "
                  '("max" "console")
                  nil t nil nil "max"))))
  
  ;; Generate OAuth URL
  (pcase-let* ((state (ogent-anthropic-oauth--store-state))
               (`(:url ,url :verifier ,verifier)
                (ogent-anthropic-oauth--authorization-url mode)))
    
    ;; Copy URL to clipboard
    (when (fboundp 'gui-set-selection)
      (gui-set-selection 'CLIPBOARD url))
    
    ;; Prompt and open browser
    (read-from-minibuffer
     (format "Authorization URL copied to clipboard.\nPress ENTER to open browser.\nURL: %s\n" url))
    (browse-url url)
    
    ;; Get authorization code
    (let ((code (read-string "Paste the authorization code from the redirect URL: ")))
      (when (string-empty-p code)
        (user-error "Authorization cancelled"))
      
      ;; Exchange code for tokens
      (message "Exchanging authorization code...")
      (condition-case err
          (let ((token-data (ogent-anthropic-oauth--exchange-code code verifier)))
            
            (cond
             ;; Console mode: create static API key
             ((eq mode 'console)
              (let ((api-key (ogent-anthropic-oauth--create-api-key
                              (plist-get token-data :access-token))))
                (setq ogent-anthropic-oauth--tokens
                      (ogent-anthropic-oauth--update-login
                       state
                       (list :mode 'console
                             :type 'auth/token
                             :api-key api-key
                             :created-at (floor (float-time)))))
                (setq ogent-anthropic-oauth--mode 'console)
                (message "Logged in to Anthropic (console mode). API key stored.")))
             
             ;; Max mode: store refresh token for auto-renewal
             ((eq mode 'max)
              (setq ogent-anthropic-oauth--tokens
                    (ogent-anthropic-oauth--update-login
                     state
                     (list :mode 'max
                           :type 'auth/oauth
                           :api-key (plist-get token-data :access-token)
                           :refresh-token (plist-get token-data :refresh-token)
                           :expires-at (plist-get token-data :expires-at)
                           :created-at (floor (float-time)))))
              (setq ogent-anthropic-oauth--mode 'max)
              (message "Logged in to Anthropic (max mode). Tokens stored with auto-refresh."))))
        
        (error
         (user-error "Failed to exchange authorization code: %s"
                     (error-message-string err)))))))

;;;###autoload
(defun ogent-anthropic-logout ()
  "Clear Anthropic OAuth tokens."
  (interactive)
  (if (not ogent-anthropic-oauth--tokens)
      (message "Not logged in to Anthropic OAuth")
    (let ((state (ogent-anthropic-oauth--store-state)))
      (when (yes-or-no-p "Clear Anthropic OAuth tokens? ")
        (ogent-anthropic-oauth--update-login state)
        (message "Cleared Anthropic OAuth tokens")))))

;;;###autoload
(defun ogent-anthropic-status ()
  "Display current Anthropic OAuth authentication status."
  (interactive)
  (if-let* ((tokens (or ogent-anthropic-oauth--tokens
                        (ogent-anthropic-oauth--restore-tokens))))
      (let* ((mode (plist-get tokens :mode))
             (auth-type (plist-get tokens :type))
             (expires-at (plist-get tokens :expires-at))
             (created-at (plist-get tokens :created-at)))
        (message "Anthropic OAuth: %s mode, %s%s"
                 mode
                 (if (eq auth-type 'auth/oauth)
                     (if (and expires-at (> (floor (float-time)) expires-at))
                         "token expired (will refresh)"
                       "token valid")
                   "API key active")
                 (if created-at
                     (format " (created %s)"
                             (format-time-string "%Y-%m-%d" created-at))
                   "")))
    (message "Not logged in to Anthropic OAuth. Run M-x ogent-anthropic-login")))

;;; Claude Code compatibility aliases

;;;###autoload
(defun ogent-claude-code-login (&optional mode)
  "Log in through the Claude Code-compatible OAuth flow.
MODE defaults to `max' for Claude Pro/Max subscriptions."
  (interactive
   (list (intern (completing-read
                  "Claude Code login mode: "
                  '("max" "console")
                  nil t nil nil "max"))))
  (ogent-anthropic-login (or mode 'max)))

;;;###autoload
(defun ogent-claude-code-logout ()
  "Clear Claude Code-compatible OAuth tokens."
  (interactive)
  (ogent-anthropic-logout))

;;;###autoload
(defun ogent-claude-code-status ()
  "Display Claude Code-compatible OAuth authentication status."
  (interactive)
  (ogent-anthropic-status))

(defun ogent-claude-code-authenticated-p ()
  "Return non-nil if Claude Code-compatible OAuth is active."
  (ogent-anthropic-oauth-authenticated-p))

;;; gptel Integration via Advice

(defvar ogent-anthropic-oauth-debug nil
  "When non-nil, log debug messages for OAuth operations.")

(defun ogent-anthropic-oauth--ensure-tokens-loaded ()
  "Ensure tokens are loaded from disk if not already in memory."
  (unless ogent-anthropic-oauth--tokens
    ;; Only reset token file if we haven't found one yet
    (unless (and ogent-anthropic-oauth--token-file
                 (file-exists-p ogent-anthropic-oauth--token-file))
      (setq ogent-anthropic-oauth--token-file nil))
    (setq ogent-anthropic-oauth--tokens (ogent-anthropic-oauth--restore-tokens))
    (when ogent-anthropic-oauth--tokens
      (setq ogent-anthropic-oauth--mode
            (plist-get ogent-anthropic-oauth--tokens :mode)))))

(defun ogent-anthropic-oauth--get-oauth-headers-for-gptel ()
  "Get OAuth headers if tokens available and backend is Anthropic."
  ;; Ensure tokens are loaded
  (ogent-anthropic-oauth--ensure-tokens-loaded)
  (when ogent-anthropic-oauth-debug
    (message "OAuth debug: backend=%S anthropic-p=%S tokens=%S token-file=%S"
             (and (boundp 'gptel-backend) gptel-backend
                  (type-of gptel-backend))
             (and (fboundp 'gptel-anthropic-p)
                  (boundp 'gptel-backend)
                  gptel-backend
                  (gptel-anthropic-p gptel-backend))
             (and ogent-anthropic-oauth--tokens t)
             ogent-anthropic-oauth--token-file))
  (when (and (boundp 'gptel-backend)
             gptel-backend
             (fboundp 'gptel-anthropic-p)
             (gptel-anthropic-p gptel-backend))
    (ogent-anthropic-oauth-get-headers)))

(defun ogent-anthropic-oauth--using-oauth-for-gptel-p ()
  "Return non-nil if current gptel request should use OAuth."
  (let ((result (and (boundp 'gptel-backend)
                     gptel-backend
                     (fboundp 'gptel-anthropic-p)
                     (gptel-anthropic-p gptel-backend)
                     (ogent-anthropic-oauth-using-bearer-p))))
    (when ogent-anthropic-oauth-debug
      (message "OAuth debug: using-oauth-p=%S bearer-p=%S type=%S"
               result
               (ogent-anthropic-oauth-using-bearer-p)
               (plist-get ogent-anthropic-oauth--tokens :type)))
    result))

(defun ogent-anthropic-oauth--backend-header (&rest _info)
  "Return headers for an OAuth Anthropic backend.
Use Bearer OAuth headers when OAuth is active, otherwise the standard
x-api-key headers (matching gptel's default).  gptel now calls the
backend `header' with an INFO argument, so we accept and ignore any args.

Signal when neither path yields credentials.  The first OAuth request
through a backend installs this function on it permanently (see
`ogent-anthropic-oauth--install-backend-header'), so a later token
expiry lands here - and on an OAuth-only backend there is no API key to
fall back on.  Returning nil there would ship an unauthenticated request
and surface as an opaque 401 instead of naming the fix."
  (if (ogent-anthropic-oauth--using-oauth-for-gptel-p)
      (ogent-anthropic-oauth--get-oauth-headers-for-gptel)
    (if-let* ((key (ignore-errors (gptel--get-api-key))))
        `(("x-api-key" . ,key)
          ("anthropic-version" . "2023-06-01")
          ("anthropic-beta" . "extended-cache-ttl-2025-04-11"))
      (user-error
       "Anthropic auth unavailable for %s: no OAuth token and no API key.  Run M-x ogent-claude-code-login"
       (or (and (boundp 'gptel-backend)
                gptel-backend
                (fboundp 'gptel-backend-name)
                (ignore-errors (gptel-backend-name gptel-backend)))
           "the current backend")))))

(defun ogent-anthropic-oauth--install-backend-header (backend)
  "Permanently set BACKEND's `header' slot to the OAuth-aware function.
The old approach -- temporarily overriding the header inside the
`gptel-curl--get-args' advice -- does not survive into the point where
gptel actually reads the header, so the default x-api-key leaked out and
Anthropic rejected the request.  The header function is dynamic, so a
non-OAuth request through the same backend still gets x-api-key headers."
  (when (and backend (recordp backend))
    (let ((slot (ogent-anthropic-oauth--get-header-slot-index)))
      (unless (eq (aref backend slot) #'ogent-anthropic-oauth--backend-header)
        (aset backend slot #'ogent-anthropic-oauth--backend-header)))))

(defun ogent-anthropic-oauth--request-data-advice (orig-fn backend prompts &rest args)
  "Prepend the Claude Code system message for OAuth requests.
ORIG-FN is the original `gptel--request-data' method.
BACKEND and PROMPTS are passed through; ARGS forwards any additional
arguments gptel passes (its `gptel--request-data' arity has grown across
versions, so we must not pin the count or the call fails with
\"Wrong number of arguments\")."
  ;; Ensure tokens are loaded before checking
  (ogent-anthropic-oauth--ensure-tokens-loaded)
  (if (ogent-anthropic-oauth--using-oauth-for-gptel-p)
      ;; Use exact Claude Code system message - Anthropic requires exact match
      ;; for OAuth tokens to work. Additional instructions must go in user prompt.
      (let ((gptel--system-message ogent-anthropic-oauth--system-prefix))
        ;; Make sure the backend emits OAuth (Bearer) headers, not x-api-key.
        ;; This runs before gptel builds the request headers.
        (ogent-anthropic-oauth--install-backend-header backend)
        (when ogent-anthropic-oauth-debug
          (message "OAuth debug: using system message: %s" gptel--system-message))
        (apply orig-fn backend prompts args))
    (apply orig-fn backend prompts args)))

(defvar ogent-anthropic-oauth--header-slot-index nil
  "Cached slot index for gptel-backend header field.")

(defun ogent-anthropic-oauth--get-header-slot-index ()
  "Get the slot index for the header field in gptel-backend struct."
  (or ogent-anthropic-oauth--header-slot-index
      (setq ogent-anthropic-oauth--header-slot-index
            (cl-struct-slot-offset 'gptel-backend 'header))))

(defun ogent-anthropic-oauth--curl-args-advice (orig-fn data token &rest args)
  "Inject OAuth headers into curl arguments.
ORIG-FN is `gptel-curl--get-args', DATA and TOKEN are passed through;
ARGS forwards any additional arguments gptel passes (its arity has grown
across versions, so we must not pin the count)."
  (if-let* ((oauth-headers (ogent-anthropic-oauth--get-oauth-headers-for-gptel)))
      ;; Temporarily override the backend's header slot
      (let* ((backend gptel-backend)
             (slot-idx (ogent-anthropic-oauth--get-header-slot-index))
             (original-header (aref backend slot-idx)))
        (when ogent-anthropic-oauth-debug
          (message "OAuth debug: injecting headers: %S" oauth-headers))
        (unwind-protect
            (progn
              ;; Set header slot to our OAuth headers function
              ;; gptel's backend `header' function is now called with an
              ;; `info' argument ((lambda (_info) ...)); accept any args so
              ;; the OAuth headers replace the default x-api-key header
              ;; instead of erroring (which would leak the x-api-key header).
              (aset backend slot-idx (lambda (&rest _) oauth-headers))
              (apply orig-fn data token args))
          ;; Restore original header
          (aset backend slot-idx original-header)))
    (apply orig-fn data token args)))

(defvar ogent-anthropic-oauth--advice-installed nil
  "Non-nil if gptel advice has been installed.")

(defun ogent-anthropic-oauth--install-curl-advice ()
  "Install advice on gptel-curl--get-args if available."
  (when (fboundp 'gptel-curl--get-args)
    (unless (advice-member-p #'ogent-anthropic-oauth--curl-args-advice
                             'gptel-curl--get-args)
      (advice-add 'gptel-curl--get-args :around
                  #'ogent-anthropic-oauth--curl-args-advice))))

(defun ogent-anthropic-oauth--install-request-advice ()
  "Install advice on gptel--request-data if available."
  ;; gptel--request-data is a cl-defgeneric, advice works on the dispatcher
  (when (fboundp 'gptel--request-data)
    (unless (advice-member-p #'ogent-anthropic-oauth--request-data-advice
                             'gptel--request-data)
      (advice-add 'gptel--request-data :around
                  #'ogent-anthropic-oauth--request-data-advice)
      (when ogent-anthropic-oauth-debug
        (message "OAuth debug: installed advice on gptel--request-data")))))

(defun ogent-anthropic-oauth-enable ()
  "Enable OAuth support for Anthropic backends in gptel."
  (interactive)
  (unless ogent-anthropic-oauth--advice-installed
    ;; Install immediately if already loaded
    (ogent-anthropic-oauth--install-curl-advice)
    (ogent-anthropic-oauth--install-request-advice)
    ;; Also install when loaded later
    (with-eval-after-load 'gptel-curl
      (ogent-anthropic-oauth--install-curl-advice))
    (with-eval-after-load 'gptel
      (ogent-anthropic-oauth--install-request-advice))
    (setq ogent-anthropic-oauth--advice-installed t)
    (message "Anthropic OAuth support enabled")))

(defun ogent-anthropic-oauth-disable ()
  "Disable OAuth support for Anthropic backends in gptel."
  (interactive)
  (when ogent-anthropic-oauth--advice-installed
    (advice-remove 'gptel-curl--get-args
                   #'ogent-anthropic-oauth--curl-args-advice)
    (advice-remove 'gptel--request-data
                   #'ogent-anthropic-oauth--request-data-advice)
    (setq ogent-anthropic-oauth--advice-installed nil)
    (message "Anthropic OAuth support disabled")))

;;; Auto-enable on load

(with-eval-after-load 'gptel
  (ogent-anthropic-oauth-enable)
  (ogent-anthropic-oauth--ensure-tokens-loaded))

(provide 'ogent-anthropic-oauth)

;;; ogent-anthropic-oauth.el ends here
