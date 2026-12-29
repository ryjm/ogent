;;; ogent-edit-tests.el --- Tests for inline edit modules -*- lexical-binding: t; -*-

(require 'ogent-test-helper)
(require 'ogent-edit-format)
(require 'ogent-edit-parse)
(require 'ogent-edit-display)
(require 'ogent-edit-log)
(require 'ogent-edit)
(require 'flymake)
(require 'smerge-mode)
(declare-function ogent-analytics--get-db "ogent-analytics")

(defvar flycheck-current-errors)
(defvar gptel-backend)
(defvar gptel-model)
(defvar gptel-use-tools)
(defvar gptel-tools)
(defvar ogent-edit-tests--backend nil)

;;; Format Tests

(ert-deftest ogent-edit-format-constants-defined ()
  "Edit format constants are properly defined."
  (should (stringp ogent-edit-search-marker))
  (should (stringp ogent-edit-separator))
  (should (stringp ogent-edit-replace-marker))
  (should (string-match-p "SEARCH" ogent-edit-search-marker))
  (should (string-match-p "REPLACE" ogent-edit-replace-marker)))

(ert-deftest ogent-edit-mode-to-language ()
  "Mode names convert to language identifiers correctly."
  (should (string= (ogent-edit--mode-to-language "emacs-lisp-mode") "elisp"))
  (should (string= (ogent-edit--mode-to-language "python-mode") "python"))
  (should (string= (ogent-edit--mode-to-language "javascript-mode") "javascript"))
  (should (string= (ogent-edit--mode-to-language "rust-mode") "rust"))
  (should (string= (ogent-edit--mode-to-language "unknown-mode") "")))

(ert-deftest ogent-edit-wrap-prompt ()
  "Edit prompts are wrapped correctly with context."
  (let ((wrapped (ogent-edit-wrap-prompt
                  "Fix the bug"
                  "test.el"
                  "emacs-lisp-mode"
                  "(defun foo () nil)")))
    (should (string-match-p "test.el" wrapped))
    (should (string-match-p "emacs-lisp-mode" wrapped))
    (should (string-match-p "Fix the bug" wrapped))
    (should (string-match-p "defun foo" wrapped))
    (should (string-match-p "SEARCH/REPLACE" wrapped))))

(ert-deftest ogent-edit-id-generation ()
  "Edit IDs are generated sequentially."
  (ogent-edit--reset-counter)
  (should (string= (ogent-edit--generate-id) "ogent-edit-001"))
  (should (string= (ogent-edit--generate-id) "ogent-edit-002"))
  (should (string= (ogent-edit--generate-id) "ogent-edit-003"))
  (ogent-edit--reset-counter)
  (should (string= (ogent-edit--generate-id) "ogent-edit-001")))

;;; Parser Tests

(ert-deftest ogent-edit-parse-single-block ()
  "Parse a single SEARCH/REPLACE block."
  (let* ((response "Here's the fix:

<<<<<<< SEARCH
(defun foo ()
  nil)
=======
(defun foo ()
  t)
>>>>>>> REPLACE

This changes the return value.")
         (source-buffer (get-buffer-create "*test-source*"))
         (edits (ogent-edit-parse-response response source-buffer)))
    (unwind-protect
        (progn
          (should (= (length edits) 1))
          (let ((edit (car edits)))
            (should (string= (ogent-edit-old-text edit) "(defun foo ()\n  nil)"))
            (should (string= (ogent-edit-new-text edit) "(defun foo ()\n  t)"))
            (should (eq (ogent-edit-status edit) 'pending))
            (should (ogent-edit-id edit))))
      (kill-buffer source-buffer))))

(ert-deftest ogent-edit-parse-multiple-blocks ()
  "Parse multiple SEARCH/REPLACE blocks."
  (let* ((response "Making two changes:

<<<<<<< SEARCH
(setq x 1)
=======
(setq x 10)
>>>>>>> REPLACE

And also:

<<<<<<< SEARCH
(setq y 2)
=======
(setq y 20)
>>>>>>> REPLACE
")
         (source-buffer (get-buffer-create "*test-source*"))
         (edits (ogent-edit-parse-response response source-buffer)))
    (unwind-protect
        (progn
          (should (= (length edits) 2))
          (should (string= (ogent-edit-old-text (nth 0 edits)) "(setq x 1)"))
          (should (string= (ogent-edit-new-text (nth 0 edits)) "(setq x 10)"))
          (should (string= (ogent-edit-old-text (nth 1 edits)) "(setq y 2)"))
          (should (string= (ogent-edit-new-text (nth 1 edits)) "(setq y 20)")))
      (kill-buffer source-buffer))))

(ert-deftest ogent-edit-parse-no-blocks ()
  "Parse response with no edit blocks."
  (let* ((response "I can't make that change because...")
         (source-buffer (get-buffer-create "*test-source*"))
         (edits (ogent-edit-parse-response response source-buffer)))
    (unwind-protect
        (should (= (length edits) 0))
      (kill-buffer source-buffer))))

(ert-deftest ogent-edit-parse-malformed-block ()
  "Malformed blocks are skipped."
  (let* ((response "<<<<<<< SEARCH
old code
missing separator and end marker")
         (source-buffer (get-buffer-create "*test-source*"))
         (edits (ogent-edit-parse-response response source-buffer)))
    (unwind-protect
        (should (= (length edits) 0))
      (kill-buffer source-buffer))))

;;; Validation Tests

(ert-deftest ogent-edit-validate-found-once ()
  "Validation succeeds when old text is found exactly once."
  (let ((source-buffer (get-buffer-create "*test-validate*")))
    (unwind-protect
        (progn
          (with-current-buffer source-buffer
            (insert "(defun foo () nil)\n(defun bar () t)"))
          (let ((edit (make-ogent-edit
                       :id "test-001"
                       :old-text "(defun foo () nil)"
                       :new-text "(defun foo () t)"
                       :source-buffer source-buffer
                       :status 'pending)))
            (ogent-edit-validate edit)
            (should (ogent-edit-start-pos edit))
            (should (ogent-edit-end-pos edit))
            (should (= (ogent-edit-start-pos edit) 1))
            (should-not (ogent-edit-error-p edit))))
      (kill-buffer source-buffer))))

(ert-deftest ogent-edit-validate-not-found ()
  "Validation fails when old text is not found."
  (let ((source-buffer (get-buffer-create "*test-validate*")))
    (unwind-protect
        (progn
          (with-current-buffer source-buffer
            (insert "(defun bar () t)"))
          (let ((edit (make-ogent-edit
                       :id "test-001"
                       :old-text "(defun foo () nil)"
                       :new-text "(defun foo () t)"
                       :source-buffer source-buffer
                       :status 'pending)))
            (ogent-edit-validate edit)
            (should (ogent-edit-error-p edit))
            (should (string-match-p "not found" (ogent-edit-error-message edit)))))
      (kill-buffer source-buffer))))

(ert-deftest ogent-edit-validate-multiple-matches ()
  "Validation fails when old text matches multiple times."
  (let ((source-buffer (get-buffer-create "*test-validate*")))
    (unwind-protect
        (progn
          (with-current-buffer source-buffer
            (insert "(setq x 1)\n(setq x 1)"))
          (let ((edit (make-ogent-edit
                       :id "test-001"
                       :old-text "(setq x 1)"
                       :new-text "(setq x 2)"
                       :source-buffer source-buffer
                       :status 'pending)))
            (ogent-edit-validate edit)
            (should (ogent-edit-error-p edit))
            (should (string-match-p "2 locations" (ogent-edit-error-message edit)))))
      (kill-buffer source-buffer))))

;;; Display Tests

(ert-deftest ogent-edit-format-conflict ()
  "Conflict markers are formatted correctly."
  (let ((conflict (ogent-edit--format-conflict "old code" "new code")))
    (should (string-match-p "<<<<<<< original" conflict))
    (should (string-match-p "old code" conflict))
    (should (string-match-p "=======" conflict))
    (should (string-match-p "new code" conflict))
    (should (string-match-p ">>>>>>> ogent" conflict))))

(ert-deftest ogent-edit-apply-as-smerge ()
  "Edit is applied as smerge conflict markers."
  (let ((source-buffer (get-buffer-create "*test-smerge*")))
    (unwind-protect
        (progn
          (with-current-buffer source-buffer
            (emacs-lisp-mode)
            (insert "(defun foo () nil)"))
          (let ((edit (make-ogent-edit
                       :id "test-001"
                       :old-text "(defun foo () nil)"
                       :new-text "(defun foo () t)"
                       :source-buffer source-buffer
                       :start-pos 1
                       :end-pos 19
                       :status 'pending)))
            (ogent-edit-apply-as-smerge edit)
            (with-current-buffer source-buffer
              (should (string-match-p "<<<<<<< original"
                                      (buffer-string)))
              (should (string-match-p ">>>>>>> ogent"
                                      (buffer-string)))
              (should (bound-and-true-p smerge-mode)))))
      (kill-buffer source-buffer))))

;;; Logging Tests

(ert-deftest ogent-edit-format-log-entry ()
  "Log entries are formatted correctly."
  (let ((edit (make-ogent-edit
               :id "test-001"
               :old-text "old"
               :new-text "new"
               :source-file "/test/file.el"
               :status 'pending
               :timestamp (current-time))))
    (let ((entry (ogent-edit--format-log-entry edit)))
      (should (string-match-p "\\*\\* Edit: test-001" entry))
      (should (string-match-p ":OGENT_EDIT_ID: test-001" entry))
      (should (string-match-p ":SOURCE_FILE: /test/file.el" entry))
      (should (string-match-p ":STATUS: pending" entry))
      (should (string-match-p "\\*\\*\\* Proposed Change" entry))
      (should (string-match-p "#\\+begin_src diff" entry)))))

(ert-deftest ogent-edit-format-diff ()
  "Diff output is formatted correctly."
  (let ((diff (ogent-edit--format-diff "old line" "new line")))
    (should (string-match-p "#\\+begin_src diff" diff))
    (should (string-match-p "^- old line" diff))
    (should (string-match-p "^\\+ new line" diff))
    (should (string-match-p "#\\+end_src" diff))))

;;; Companion Buffer Logging Integration Tests

(ert-deftest ogent-edit-log-proposal-creates-entry ()
  "Logging a proposal creates an Org entry in companion buffer."
  (let ((source-buffer (get-buffer-create "*test-source-log*"))
        (companion-buffer (get-buffer-create "*ogent:test-source-log*")))
    (unwind-protect
        (progn
          ;; Set up companion link
          (with-current-buffer companion-buffer
            (org-mode)
            (insert "#+title: Test Session\n\n* Session\n"))
          (with-current-buffer source-buffer
            (setq-local ogent-companion--linked-buffer companion-buffer))
          (with-current-buffer companion-buffer
            (setq-local ogent-companion--linked-buffer source-buffer))
          ;; Create and log an edit
          (let ((edit (make-ogent-edit
                       :id "test-log-001"
                       :old-text "old code"
                       :new-text "new code"
                       :source-buffer source-buffer
                       :source-file "/test/file.el"
                       :status 'pending
                       :timestamp (current-time))))
            (ogent-edit-log-proposal edit)
            ;; Verify companion buffer has the entry
            (with-current-buffer companion-buffer
              (should (string-match-p "\\*\\* Edit: test-log-001" (buffer-string)))
              (should (string-match-p ":OGENT_EDIT_ID: test-log-001" (buffer-string)))
              (should (string-match-p ":SOURCE_FILE: /test/file.el" (buffer-string)))
              (should (string-match-p ":STATUS: pending" (buffer-string)))
              (should (string-match-p "\\*\\*\\* Proposed Change" (buffer-string)))
              (should (string-match-p "#\\+begin_src diff" (buffer-string))))))
      (kill-buffer source-buffer)
      (kill-buffer companion-buffer))))

(ert-deftest ogent-edit-log-resolution-updates-status ()
  "Logging a resolution updates STATUS property and adds timestamp."
  (let ((source-buffer (get-buffer-create "*test-source-res*"))
        (companion-buffer (get-buffer-create "*ogent:test-source-res*")))
    (unwind-protect
        (progn
          ;; Set up companion link
          (with-current-buffer companion-buffer
            (org-mode)
            (insert "#+title: Test Session\n\n* Session\n"))
          (with-current-buffer source-buffer
            (setq-local ogent-companion--linked-buffer companion-buffer))
          (with-current-buffer companion-buffer
            (setq-local ogent-companion--linked-buffer source-buffer))
          ;; Create, log proposal, then log resolution
          (let ((edit (make-ogent-edit
                       :id "test-res-001"
                       :old-text "old"
                       :new-text "new"
                       :source-buffer source-buffer
                       :source-file "/test/file.el"
                       :status 'pending
                       :timestamp (current-time))))
            (ogent-edit-log-proposal edit)
            ;; Now resolve it
            (ogent-edit-log-resolution edit 'accepted)
            ;; Verify resolution was logged
            ;; Note: org-set-property may add padding, so use flexible match
            (with-current-buffer companion-buffer
              (should (string-match-p ":STATUS:\\s-*accepted" (buffer-string)))
              (should (string-match-p "\\*\\*\\* Resolution" (buffer-string)))
              (should (string-match-p "Status: accepted" (buffer-string))))))
      (kill-buffer source-buffer)
      (kill-buffer companion-buffer))))

(ert-deftest ogent-edit-log-resolution-rejected ()
  "Rejected edits are logged with rejected status."
  (let ((source-buffer (get-buffer-create "*test-source-rej*"))
        (companion-buffer (get-buffer-create "*ogent:test-source-rej*")))
    (unwind-protect
        (progn
          ;; Set up companion link
          (with-current-buffer companion-buffer
            (org-mode)
            (insert "#+title: Test Session\n\n* Session\n"))
          (with-current-buffer source-buffer
            (setq-local ogent-companion--linked-buffer companion-buffer))
          (with-current-buffer companion-buffer
            (setq-local ogent-companion--linked-buffer source-buffer))
          ;; Create, log proposal, then reject
          (let ((edit (make-ogent-edit
                       :id "test-rej-001"
                       :old-text "old"
                       :new-text "new"
                       :source-buffer source-buffer
                       :source-file "/test/file.el"
                       :status 'pending
                       :timestamp (current-time))))
            (ogent-edit-log-proposal edit)
            (ogent-edit-log-resolution edit 'rejected)
            ;; Verify rejection was logged
            ;; Note: org-set-property may add padding, so use flexible match
            (with-current-buffer companion-buffer
              (should (string-match-p ":STATUS:\\s-*rejected" (buffer-string)))
              (should (string-match-p "Status: rejected" (buffer-string))))))
      (kill-buffer source-buffer)
      (kill-buffer companion-buffer))))

(ert-deftest ogent-edit-log-marker-stored ()
  "Log marker is stored in edit struct for navigation."
  (let ((source-buffer (get-buffer-create "*test-source-marker*"))
        (companion-buffer (get-buffer-create "*ogent:test-source-marker*")))
    (unwind-protect
        (progn
          ;; Set up companion link
          (with-current-buffer companion-buffer
            (org-mode)
            (insert "#+title: Test Session\n\n* Session\n"))
          (with-current-buffer source-buffer
            (setq-local ogent-companion--linked-buffer companion-buffer))
          (with-current-buffer companion-buffer
            (setq-local ogent-companion--linked-buffer source-buffer))
          ;; Create and log an edit
          (let ((edit (make-ogent-edit
                       :id "test-marker-001"
                       :old-text "old"
                       :new-text "new"
                       :source-buffer source-buffer
                       :source-file "/test/file.el"
                       :status 'pending
                       :timestamp (current-time))))
            (ogent-edit-log-proposal edit)
            ;; Verify marker was stored
            (should (ogent-edit-companion-marker edit))
            (should (markerp (ogent-edit-companion-marker edit)))
            (should (eq (marker-buffer (ogent-edit-companion-marker edit))
                        companion-buffer))))
      (kill-buffer source-buffer)
      (kill-buffer companion-buffer))))

(ert-deftest ogent-edit-resolved-hook-logs-resolution ()
  "The resolved hook triggers logging to companion buffer."
  (let ((source-buffer (get-buffer-create "*test-source-hook*"))
        (companion-buffer (get-buffer-create "*ogent:test-source-hook*")))
    (unwind-protect
        (progn
          ;; Set up companion link
          (with-current-buffer companion-buffer
            (org-mode)
            (insert "#+title: Test Session\n\n* Session\n"))
          (with-current-buffer source-buffer
            (setq-local ogent-companion--linked-buffer companion-buffer))
          (with-current-buffer companion-buffer
            (setq-local ogent-companion--linked-buffer source-buffer))
          ;; Create and log an edit
          (let ((edit (make-ogent-edit
                       :id "test-hook-001"
                       :old-text "old"
                       :new-text "new"
                       :source-buffer source-buffer
                       :source-file "/test/file.el"
                       :status 'pending
                       :timestamp (current-time))))
            (ogent-edit-log-proposal edit)
            ;; Simulate resolution via hook (as if smerge resolved)
            (setf (ogent-edit-status edit) 'accepted)
            (run-hook-with-args 'ogent-edit-resolved-hook edit)
            ;; Verify resolution was logged via hook
            (with-current-buffer companion-buffer
              (should (string-match-p ":STATUS:\\s-*accepted" (buffer-string)))
              (should (string-match-p "\\*\\*\\* Resolution" (buffer-string))))))
      (kill-buffer source-buffer)
      (kill-buffer companion-buffer))))

(ert-deftest ogent-edit-accept-current-triggers-hook ()
  "Accepting an edit via ogent-edit-accept-current triggers the resolved hook."
  (let ((source-buffer (get-buffer-create "*test-accept*"))
        (companion-buffer (get-buffer-create "*ogent:test-accept*"))
        (hook-called nil))
    (unwind-protect
        (progn
          ;; Set up companion link
          (with-current-buffer companion-buffer
            (org-mode)
            (insert "#+title: Test Session\n\n* Session\n"))
          (with-current-buffer source-buffer
            (emacs-lisp-mode)
            (insert "(defun foo () nil)")
            (setq-local ogent-companion--linked-buffer companion-buffer))
          (with-current-buffer companion-buffer
            (setq-local ogent-companion--linked-buffer source-buffer))
          ;; Create edit, validate, and apply as smerge
          (let ((edit (make-ogent-edit
                       :id "test-accept-001"
                       :old-text "(defun foo () nil)"
                       :new-text "(defun foo () t)"
                       :source-buffer source-buffer
                       :source-file "/test/file.el"
                       :status 'pending
                       :timestamp (current-time))))
            (ogent-edit-validate edit)
            (ogent-edit-log-proposal edit)
            (ogent-edit-apply-as-smerge edit)
            ;; Track pending edits and add hook in source buffer
            (with-current-buffer source-buffer
              (setq ogent-edit--pending-edits (list edit))
              ;; Add test hook to verify it's called (global, not buffer-local)
              (add-hook 'ogent-edit-resolved-hook
                        (lambda (e) (setq hook-called (ogent-edit-status e)))))
            ;; Accept the edit
            (with-current-buffer source-buffer
              (goto-char (point-min))
              (smerge-next)
              (ogent-edit-accept-current))
            ;; Verify hook was called with accepted status
            (should (eq hook-called 'accepted))
            ;; Verify companion was updated
            (with-current-buffer companion-buffer
              (should (string-match-p ":STATUS:\\s-*accepted" (buffer-string))))))
      ;; Clean up hook
      (remove-hook 'ogent-edit-resolved-hook
                   (lambda (e) (setq hook-called (ogent-edit-status e))))
      (kill-buffer source-buffer)
      (kill-buffer companion-buffer))))

(ert-deftest ogent-edit-reject-current-triggers-hook ()
  "Rejecting an edit via ogent-edit-reject-current triggers the resolved hook."
  (let ((source-buffer (get-buffer-create "*test-reject*"))
        (companion-buffer (get-buffer-create "*ogent:test-reject*"))
        (hook-called nil))
    (unwind-protect
        (progn
          ;; Set up companion link
          (with-current-buffer companion-buffer
            (org-mode)
            (insert "#+title: Test Session\n\n* Session\n"))
          (with-current-buffer source-buffer
            (emacs-lisp-mode)
            (insert "(defun bar () nil)")
            (setq-local ogent-companion--linked-buffer companion-buffer))
          (with-current-buffer companion-buffer
            (setq-local ogent-companion--linked-buffer source-buffer))
          ;; Create edit, validate, and apply as smerge
          (let ((edit (make-ogent-edit
                       :id "test-reject-001"
                       :old-text "(defun bar () nil)"
                       :new-text "(defun bar () t)"
                       :source-buffer source-buffer
                       :source-file "/test/file.el"
                       :status 'pending
                       :timestamp (current-time))))
            (ogent-edit-validate edit)
            (ogent-edit-log-proposal edit)
            (ogent-edit-apply-as-smerge edit)
            ;; Track pending edits and add hook in source buffer
            (with-current-buffer source-buffer
              (setq ogent-edit--pending-edits (list edit))
              ;; Add test hook to verify it's called (global, not buffer-local)
              (add-hook 'ogent-edit-resolved-hook
                        (lambda (e) (setq hook-called (ogent-edit-status e)))))
            ;; Reject the edit
            (with-current-buffer source-buffer
              (goto-char (point-min))
              (smerge-next)
              (ogent-edit-reject-current))
            ;; Verify hook was called with rejected status
            (should (eq hook-called 'rejected))
            ;; Verify companion was updated
            (with-current-buffer companion-buffer
              (should (string-match-p ":STATUS:\\s-*rejected" (buffer-string))))))
      ;; Clean up hook
      (remove-hook 'ogent-edit-resolved-hook
                   (lambda (e) (setq hook-called (ogent-edit-status e))))
      (kill-buffer source-buffer)
      (kill-buffer companion-buffer))))

;;; Integration Tests

(ert-deftest ogent-edit-full-flow ()
  "Test full edit flow: parse, validate, display."
  (let* ((response "<<<<<<< SEARCH
(defun test-fn ()
  \"Original.\")
=======
(defun test-fn ()
  \"Modified.\")
>>>>>>> REPLACE")
         (source-buffer (get-buffer-create "*test-flow*")))
    (unwind-protect
        (progn
          (with-current-buffer source-buffer
            (emacs-lisp-mode)
            (insert "(defun test-fn ()\n  \"Original.\")"))
          (let ((edits (ogent-edit-parse-response response source-buffer)))
            ;; Parse
            (should (= (length edits) 1))
            ;; Validate
            (setq edits (ogent-edit-validate-all edits))
            (should (ogent-edit-valid-p (car edits)))
            ;; Display
            (ogent-edit-apply-all-as-smerge edits)
            (with-current-buffer source-buffer
              (should (string-match-p "<<<<<<< original" (buffer-string)))
              (should (string-match-p "Modified" (buffer-string))))))
      (kill-buffer source-buffer))))

(ert-deftest ogent-edit-request-sends-to-gptel ()
  "ogent-request-edit sends request via gptel with proper prompt and system."
  (let ((source (generate-new-buffer "ogent-edit-send")))
    (unwind-protect
        (progn
          (with-current-buffer source
            (insert "(defun foo () nil)")
            (setq buffer-file-name "/nonexistent/ogent-edit-send.el")
            (emacs-lisp-mode)
            (ogent-test-with-mock-gptel
              (ogent-request-edit "Fix this")
              (let* ((captured (ogent-test-last-request))
                     (prompt (plist-get captured :prompt))
                     (args (plist-get captured :args))
                     (system (plist-get args :system)))
                (should captured)
                (should (string-match-p "Fix this" prompt))
                (should (string-match-p "SEARCH/REPLACE" system))
                (should (plist-get args :stream))
                (should (plist-get args :callback))))
            (setq buffer-file-name nil)
            (kill-buffer)))
      (when (buffer-live-p source)
        (with-current-buffer source
          (setq buffer-file-name nil))
        (kill-buffer source)))))


(ert-deftest ogent-edit-request-creates-companion-before-response ()
  "Edit requests create the companion link before async proposals are logged."
  (let ((source (generate-new-buffer "ogent-edit-companion")))
    (unwind-protect
        (progn
          (with-current-buffer source
            (insert "(defun foo () nil)")
            (setq buffer-file-name "/nonexistent/ogent-edit-companion.el")
            (emacs-lisp-mode)
            (let ((source-buffer (current-buffer))
                  (ogent-edit-log-to-companion t))
              (should-not (ogent-companion--get-linked-buffer source-buffer))
              (ogent-test-with-mock-gptel
                (ogent-request-edit "Fix this")
                (let ((companion
                       (ogent-companion--get-linked-buffer source-buffer)))
                  (should (buffer-live-p companion))
                  (with-current-buffer companion
                    (should (derived-mode-p 'org-mode))))))
            (setq buffer-file-name nil)
            (kill-buffer)))
      (when (buffer-live-p source)
        (with-current-buffer source
          (setq buffer-file-name nil))
        (kill-buffer source)))))

(ert-deftest ogent-edit-request-uses-explicit-bounds ()
  "ogent-request-edit can send a focused buffer slice."
  (let ((source (generate-new-buffer "ogent-edit-bounds")))
    (unwind-protect
        (progn
          (with-current-buffer source
            (insert "(defun first () nil)\n\n(defun second () t)\n")
            (setq buffer-file-name "/nonexistent/ogent-edit-bounds.el")
            (emacs-lisp-mode)
            (let ((start (point-min))
                  (end (save-excursion
                         (goto-char (point-min))
                         (search-forward "\n\n")
                         (match-beginning 0))))
              (ogent-test-with-mock-gptel
                (ogent-request-edit "Return t" start end)
                (let* ((captured (ogent-test-last-request))
                       (prompt (plist-get captured :prompt)))
                  (should captured)
                  (should (string-match-p "defun first" prompt))
                  (should-not (string-match-p "defun second" prompt))
                  (should (= (plist-get ogent-edit--pending-request :region-start)
                             start))
                  (should (= (plist-get ogent-edit--pending-request :region-end)
                             end)))))
            (setq buffer-file-name nil)
            (kill-buffer)))
      (when (buffer-live-p source)
        (with-current-buffer source
          (setq buffer-file-name nil))
        (kill-buffer source)))))

(ert-deftest ogent-edit-request-uses-ogent-default-model ()
  "Edit requests bind gptel to the ogent default model."
  (let ((source (generate-new-buffer "ogent-edit-model")))
    (unwind-protect
        (progn
          (with-current-buffer source
            (insert "(defun foo () nil)")
            (setq buffer-file-name "/nonexistent/ogent-edit-model.el")
            (emacs-lisp-mode)
            (let ((ogent-default-model "fresh-model")
                  (ogent-model-roles nil)
                  (ogent-model-registry
                   '((:id "fresh-model"
                          :backend ogent-edit-tests--backend)))
                  (ogent-edit-tests--backend 'fresh-backend)
                  (gptel-model "stale-model")
                  (gptel-backend 'stale-backend)
                  captured)
              (cl-letf (((symbol-function 'gptel-request)
                         (lambda (_prompt &rest args)
                           (setq captured
                                 (list :model gptel-model
                                       :backend gptel-backend
                                       :stream (plist-get args :stream)))
                           'mock-request)))
                (ogent-request-edit "Fix this")
                (should (equal (plist-get captured :model) "fresh-model"))
                (should (eq (plist-get captured :backend) 'fresh-backend))
                (should (eq (plist-get captured :stream) t))))
            (setq buffer-file-name nil)
            (kill-buffer)))
      (when (buffer-live-p source)
        (with-current-buffer source
          (setq buffer-file-name nil))
        (kill-buffer source)))))

(ert-deftest ogent-edit-request-surfaces-registry-to-gptel ()
  "Edit requests run the same registry setup as every other send path.
Without it `gptel--sanitize-model' can rewrite a model id newer than
bundled gptel to the backend fallback - the transcript would name a
model the request never reached - and the entry's :capabilities and
:request-params would never land on the gptel model symbol."
  (let ((source (generate-new-buffer "ogent-edit-registry")))
    (unwind-protect
        (progn
          (with-current-buffer source
            (insert "(defun foo () nil)")
            (setq buffer-file-name "/nonexistent/ogent-edit-registry.el")
            (emacs-lisp-mode)
            (let ((ogent-default-model "registry-model")
                  (ogent-model-roles nil)
                  (ogent-model-registry
                   '((:id "registry-model"
                          :backend ogent-edit-tests--backend
                          :capabilities (tool-use))))
                  (ogent-edit-tests--backend 'registry-backend)
                  (gptel-model "stale-model")
                  (gptel-backend 'stale-backend)
                  ensured applied)
              (cl-letf (((symbol-function 'gptel-request)
                         (lambda (&rest _) 'mock-request))
                        ((symbol-function 'gptel-backend-p)
                         (lambda (_backend) t))
                        ((symbol-function 'ogent-gptel-ensure-model-on-backend)
                         (lambda (model backend)
                           (setq ensured (cons (plist-get model :id) backend))))
                        ((symbol-function 'ogent-models-apply-gptel-props)
                         (lambda (model)
                           (setq applied (plist-get model :id)))))
                (ogent-request-edit "Fix this")
                (should (equal ensured '("registry-model" . registry-backend)))
                (should (equal applied "registry-model"))))
            (setq buffer-file-name nil)
            (kill-buffer)))
      (when (buffer-live-p source)
        (with-current-buffer source
          (setq buffer-file-name nil))
        (kill-buffer source)))))

(ert-deftest ogent-edit-quick-target-prefers-region ()
  "Quick edit targets the active region first."
  (with-temp-buffer
    (insert "alpha\nbeta\ngamma\n")
    (goto-char (point-min))
    (push-mark (+ (point-min) 5) t t)
    (activate-mark)
    (let ((target (ogent-edit--quick-target)))
      (should (eq (plist-get target :scope) 'region))
      (should (= (plist-get target :start) (point-min)))
      (should (= (plist-get target :end) (+ (point-min) 5))))))

(ert-deftest ogent-edit-quick-target-uses-defun-at-point ()
  "Quick edit targets the current defun when no region is active."
  (with-temp-buffer
    (emacs-lisp-mode)
    (insert "(defun first ()\n  nil)\n\n(defun second ()\n  t)\n")
    (goto-char (point-min))
    (search-forward "nil")
    (let ((target (ogent-edit--quick-target)))
      (should (eq (plist-get target :scope) 'defun))
      (should (string-match-p
               "defun first"
               (buffer-substring-no-properties
                (plist-get target :start)
                (plist-get target :end))))
      (should-not (string-match-p
                   "defun second"
                   (buffer-substring-no-properties
                    (plist-get target :start)
                    (plist-get target :end)))))))

(ert-deftest ogent-edit-quick-target-falls-back-to-line ()
  "Quick edit targets the current line when no defun is available."
  (with-temp-buffer
    (insert "alpha\nbeta\ngamma\n")
    (goto-char (point-min))
    (forward-line 1)
    (cl-letf (((symbol-function 'mark-defun)
               (lambda (&rest _args)
                 (user-error "No defun"))))
      (let ((target (ogent-edit--quick-target)))
        (should (eq (plist-get target :scope) 'line))
        (should (string= "beta"
                         (buffer-substring-no-properties
                          (plist-get target :start)
                          (plist-get target :end))))))))

(ert-deftest ogent-edit-quick-edit-sends-focused-target ()
  "ogent-quick-edit sends only the selected quick edit target."
  (let ((source (generate-new-buffer "ogent-edit-quick")))
    (unwind-protect
        (progn
          (with-current-buffer source
            (insert "(defun first ()\n  nil)\n\n(defun second ()\n  t)\n")
            (setq buffer-file-name "/nonexistent/ogent-edit-quick.el")
            (emacs-lisp-mode)
            (goto-char (point-min))
            (search-forward "nil")
            (ogent-test-with-mock-gptel
              (ogent-quick-edit "Return t")
              (let* ((captured (ogent-test-last-request))
                     (prompt (plist-get captured :prompt)))
                (should captured)
                (should (string-match-p "Return t" prompt))
                (should (string-match-p "defun first" prompt))
                (should-not (string-match-p "defun second" prompt))))
            (setq buffer-file-name nil)
            (kill-buffer)))
      (when (buffer-live-p source)
        (with-current-buffer source
          (setq buffer-file-name nil))
        (kill-buffer source)))))

(ert-deftest ogent-edit-quick-edit-access-error-offers-provider-login ()
  "Quick edit access failures offer a different provider login."
  (let ((source (generate-new-buffer "ogent-edit-quick-access")))
    (unwind-protect
        (progn
          (with-current-buffer source
            (insert "(defun first () nil)")
            (setq buffer-file-name "/nonexistent/ogent-edit-quick-access.el")
            (emacs-lisp-mode)
            (let ((gptel-model "gpt-4o-mini")
                  (gptel-backend 'gptel-openai)
                  ;; Single-provider registry: no failover candidate, so
                  ;; the auth failure reaches the login-offer tail.
                  (ogent-model-registry
                   '((:id "gpt-4o-mini" :backend gptel-openai :stream? t)))
                  (ogent-model-roles '((edit . "gpt-4o-mini")))
                  (ogent-default-model "gpt-4o-mini")
                  (ogent-prompt-provider-login-on-access-error t)
                  (ogent-provider--login-prompt-active nil)
                  (noninteractive nil)
                  (captured-backend :unset)
                  (captured-prompt nil))
              (cl-letf (((symbol-function 'gptel-request)
                         (lambda (_prompt &rest args)
                           (when-let ((callback (plist-get args :callback)))
                             (funcall callback nil
                                      '(:error "Your credits are exhausted")))
                           'mock-request))
                        ((symbol-function 'run-at-time)
                         (lambda (_secs _repeat function &rest args)
                           (when (eq function 'ogent-provider-offer-login)
                             (apply function args))
                           (timer-create)))
                        ((symbol-function 'y-or-n-p)
                         (lambda (prompt)
                           (setq captured-prompt prompt)
                           t))
                        ((symbol-function
                          'ogent-onboard-login-different-provider)
                         (lambda (backend)
                           (setq captured-backend backend))))
                (ogent-quick-edit "Return t")
                (should (eq captured-backend 'gptel-openai))
                (should (string-match-p "credits" captured-prompt))))
            (setq buffer-file-name nil)
            (kill-buffer)))
      (when (buffer-live-p source)
        (with-current-buffer source
          (setq buffer-file-name nil))
        (kill-buffer source)))))

(ert-deftest ogent-edit-callback-non-access-error-skips-provider-login ()
  "Quick edit transient failures do not offer provider login."
  (let ((ogent-edit--streaming-response "partial")
        (ogent-edit--pending-request
         '(:model "gpt-4o-mini" :backend gptel-openai))
        (ogent-prompt-provider-login-on-access-error t)
        (noninteractive nil)
        (scheduled nil))
    (cl-letf (((symbol-function 'run-at-time)
               (lambda (_secs _repeat function &rest args)
                 (when (eq function 'ogent-provider-offer-login)
                   (setq scheduled (list function args)))
                 (timer-create))))
      (let ((callback (ogent-edit--make-callback)))
        (funcall callback nil '(:error "Connection timed out"))
        (should-not scheduled)
        (should (string= ogent-edit--streaming-response ""))))))

(ert-deftest ogent-edit-callback-processes-only-complete-responses ()
  "Keep edits intact across reasoning payloads and discard aborted edits."
  (let ((ogent-edit--streaming-response "")
        (processed nil))
    (cl-letf (((symbol-function 'ogent-edit--process-response)
               (lambda (text) (push text processed))))
      (let ((callback (ogent-edit--make-callback))
            (info '(:status "HTTP/2 200")))
        (dolist (payload '("first " (reasoning . "thinking") "second" t))
          (funcall callback payload info))
        (should (equal processed '("first second")))
        (funcall callback "partial" info)
        (funcall callback 'abort info)
        (should (equal processed '("first second")))
        (should (equal ogent-edit--streaming-response ""))))))

(ert-deftest ogent-edit-request-signal-access-error-offers-provider-login ()
  "Synchronous edit request access failures offer provider login."
  (let ((source (generate-new-buffer "ogent-edit-signal-access")))
    (unwind-protect
        (progn
          (with-current-buffer source
            (insert "(defun first () nil)")
            (setq buffer-file-name "/nonexistent/ogent-edit-signal-access.el")
            (emacs-lisp-mode)
            (let ((gptel-model "gpt-4o-mini")
                  (gptel-backend 'gptel-openai)
                  ;; Single-provider registry: no failover candidate, so
                  ;; the auth failure reaches the login-offer tail.
                  (ogent-model-registry
                   '((:id "gpt-4o-mini" :backend gptel-openai :stream? t)))
                  (ogent-model-roles '((edit . "gpt-4o-mini")))
                  (ogent-default-model "gpt-4o-mini")
                  (ogent-prompt-provider-login-on-access-error t)
                  (ogent-provider--login-prompt-active nil)
                  (noninteractive nil)
                  (captured-backend :unset))
              (cl-letf (((symbol-function 'gptel-request)
                         (lambda (&rest _)
                           (error "Payment required: add credits")))
                        ((symbol-function 'run-at-time)
                         (lambda (_secs _repeat function &rest args)
                           (when (eq function 'ogent-provider-offer-login)
                             (apply function args))
                           (timer-create)))
                        ((symbol-function 'y-or-n-p)
                         (lambda (_prompt) t))
                        ((symbol-function
                          'ogent-onboard-login-different-provider)
                         (lambda (backend)
                           (setq captured-backend backend))))
                (ogent-request-edit "Return t")
                (should (eq captured-backend 'gptel-openai))))
            (setq buffer-file-name nil)
            (kill-buffer)))
      (when (buffer-live-p source)
        (with-current-buffer source
          (setq buffer-file-name nil))
        (kill-buffer source)))))

(ert-deftest ogent-edit-error-builds-fallback-context ()
  "Edit failures hand `ogent-provider-handle-error' a full context."
  (let ((ogent-edit--streaming-response "partial")
        (ogent-edit--pending-request
         '(:model "gpt-4o-mini" :backend gptel-openai
                  :prompt "Return t" :attempt 1 :tried ("other-model")))
        (captured nil))
    (cl-letf (((symbol-function 'ogent-provider-handle-error)
               (lambda (context) (setq captured context) 'retry)))
      (funcall (ogent-edit--make-callback) nil '(:error "429 slow down")))
    (should captured)
    (should (equal (plist-get captured :model) "gpt-4o-mini"))
    (should (eq (plist-get captured :backend) 'gptel-openai))
    (should (equal (plist-get captured :error) "429 slow down"))
    (should (functionp (plist-get captured :dispatch)))
    (should (= (plist-get captured :attempt) 1))
    (should (equal (plist-get captured :tried) '("other-model")))))

(ert-deftest ogent-edit-fallback-dispatch-reissues-with-substitute-model ()
  "The edit fallback dispatch re-sends the edit against the new model."
  (with-temp-buffer
    (emacs-lisp-mode)
    (insert "(defun first () nil)")
    (setq buffer-file-name "/ogent-tests/fake.el")
    (unwind-protect
        (let ((ogent-model-registry
               '((:id "gpt-4o-mini" :backend gptel-openai :stream? t)
                 (:id "claude-fable-5" :backend gptel-anthropic :stream? t)))
              (ogent-edit--pending-request nil)
              (ogent-edit--streaming-response "")
              (ogent-edit-log-to-companion nil)
              (ogent-edit-use-structured-output nil)
              (sent-model nil)
              (request (list :source-buffer (current-buffer)
                             :region-start nil :region-end nil
                             :model "gpt-4o-mini" :backend 'gptel-openai
                             :prompt "Return t" :full-prompt "Return t in first"
                             :system ogent-edit-system-prompt :structured nil)))
          (cl-letf (((symbol-function 'gptel-request)
                     (lambda (_prompt &rest _args)
                       (setq sent-model gptel-model)
                       'mock-request))
                    ((symbol-function 'ogent-gptel-resolve-backend)
                     (lambda (_model) 'stub-backend)))
            (funcall (ogent-edit--fallback-dispatch request)
                     "claude-fable-5"
                     '(:attempt 0 :tried ("gpt-4o-mini"))))
          (should (equal sent-model "claude-fable-5"))
          ;; Accumulated fallback state is threaded into the fresh
          ;; pending request so another failure re-enters
          ;; `ogent-provider-handle-error' with it.
          (should (equal (plist-get ogent-edit--pending-request :model)
                         "claude-fable-5"))
          (should (= (plist-get ogent-edit--pending-request :attempt) 0))
          (should (equal (plist-get ogent-edit--pending-request :tried)
                         '("gpt-4o-mini"))))
      (set-buffer-modified-p nil))))

(ert-deftest ogent-edit-fallback-freezes-source-and-system ()
  "Retry the original payload after the selected text moves or disappears."
  (with-temp-buffer
    (insert "before TARGET after")
    (setq-local buffer-file-name "/ogent-tests/frozen.el")
    (let ((ogent-edit--pending-request nil)
          (ogent-edit--streaming-response "")
          (ogent-edit-log-to-companion nil)
          (ogent-edit-use-structured-output nil)
          sent)
      (cl-letf (((symbol-function 'ogent-edit--ensure-gptel) #'ignore)
                ((symbol-function 'ogent-edit--request-model)
                 (lambda () '(:id "first")))
                ((symbol-function 'ogent-models-ensure)
                 (lambda (id) (list :id id)))
                ((symbol-function 'ogent-gptel-resolve-backend)
                 (lambda (_model) 'stub-backend))
                ((symbol-function 'ogent-models-apply-gptel-props) #'ignore)
                ((symbol-function 'ogent-gptel-request)
                 (lambda (prompt &rest args)
                   (push (list prompt (plist-get args :system)) sent))))
        (ogent-request-edit "Fix this" 8 14)
        (let ((original (car sent)))
          (should (string-match-p "TARGET" (car original)))
          (should (equal (cadr original) ogent-edit-system-prompt))
          (goto-char (point-min))
          (insert "private text ")
          (let ((ogent-edit-use-structured-output t))
            (cl-letf (((symbol-function 'ogent-edit--backend-schema-support-p)
                       #'always))
              (funcall (ogent-edit--fallback-dispatch ogent-edit--pending-request)
                       "first" '(:attempt 1))
              (erase-buffer)
              (funcall (ogent-edit--fallback-dispatch ogent-edit--pending-request)
                       "second" '(:attempt 0 :tried ("first")))))
          (should (equal sent (list original original original)))
          (should (equal (plist-get ogent-edit--pending-request :model) "second")))))))

(ert-deftest ogent-edit-transient-error-retries-then-succeeds ()
  "A transient edit failure retries headlessly and completes silently."
  (with-temp-buffer
    (emacs-lisp-mode)
    (insert "(defun first () nil)")
    (setq buffer-file-name "/ogent-tests/fake.el")
    (unwind-protect
        (let ((ogent-model-registry
               '((:id "gpt-4o-mini" :backend gptel-openai :stream? t)))
              (ogent-model-roles '((edit . "gpt-4o-mini")))
              (ogent-default-model "gpt-4o-mini")
              (ogent-edit--pending-request nil)
              (ogent-edit--streaming-response "")
              (ogent-edit-log-to-companion nil)
              (ogent-edit-use-structured-output nil)
              (ogent-provider-max-retries 2)
              (gptel-use-tools t)
              (gptel-tools '(ambient))
              (tool-settings nil)
              (calls 0)
              (processed nil)
              (login-offered nil))
          (cl-letf (((symbol-function 'gptel-request)
                     (lambda (_prompt &rest args)
                       (setq calls (1+ calls))
                       (push (list gptel-use-tools gptel-tools) tool-settings)
                       (let ((callback (plist-get args :callback)))
                         (if (= calls 1)
                             (funcall callback nil
                                      '(:error "rate limit exceeded"))
                           (funcall callback "REPLACEMENT" nil)))
                       'mock-request))
                    ((symbol-function 'ogent-gptel-resolve-backend)
                     (lambda (_model) 'stub-backend))
                    ((symbol-function 'ogent-edit--process-response)
                     (lambda (response) (setq processed response)))
                    ;; Run scheduled fallback dispatches immediately;
                    ;; record any login offer instead of prompting.
                    ((symbol-function 'run-at-time)
                     (lambda (_secs _repeat function &rest args)
                       (if (eq function 'ogent-provider--dispatch)
                           (apply function args)
                         (setq login-offered t))
                       (timer-create))))
            (ogent-request-edit "Return t"))
          (should (= calls 2))
          (should (equal tool-settings '((nil nil) (nil nil))))
          (should (equal processed "REPLACEMENT"))
          (should-not login-offered))
      (set-buffer-modified-p nil))))

(ert-deftest ogent-edit-ai-speed-target-chases-ranked-diagnostic ()
  "AI speed target follows the top buffer diagnostic when point is clean."
  (with-temp-buffer
    (emacs-lisp-mode)
    (insert "(defun first ()\n  t)\n\n(defun second ()\n  missing)\n")
    (goto-char (point-min))
    (search-forward "first")
    (let ((diagnostic-start (save-excursion
                              (goto-char (point-min))
                              (search-forward "missing")
                              (match-beginning 0)))
          (diagnostic-end (save-excursion
                            (goto-char (point-min))
                            (search-forward "missing")
                            (match-end 0))))
      (let* ((diagnostic (list :source 'flymake
                               :severity :error
                               :message "Void variable missing"
                               :start diagnostic-start
                               :end diagnostic-end))
             (target (ogent-edit--ai-speed-target (list diagnostic)))
             (target-text (buffer-substring-no-properties
                           (plist-get target :start)
                           (plist-get target :end))))
        (should (eq (plist-get target :scope) 'defun))
        (should (string-match-p "defun second" target-text))
        (should-not (string-match-p "defun first" target-text))))))

(ert-deftest ogent-edit-ai-speed-edit-sends-editor-state ()
  "ogent-ai-speed-edit sends an AI decision prompt with diagnostic signals."
  (let ((source (generate-new-buffer "ogent-edit-speed-state")))
    (unwind-protect
        (progn
          (with-current-buffer source
            (insert "(defun first ()\n  missing)\n\n(defun second ()\n  t)\n")
            (setq buffer-file-name "/nonexistent/ogent-edit-speed-state.el")
            (emacs-lisp-mode)
            (goto-char (point-min))
            (search-forward "missing")
            (let ((diagnostic (flymake-make-diagnostic
                               (current-buffer)
                               (match-beginning 0)
                               (match-end 0)
                               :error
                               "Void variable missing"))
                  (flycheck-current-errors nil))
              (cl-letf (((symbol-function 'flymake-diagnostics)
                         (lambda (&rest _args) (list diagnostic))))
                (ogent-test-with-mock-gptel
                  (ogent-ai-speed-edit)
                  (let* ((captured (ogent-test-last-request))
                         (prompt (plist-get captured :prompt)))
                    (should captured)
                    (should (string-match-p
                             "Drive one AI speed-coding edit" prompt))
                    (should (string-match-p "Editor state:" prompt))
                    (should (string-match-p "Diagnostics in target:" prompt))
                    (should (string-match-p "Void variable missing" prompt))
                    (should (string-match-p "defun first" prompt))
                    (should-not (string-match-p "defun second" prompt))))))
            (setq buffer-file-name nil)
            (kill-buffer)))
      (when (buffer-live-p source)
        (with-current-buffer source
          (setq buffer-file-name nil))
        (kill-buffer source)))))

(ert-deftest ogent-edit-ai-speed-edit-uses-buffer-diagnostic-target ()
  "ogent-ai-speed-edit can target the top diagnostic away from point."
  (let ((source (generate-new-buffer "ogent-edit-speed-target")))
    (unwind-protect
        (progn
          (with-current-buffer source
            (insert "(defun first ()\n  t)\n\n(defun second ()\n  missing)\n")
            (setq buffer-file-name "/nonexistent/ogent-edit-speed-target.el")
            (emacs-lisp-mode)
            (goto-char (point-min))
            (search-forward "first")
            (let ((diagnostic (save-excursion
                                (goto-char (point-min))
                                (search-forward "missing")
                                (flymake-make-diagnostic
                                 (current-buffer)
                                 (match-beginning 0)
                                 (match-end 0)
                                 :error
                                 "Void variable missing")))
                  (flycheck-current-errors nil))
              (cl-letf (((symbol-function 'flymake-diagnostics)
                         (lambda (&rest _args) (list diagnostic))))
                (ogent-test-with-mock-gptel
                  (ogent-ai-speed-edit)
                  (let* ((captured (ogent-test-last-request))
                         (prompt (plist-get captured :prompt)))
                    (should captured)
                    (should (string-match-p "Diagnostics in target:" prompt))
                    (should (string-match-p "Void variable missing" prompt))
                    (should (string-match-p "defun second" prompt))
                    (should-not (string-match-p "defun first" prompt))))))
            (setq buffer-file-name nil)
            (kill-buffer)))
      (when (buffer-live-p source)
        (with-current-buffer source
          (setq buffer-file-name nil))
        (kill-buffer source)))))

(ert-deftest ogent-edit-ai-speed-edit-allows-clean-local-edit ()
  "ogent-ai-speed-edit still works when no diagnostics are present."
  (let ((source (generate-new-buffer "ogent-edit-speed-clean")))
    (unwind-protect
        (progn
          (with-current-buffer source
            (insert "(defun first ()\n  (identity t))\n\n(defun second ()\n  t)\n")
            (setq buffer-file-name "/nonexistent/ogent-edit-speed-clean.el")
            (emacs-lisp-mode)
            (goto-char (point-min))
            (search-forward "identity")
            (let ((flycheck-current-errors nil))
              (cl-letf (((symbol-function 'flymake-diagnostics)
                         (lambda (&rest _args) nil)))
                (ogent-test-with-mock-gptel
                  (ogent-ai-speed-edit nil "Prefer simple local cleanup")
                  (let* ((captured (ogent-test-last-request))
                         (prompt (plist-get captured :prompt)))
                    (should captured)
                    (should (string-match-p "Diagnostics: none reported"
                                            prompt))
                    (should (string-match-p "Prefer simple local cleanup"
                                            prompt))
                    (should (string-match-p "defun first" prompt))
                    (should-not (string-match-p "defun second" prompt))))))
            (setq buffer-file-name nil)
            (kill-buffer)))
      (when (buffer-live-p source)
        (with-current-buffer source
          (setq buffer-file-name nil))
        (kill-buffer source)))))

(ert-deftest ogent-edit-diagnostics-at-point-normalizes-flymake ()
  "Flymake diagnostics are normalized into promptable plists."
  (with-temp-buffer
    (insert "(defun sample ()\n  missing)\n")
    (let ((diagnostic (flymake-make-diagnostic
                       (current-buffer) 20 27 :error "Void variable missing")))
      (goto-char 22)
      (cl-letf (((symbol-function 'flymake-diagnostics)
                 (lambda (&rest _args) (list diagnostic))))
        (let ((normalized (car (ogent-edit--diagnostics-at-point))))
          (should (eq (plist-get normalized :source) 'flymake))
          (should (eq (plist-get normalized :severity) :error))
          (should (string= (plist-get normalized :message)
                           "Void variable missing"))
          (should (= (plist-get normalized :line) 2)))))))

(ert-deftest ogent-edit-fix-diagnostic-sends-flymake-context ()
  "ogent-fix-diagnostic sends a focused repair prompt for Flymake."
  (let ((source (generate-new-buffer "ogent-edit-fix-flymake")))
    (unwind-protect
        (progn
          (with-current-buffer source
            (insert "(defun first ()\n  missing)\n\n(defun second ()\n  t)\n")
            (setq buffer-file-name "/nonexistent/ogent-edit-fix-flymake.el")
            (emacs-lisp-mode)
            (goto-char (point-min))
            (search-forward "missing")
            (let ((diagnostic (flymake-make-diagnostic
                               (current-buffer)
                               (match-beginning 0)
                               (match-end 0)
                               :error
                               "Void variable missing")))
              (cl-letf (((symbol-function 'flymake-diagnostics)
                         (lambda (&rest _args) (list diagnostic))))
                (ogent-test-with-mock-gptel
                  (ogent-fix-diagnostic)
                  (let* ((captured (ogent-test-last-request))
                         (prompt (plist-get captured :prompt)))
                    (should captured)
                    (should (string-match-p "Fix this editor diagnostic" prompt))
                    (should (string-match-p "Void variable missing" prompt))
                    (should (string-match-p "defun first" prompt))
                    (should-not (string-match-p "defun second" prompt))))))
            (setq buffer-file-name nil)
            (kill-buffer)))
      (when (buffer-live-p source)
        (with-current-buffer source
          (setq buffer-file-name nil))
        (kill-buffer source)))))

(ert-deftest ogent-edit-fix-diagnostic-uses-flycheck-fallback ()
  "ogent-fix-diagnostic uses Flycheck errors when Flymake has none."
  (let ((source (generate-new-buffer "ogent-edit-fix-flycheck"))
        (error '(:line 2 :column 3 :level error
                       :message "Reference to free variable missing"
                       :id "free-var")))
    (unwind-protect
        (progn
          (with-current-buffer source
            (insert "(defun first ()\n  missing)\n\n(defun second ()\n  t)\n")
            (setq buffer-file-name "/nonexistent/ogent-edit-fix-flycheck.el")
            (emacs-lisp-mode)
            (goto-char (point-min))
            (search-forward "missing")
            (cl-letf (((symbol-function 'flymake-diagnostics)
                       (lambda (&rest _args) nil))
                      ((symbol-function 'flycheck-overlay-errors-at)
                       (lambda (_pos) (list error)))
                      ((symbol-function 'flycheck-error-filename)
                       (lambda (_err) (buffer-file-name)))
                      ((symbol-function 'flycheck-error-line)
                       (lambda (err) (plist-get err :line)))
                      ((symbol-function 'flycheck-error-column)
                       (lambda (err) (plist-get err :column)))
                      ((symbol-function 'flycheck-error-level)
                       (lambda (err) (plist-get err :level)))
                      ((symbol-function 'flycheck-error-message)
                       (lambda (err) (plist-get err :message)))
                      ((symbol-function 'flycheck-error-id)
                       (lambda (err) (plist-get err :id))))
              (ogent-test-with-mock-gptel
                (ogent-fix-diagnostic)
                (let* ((captured (ogent-test-last-request))
                       (prompt (plist-get captured :prompt)))
                  (should captured)
                  (should (string-match-p "flycheck" prompt))
                  (should (string-match-p "free-var" prompt))
                  (should (string-match-p "Reference to free variable missing"
                                          prompt)))))
            (setq buffer-file-name nil)
            (kill-buffer)))
      (when (buffer-live-p source)
        (with-current-buffer source
          (setq buffer-file-name nil))
        (kill-buffer source)))))

(ert-deftest ogent-edit-fix-diagnostic-errors-without-diagnostic ()
  "ogent-fix-diagnostic reports when no diagnostic is available."
  (with-temp-buffer
    (cl-letf (((symbol-function 'flymake-diagnostics)
               (lambda (&rest _args) nil))
              ((symbol-function 'flycheck-overlay-errors-at)
               (lambda (_pos) nil)))
      (should-error (ogent-fix-diagnostic) :type 'user-error))))

(ert-deftest ogent-edit-buffer-diagnostics-dedupes-sources ()
  "Buffer diagnostics collapse equivalent Flymake and Flycheck entries."
  (let ((source (generate-new-buffer "ogent-edit-dedupe"))
        (flycheck-current-errors nil))
    (unwind-protect
        (progn
          (with-current-buffer source
            (insert "(defun sample ()\n  missing)\n")
            (setq buffer-file-name "/nonexistent/ogent-edit-dedupe.el")
            (emacs-lisp-mode)
            (goto-char (point-min))
            (search-forward "missing")
            (let* ((start (match-beginning 0))
                   (end (match-end 0))
                   (flymake-diagnostic
                    (flymake-make-diagnostic
                     (current-buffer) start end :error "Void variable missing"))
                   (flycheck-error
                    (list :line 2 :column 3 :level 'error
                          :message "Void variable missing"
                          :file (buffer-file-name))))
              (setq flycheck-current-errors (list flycheck-error))
              (cl-letf (((symbol-function 'flymake-diagnostics)
                         (lambda (&rest _args) (list flymake-diagnostic)))
                        ((symbol-function 'flycheck-error-filename)
                         (lambda (err) (plist-get err :file)))
                        ((symbol-function 'flycheck-error-line)
                         (lambda (err) (plist-get err :line)))
                        ((symbol-function 'flycheck-error-column)
                         (lambda (err) (plist-get err :column)))
                        ((symbol-function 'flycheck-error-level)
                         (lambda (err) (plist-get err :level)))
                        ((symbol-function 'flycheck-error-message)
                         (lambda (err) (plist-get err :message)))
                        ((symbol-function 'flycheck-error-id)
                         (lambda (_err) nil)))
                (should (= 1 (length (ogent-edit--diagnostics-in-buffer))))))
            (setq buffer-file-name nil)
            (kill-buffer)))
      (when (buffer-live-p source)
        (with-current-buffer source
          (setq buffer-file-name nil))
        (kill-buffer source)))))

(ert-deftest ogent-edit-fix-buffer-diagnostics-sends-ranked-list ()
  "ogent-fix-buffer-diagnostics sends a full-buffer repair prompt."
  (let ((source (generate-new-buffer "ogent-edit-ranked")))
    (unwind-protect
        (progn
          (with-current-buffer source
            (insert "(defun first ()\n  missing)\n\n(defun second ()\n  other)\n")
            (setq buffer-file-name "/nonexistent/ogent-edit-ranked.el")
            (emacs-lisp-mode)
            (goto-char (point-min))
            (search-forward "missing")
            (let ((first-diagnostic
                   (flymake-make-diagnostic
                    (current-buffer)
                    (match-beginning 0)
                    (match-end 0)
                    :error
                    "Void variable missing")))
              (search-forward "other")
              (let ((second-diagnostic
                     (flymake-make-diagnostic
                      (current-buffer)
                      (match-beginning 0)
                      (match-end 0)
                      :warning
                      "Unused symbol other")))
                (cl-letf (((symbol-function 'flymake-diagnostics)
                           (lambda (&rest _args)
                             (list second-diagnostic first-diagnostic))))
                  (ogent-test-with-mock-gptel
                    (ogent-fix-buffer-diagnostics)
                    (let* ((captured (ogent-test-last-request))
                           (prompt (plist-get captured :prompt)))
                      (should captured)
                      (should (string-match-p
                               "Fix these editor diagnostics" prompt))
                      (should (string-match-p "1\\..*Void variable missing"
                                              prompt))
                      (should (string-match-p "2\\..*Unused symbol other"
                                              prompt))
                      (should (string-match-p "defun first" prompt))
                      (should (string-match-p "defun second" prompt)))))))
            (setq buffer-file-name nil)
            (kill-buffer)))
      (when (buffer-live-p source)
        (with-current-buffer source
          (setq buffer-file-name nil))
        (kill-buffer source)))))

(ert-deftest ogent-edit-fix-buffer-diagnostics-errors-without-diagnostics ()
  "ogent-fix-buffer-diagnostics reports when the buffer has no diagnostics."
  (with-temp-buffer
    (let ((flycheck-current-errors nil))
      (cl-letf (((symbol-function 'flymake-diagnostics)
                 (lambda (&rest _args) nil)))
        (should-error (ogent-fix-buffer-diagnostics) :type 'user-error)))))

;;; Coverage Expansion Tests for ogent-edit.el

(ert-deftest ogent-edit-concurrent-requests-keep-separate-responses ()
  "Apply interleaved responses only to their respective source buffers."
  (let ((root (ogent-test--provision-store-directory 'edit))
        (ogent-edit-auto-apply t)
        (ogent-edit-log-to-companion nil)
        (ogent-edit-use-structured-output nil)
        (ogent-edit--pending-request nil)
        (ogent-edit--streaming-response "")
        (prefix "<<<<<<< SEARCH\nsame\n=======\n")
        callbacks)
    (cl-letf (((symbol-function 'ogent-edit--ensure-gptel) #'ignore)
              ((symbol-function 'ogent-edit--request-model)
               (lambda () '(:id "test-model" :backend test)))
              ((symbol-function 'ogent-gptel-resolve-backend) (lambda (_) 'test))
              ((symbol-function 'ogent-gptel-request)
               (lambda (_prompt &rest args) (push (plist-get args :callback) callbacks)))
              ((symbol-function 'ogent-edit--record-analytics-completion) #'ignore)
              ((symbol-function 'pop-to-buffer) #'ignore))
      (with-temp-buffer
        (insert "same")
        (setq-local buffer-file-name (expand-file-name "first.txt" root))
        (ogent-request-edit "First")
        (let ((first (car callbacks)))
          (funcall first (concat prefix "one") '(:status "streaming"))
          (with-temp-buffer
            (insert "same")
            (setq-local buffer-file-name (expand-file-name "second.txt" root))
            (ogent-request-edit "Second")
            (let ((second (car callbacks)))
              (funcall second (concat prefix "two") '(:status "streaming"))
              (funcall first "\n>>>>>>> REPLACE" '(:done t))
              (should (equal (buffer-string) "same"))
              (funcall second "\n>>>>>>> REPLACE" '(:done t))
              (should (equal (buffer-string) "two"))))
          (should (equal (buffer-string) "one")))))))

(ert-deftest ogent-edit-late-error-retries-original-request ()
  "Keep the failed request's source, prompt and recovery counters."
  (with-temp-buffer
    (let* ((source (current-buffer))
           (request (list :source-buffer source :prompt "First" :model "first"
                          :full-prompt "First wrapped" :system "First system"
                          :backend 'test :attempt 1 :tried '("previous")))
           (callback (ogent-edit--request-callback request))
           (ogent-edit--pending-request '(:model "second" :prompt "Second"))
           context retry)
      (cl-letf (((symbol-function 'ogent-provider-handle-error)
                 (lambda (info) (setq context info)))
                ((symbol-function 'ogent-models-ensure)
                 (lambda (id) (list :id id)))
                ((symbol-function 'ogent-edit--send-request)
                 (lambda (payload model &optional recovery)
                   (setq retry (list (current-buffer) payload model recovery)))))
        (with-temp-buffer
          (funcall callback nil '(:error "rate limit"))
          (should (equal (plist-get context :model) "first"))
          (should (equal (plist-get context :attempt) 1))
          (should (equal (plist-get context :tried) '("previous")))
          (funcall (plist-get context :dispatch) "next" '(:attempt 2 :tried ("first")))
          (should (equal retry (list source request '(:id "next")
                                     '(:attempt 2 :tried ("first")))))
          (should (equal (plist-get ogent-edit--pending-request :model) "second")))))))

(ert-deftest ogent-edit-make-callback-accumulates-streaming ()
  "The streaming callback accumulates text during streaming."
  (let ((ogent-edit--streaming-response "")
        (ogent-edit--pending-request nil))
    (let ((callback (ogent-edit--make-callback)))
      ;; Simulate streaming chunks -- info is non-nil to indicate "not done yet"
      ;; Using (:status "streaming") to indicate an in-progress state
      (funcall callback "chunk1" '(:status "streaming"))
      (should (string= ogent-edit--streaming-response "chunk1"))
      (funcall callback "chunk2" '(:status "streaming"))
      (should (string= ogent-edit--streaming-response "chunk1chunk2")))))

(ert-deftest ogent-edit-make-callback-handles-error ()
  "The streaming callback handles error info."
  (let ((ogent-edit--streaming-response "partial")
        (ogent-edit--pending-request nil))
    (let ((callback (ogent-edit--make-callback)))
      (funcall callback nil '(:error "Request failed"))
      ;; Response should be reset on error
      (should (string= ogent-edit--streaming-response "")))))

(ert-deftest ogent-edit-make-callback-processes-on-done ()
  "The streaming callback processes response on :done."
  (let ((ogent-edit--streaming-response "")
        (ogent-edit--pending-request
         (list :source-buffer (current-buffer)))
        (processed nil))
    (cl-letf (((symbol-function 'ogent-edit--process-response)
               (lambda (response)
                 (setq processed response))))
      (let ((callback (ogent-edit--make-callback)))
        ;; Accumulate some text first
        (funcall callback "some response" nil)
        ;; Then signal done
        (funcall callback nil '(:done t))
        (should (string= processed "some response"))
        ;; Streaming response should be reset
        (should (string= ogent-edit--streaming-response ""))))))

(ert-deftest ogent-edit-make-callback-handles-processing-error ()
  "The callback catches errors in ogent-edit--process-response."
  (let ((ogent-edit--streaming-response "")
        (ogent-edit--pending-request
         (list :source-buffer (current-buffer))))
    (cl-letf (((symbol-function 'ogent-edit--process-response)
               (lambda (_response)
                 (error "Processing exploded"))))
      (let ((callback (ogent-edit--make-callback)))
        (funcall callback "response text" nil)
        ;; Should not signal -- error is caught
        (funcall callback nil '(:done t))
        ;; Response should be reset even after error
        (should (string= ogent-edit--streaming-response ""))))))

(ert-deftest ogent-edit-auto-apply-edit-success ()
  "Auto-apply replaces text in buffer and marks accepted."
  (let ((source-buffer (get-buffer-create "*test-auto-apply*")))
    (unwind-protect
        (progn
          (with-current-buffer source-buffer
            (insert "old code here"))
          (let ((edit (make-ogent-edit
                       :id "aa-001"
                       :old-text "old code here"
                       :new-text "new code here"
                       :source-buffer source-buffer
                       :status 'pending
                       :timestamp (current-time))))
            (ogent-edit-validate edit)
            (should (ogent-edit-auto-apply-edit edit))
            (should (eq (ogent-edit-status edit) 'accepted))
            (with-current-buffer source-buffer
              (should (string= (buffer-string) "new code here")))))
      (kill-buffer source-buffer))))

(ert-deftest ogent-edit-auto-apply-edit-not-pending ()
  "Auto-apply returns nil for non-pending edits."
  (let ((edit (make-ogent-edit
               :id "aa-002"
               :old-text "old"
               :new-text "new"
               :source-buffer (current-buffer)
               :start-pos 1
               :end-pos 4
               :status 'accepted
               :timestamp (current-time))))
    (should-not (ogent-edit-auto-apply-edit edit))))

(ert-deftest ogent-edit-auto-apply-edit-invalid ()
  "Auto-apply returns nil for invalid edits (no positions)."
  (let ((edit (make-ogent-edit
               :id "aa-003"
               :old-text "old"
               :new-text "new"
               :source-buffer (current-buffer)
               :status 'pending
               :timestamp (current-time))))
    ;; No start-pos/end-pos -- not valid
    (should-not (ogent-edit-auto-apply-edit edit))))

(ert-deftest ogent-edit-auto-apply-all-multiple ()
  "Auto-apply-all applies multiple edits in correct order."
  (let ((source-buffer (get-buffer-create "*test-auto-apply-all*")))
    (unwind-protect
        (progn
          (with-current-buffer source-buffer
            (insert "AAA\nBBB\nCCC"))
          (let ((edit1 (make-ogent-edit
                        :id "aal-001"
                        :old-text "AAA"
                        :new-text "111"
                        :source-buffer source-buffer
                        :status 'pending
                        :timestamp (current-time)))
                (edit2 (make-ogent-edit
                        :id "aal-002"
                        :old-text "CCC"
                        :new-text "333"
                        :source-buffer source-buffer
                        :status 'pending
                        :timestamp (current-time))))
            (ogent-edit-validate edit1)
            (ogent-edit-validate edit2)
            (let ((count (ogent-edit-auto-apply-all (list edit1 edit2))))
              (should (= count 2))
              (with-current-buffer source-buffer
                (should (string= (buffer-string) "111\nBBB\n333"))))))
      (kill-buffer source-buffer))))

(ert-deftest ogent-edit-auto-apply-all-refuses-overlap ()
  "Refuse overlapping replacements before either can consume unrelated text."
  (with-temp-buffer
    (insert "abcdef!")
    (let* ((source (current-buffer))
           (edits (list (make-ogent-edit :source-buffer source :status 'pending
                                         :old-text "abcd" :new-text "X")
                        (make-ogent-edit :source-buffer source :status 'pending
                                         :old-text "cdef" :new-text "Y"))))
      (ogent-edit-validate-all edits)
      (should-error (ogent-edit-auto-apply-all edits) :type 'user-error)
      (should (equal (buffer-string) "abcdef!"))
      (should (cl-every #'ogent-edit-pending-p edits)))))

(ert-deftest ogent-edit-auto-apply-all-refuses-shared-character ()
  "Reject a one-character overlap before making any source change."
  (with-temp-buffer
    (insert "abcdef")
    (let ((edits (list (make-ogent-edit :source-buffer (current-buffer)
                                        :status 'pending :old-text "bcd" :new-text "X")
                       (make-ogent-edit :source-buffer (current-buffer)
                                        :status 'pending :old-text "de" :new-text "Y")))
          (tick (buffer-chars-modified-tick)))
      (ogent-edit-validate-all edits)
      (should-error (ogent-edit-auto-apply-all edits) :type 'user-error)
      (should (= tick (buffer-chars-modified-tick)))
      (should (equal (buffer-string) "abcdef"))
      (should (cl-every #'ogent-edit-pending-p edits)))))

(ert-deftest ogent-edit-auto-apply-all-reanchors-bottom-up ()
  "Re-anchor adjacent edits and apply a length-changing pair bottom-up."
  (with-temp-buffer
    (insert "abcdef!")
    (let* ((source (current-buffer))
           (edits (list (make-ogent-edit :source-buffer source :status 'pending
                                         :old-text "abc" :new-text "longer")
                        (make-ogent-edit :source-buffer source :status 'pending
                                         :old-text "def" :new-text "Y"))))
      (ogent-edit-validate-all edits)
      (goto-char (point-min))
      (insert "prefix ")
      (should (= 2 (ogent-edit-auto-apply-all edits)))
      (should (equal (buffer-string) "prefix longerY!")))))

(ert-deftest ogent-edit-auto-apply-all-returns-zero-for-empty ()
  "Auto-apply-all returns 0 for empty list."
  (should (= 0 (ogent-edit-auto-apply-all nil))))

(ert-deftest ogent-edit-process-response-auto-apply ()
  "Process response in auto-apply mode directly applies edits."
  (let ((source-buffer (get-buffer-create "*test-process-auto*"))
        (ogent-edit-auto-apply t)
        (ogent-edit-auto-display nil)
        (ogent-edit-log-to-companion nil))
    (unwind-protect
        (progn
          (with-current-buffer source-buffer
            (insert "(defun foo () nil)"))
          (let ((ogent-edit--pending-request
                 (list :source-buffer source-buffer)))
            (cl-letf (((symbol-function 'pop-to-buffer) #'ignore))
              (let ((edits (ogent-edit--process-response
                            "<<<<<<< SEARCH\n(defun foo () nil)\n=======\n(defun foo () t)\n>>>>>>> REPLACE")))
                (should (= (length edits) 1))
                ;; The edit should be applied
                (with-current-buffer source-buffer
                  (should (string= (buffer-string) "(defun foo () t)")))))))
      (kill-buffer source-buffer))))

(ert-deftest ogent-edit-process-response-no-valid-edits ()
  "Process response with no valid edits shows message."
  (let ((source-buffer (get-buffer-create "*test-process-empty*"))
        (ogent-edit-auto-apply nil)
        (ogent-edit-auto-display t)
        (ogent-edit-log-to-companion nil))
    (unwind-protect
        (progn
          (with-current-buffer source-buffer
            (insert "nothing matches"))
          (let ((ogent-edit--pending-request
                 (list :source-buffer source-buffer)))
            ;; Response with SEARCH text not found in buffer
            (let ((edits (ogent-edit--process-response
                          "<<<<<<< SEARCH\nnonexistent text\n=======\nreplacement\n>>>>>>> REPLACE")))
              ;; Should have 1 edit but it's an error
              (should (= (length edits) 1))
              (should (ogent-edit-error-p (car edits))))))
      (kill-buffer source-buffer))))

(ert-deftest ogent-edit-pending-count-smerge ()
  "Pending count works for smerge display method."
  (let ((ogent-edit-display-method 'smerge))
    ;; Mock ogent-edit-count-pending
    (cl-letf (((symbol-function 'ogent-edit-count-pending)
               (lambda () 3)))
      (should (= (ogent-edit--pending-count) 3)))))

(ert-deftest ogent-edit-pending-count-overlay ()
  "Pending count works for overlay display method."
  (let ((ogent-edit-display-method 'overlay)
        (ogent-edit--overlay-list '(ov1 ov2)))
    (should (= (ogent-edit--pending-count) 2))))

(ert-deftest ogent-edit-dispatch-functions-call-smerge-methods ()
  "Dispatch functions route to smerge methods when display-method is smerge."
  (let ((ogent-edit-display-method 'smerge)
        (called nil))
    ;; Test accept dispatch
    (cl-letf (((symbol-function 'ogent-edit-accept-current)
               (lambda () (setq called 'accept-current))))
      (ogent-edit--accept-current-dispatch)
      (should (eq called 'accept-current)))
    ;; Test reject dispatch
    (cl-letf (((symbol-function 'ogent-edit-reject-current)
               (lambda () (setq called 'reject-current))))
      (ogent-edit--reject-current-dispatch)
      (should (eq called 'reject-current)))
    ;; Test next dispatch
    (cl-letf (((symbol-function 'smerge-next)
               (lambda () (setq called 'smerge-next))))
      (ogent-edit--next-dispatch)
      (should (eq called 'smerge-next)))
    ;; Test prev dispatch
    (cl-letf (((symbol-function 'smerge-prev)
               (lambda () (setq called 'smerge-prev))))
      (ogent-edit--prev-dispatch)
      (should (eq called 'smerge-prev)))
    ;; Test accept all dispatch
    (cl-letf (((symbol-function 'ogent-edit-accept-all)
               (lambda () (setq called 'accept-all))))
      (ogent-edit--accept-all-dispatch)
      (should (eq called 'accept-all)))
    ;; Test reject all dispatch
    (cl-letf (((symbol-function 'ogent-edit-reject-all)
               (lambda () (setq called 'reject-all))))
      (ogent-edit--reject-all-dispatch)
      (should (eq called 'reject-all)))))

(ert-deftest ogent-edit-dispatch-functions-call-overlay-methods ()
  "Dispatch functions route to overlay methods when display-method is overlay."
  (let ((ogent-edit-display-method 'overlay)
        (called nil))
    (cl-letf (((symbol-function 'ogent-edit-overlay-accept)
               (lambda () (setq called 'ov-accept))))
      (ogent-edit--accept-current-dispatch)
      (should (eq called 'ov-accept)))
    (cl-letf (((symbol-function 'ogent-edit-overlay-reject)
               (lambda () (setq called 'ov-reject))))
      (ogent-edit--reject-current-dispatch)
      (should (eq called 'ov-reject)))
    (cl-letf (((symbol-function 'ogent-edit-overlay-next)
               (lambda () (setq called 'ov-next))))
      (ogent-edit--next-dispatch)
      (should (eq called 'ov-next)))
    (cl-letf (((symbol-function 'ogent-edit-overlay-previous)
               (lambda () (setq called 'ov-prev))))
      (ogent-edit--prev-dispatch)
      (should (eq called 'ov-prev)))
    (cl-letf (((symbol-function 'ogent-edit-overlay-accept-all)
               (lambda () (setq called 'ov-accept-all))))
      (ogent-edit--accept-all-dispatch)
      (should (eq called 'ov-accept-all)))
    (cl-letf (((symbol-function 'ogent-edit-overlay-reject-all)
               (lambda () (setq called 'ov-reject-all))))
      (ogent-edit--reject-all-dispatch)
      (should (eq called 'ov-reject-all)))))

(ert-deftest ogent-edit-show-diff-buffer-errors-when-empty ()
  "Show diff buffer errors when no pending edits."
  (let ((ogent-edit--pending-edits nil))
    (should-error (ogent-edit-show-diff-buffer) :type 'user-error)))

(ert-deftest ogent-edit-ensure-gptel-errors-without-gptel ()
  "Ensure gptel signals error when gptel not available."
  (cl-letf (((symbol-function 'require)
             (lambda (feature &optional _filename _noerror)
               (when (eq feature 'gptel) nil))))
    (should-error (ogent-edit--ensure-gptel) :type 'user-error)))

;;; Streaming Edge Case Tests for ogent-edit callback

(ert-deftest ogent-edit-callback-completes-on-final-marker ()
  "Edit callback should trigger processing on :final marker."
  (let ((ogent-edit--streaming-response "")
        (ogent-edit--pending-request
         (list :source-buffer (current-buffer)))
        (processed nil))
    (cl-letf (((symbol-function 'ogent-edit--process-response)
               (lambda (response)
                 (setq processed response))))
      (let ((callback (ogent-edit--make-callback)))
        (funcall callback "response via final" nil)
        (funcall callback nil '(:final t))
        (should (equal processed "response via final"))
        (should (string= ogent-edit--streaming-response ""))))))

(ert-deftest ogent-edit-callback-completes-on-status-success ()
  "Edit callback should trigger processing on :status \"success\"."
  (let ((ogent-edit--streaming-response "")
        (ogent-edit--pending-request
         (list :source-buffer (current-buffer)))
        (processed nil))
    (cl-letf (((symbol-function 'ogent-edit--process-response)
               (lambda (response)
                 (setq processed response))))
      (let ((callback (ogent-edit--make-callback)))
        (funcall callback "status complete" nil)
        (funcall callback nil '(:status "success"))
        (should (equal processed "status complete"))))))

(ert-deftest ogent-edit-callback-non-streaming-single-response ()
  "Edit callback should handle non-streaming mode (text + nil info)."
  (let ((ogent-edit--streaming-response "")
        (ogent-edit--pending-request
         (list :source-buffer (current-buffer)))
        (processed nil))
    (cl-letf (((symbol-function 'ogent-edit--process-response)
               (lambda (response)
                 (setq processed response))))
      (let ((callback (ogent-edit--make-callback)))
        ;; Non-streaming: full response with nil info triggers completion
        (funcall callback "full edit response" nil)
        (should (equal processed "full edit response"))))))

(ert-deftest ogent-edit-callback-empty-response-on-done ()
  "Edit callback should skip processing when response is empty at completion."
  (let ((ogent-edit--streaming-response "")
        (ogent-edit--pending-request
         (list :source-buffer (current-buffer)))
        (processed nil))
    (cl-letf (((symbol-function 'ogent-edit--process-response)
               (lambda (response)
                 (setq processed response))))
      (let ((callback (ogent-edit--make-callback)))
        ;; Done with no accumulated content
        (funcall callback nil '(:done t))
        (should-not processed)))))

(ert-deftest ogent-edit-callback-error-resets-then-fresh-accumulation ()
  "After error resets accumulator, subsequent streaming processes fresh data."
  (let ((ogent-edit--streaming-response "")
        (ogent-edit--pending-request
         (list :source-buffer (current-buffer)))
        (processed nil))
    (cl-letf (((symbol-function 'ogent-edit--process-response)
               (lambda (response)
                 (setq processed response)))
              ;; The transient error schedules a fallback retry; swallow
              ;; the timer so nothing fires after the test.
              ((symbol-function 'run-at-time)
               (lambda (&rest _) (timer-create))))
      (let ((callback (ogent-edit--make-callback)))
        ;; First: partial + error
        (funcall callback "stale" nil)
        (funcall callback nil '(:error "timeout"))
        (should (string= ogent-edit--streaming-response ""))
        ;; Second: fresh data
        (funcall callback "fresh" nil)
        (funcall callback nil '(:done t))
        (should (equal processed "fresh"))))))

(ert-deftest ogent-edit-callback-nil-text-during-streaming ()
  "Edit callback handles nil text chunks without corruption."
  (let ((ogent-edit--streaming-response "")
        (ogent-edit--pending-request
         (list :source-buffer (current-buffer)))
        (processed-list nil))
    (cl-letf (((symbol-function 'ogent-edit--process-response)
               (lambda (response)
                 (push response processed-list))))
      (let ((callback (ogent-edit--make-callback)))
        ;; In non-streaming mode, each (text nil) triggers processing.
        ;; nil text should not trigger processing or corrupt state.
        (funcall callback "part1" nil)
        ;; nil text shouldn't trigger processing
        (funcall callback nil nil)
        (funcall callback "part2" nil)
        ;; Both text chunks triggered processing individually
        (should (member "part1" processed-list))
        (should (member "part2" processed-list))
        ;; nil text did not produce a spurious processing call
        (should (= 2 (length processed-list)))))))

(ert-deftest ogent-edit-callback-multiple-processing-errors ()
  "Edit callback gracefully handles repeated processing errors."
  (let ((ogent-edit--streaming-response "")
        (ogent-edit--pending-request
         (list :source-buffer (current-buffer)))
        (error-count 0))
    (cl-letf (((symbol-function 'ogent-edit--process-response)
               (lambda (_response)
                 (setq error-count (1+ error-count))
                 (error "Parse error #%d" error-count))))
      (let ((callback (ogent-edit--make-callback)))
        ;; First attempt
        (funcall callback "data1" nil)
        (funcall callback nil '(:done t))
        (should (= error-count 1))
        (should (string= ogent-edit--streaming-response ""))
        ;; Second attempt - should also handle gracefully
        (funcall callback "data2" nil)
        (funcall callback nil '(:done t))
        (should (= error-count 2))
        (should (string= ogent-edit--streaming-response ""))))))

;;; Structured Output Tests

(ert-deftest ogent-edit-structured-dispatch-valid-json ()
  "Dispatch uses the structured parser for a valid JSON payload."
  (let ((source-buffer (get-buffer-create "*dispatch-json*")))
    (unwind-protect
        (let ((edits (ogent-edit--parse-response-dispatch
                      "[{\"file\": \"a.el\", \"search\": \"old\", \"replace\": \"new\"}]"
                      source-buffer t)))
          (should (= (length edits) 1))
          (should (string= (ogent-edit-old-text (car edits)) "old"))
          (should (string= (ogent-edit-new-text (car edits)) "new")))
      (kill-buffer source-buffer))))

(ert-deftest ogent-edit-structured-dispatch-falls-back-to-text ()
  "Dispatch falls back to the text parser for a non-JSON response."
  (let ((source-buffer (get-buffer-create "*dispatch-fallback*"))
        (response "Some prose.

<<<<<<< SEARCH
old
=======
new
>>>>>>> REPLACE"))
    (unwind-protect
        (let ((edits (ogent-edit--parse-response-dispatch
                      response source-buffer t)))
          (should (= (length edits) 1))
          (should (string= (ogent-edit-old-text (car edits)) "old"))
          (should (string= (ogent-edit-new-text (car edits)) "new")))
      (kill-buffer source-buffer))))

(ert-deftest ogent-edit-structured-dispatch-disabled-uses-text-parser ()
  "Dispatch ignores JSON payloads when the structured flag is nil."
  (let ((source-buffer (get-buffer-create "*dispatch-disabled*")))
    (unwind-protect
        (should-not (ogent-edit--parse-response-dispatch
                     "[{\"file\": \"a.el\", \"search\": \"old\", \"replace\": \"new\"}]"
                     source-buffer nil))
      (kill-buffer source-buffer))))

(ert-deftest ogent-edit-structured-backend-support-probe ()
  "Backend support probe keys on a working gptel--parse-schema."
  ;; Supported: gptel--parse-schema translates the schema.
  (cl-letf (((symbol-function 'gptel--parse-schema)
             (lambda (_backend schema) schema)))
    (should (ogent-edit--backend-schema-support-p 'fake-backend))
    ;; No backend resolved: unsupported.
    (should-not (ogent-edit--backend-schema-support-p nil)))
  ;; Backend without a gptel--parse-schema method: unsupported.
  (cl-letf (((symbol-function 'gptel--parse-schema)
             (lambda (_backend _schema)
               (error "No applicable method"))))
    (should-not (ogent-edit--backend-schema-support-p 'fake-backend))))

(ert-deftest ogent-edit-structured-schema-copy-is-fresh ()
  "Schema copies are equal to but never share structure with the constant.
Gptel preprocesses schemas destructively, so sharing would corrupt
the constant."
  (let ((copy (ogent-edit--structured-schema-copy)))
    (should (equal copy ogent-edit-structured-schema))
    (should-not (eq copy ogent-edit-structured-schema))
    (should-not (eq (plist-get copy :items)
                    (plist-get ogent-edit-structured-schema :items)))))

(ert-deftest ogent-edit-request-passes-schema-when-supported ()
  "Edit requests pass :schema and the structured system prompt when supported."
  (let ((source (generate-new-buffer "ogent-edit-schema-on")))
    (unwind-protect
        (progn
          (with-current-buffer source
            (insert "(defun foo () nil)")
            (setq buffer-file-name "/nonexistent/ogent-edit-schema-on.el")
            (emacs-lisp-mode)
            (cl-letf (((symbol-function 'gptel--parse-schema)
                       (lambda (_backend schema) schema)))
              (let ((ogent-edit-use-structured-output t))
                (ogent-test-with-mock-gptel
                  (ogent-request-edit "Fix this")
                  (let* ((captured (ogent-test-last-request))
                         (args (plist-get captured :args)))
                    (should (equal (plist-get args :schema)
                                   ogent-edit-structured-schema))
                    (should (string-match-p "JSON"
                                            (plist-get args :system)))
                    (should (plist-get ogent-edit--pending-request
                                       :structured))))))
            (setq buffer-file-name nil)
            (kill-buffer)))
      (when (buffer-live-p source)
        (with-current-buffer source
          (setq buffer-file-name nil))
        (kill-buffer source)))))

(ert-deftest ogent-edit-request-omits-schema-when-unsupported ()
  "Edit requests keep the text path when gptel lacks schema support."
  (let ((source (generate-new-buffer "ogent-edit-schema-off")))
    (unwind-protect
        (progn
          (with-current-buffer source
            (insert "(defun foo () nil)")
            (setq buffer-file-name "/nonexistent/ogent-edit-schema-off.el")
            (emacs-lisp-mode)
            ;; The stubbed test gptel has no gptel--parse-schema, so the
            ;; structured custom alone must not switch paths.
            (let ((ogent-edit-use-structured-output t))
              (ogent-test-with-mock-gptel
                (ogent-request-edit "Fix this")
                (let* ((captured (ogent-test-last-request))
                       (args (plist-get captured :args)))
                  (should-not (plist-member args :schema))
                  (should (string-match-p "SEARCH/REPLACE"
                                          (plist-get args :system)))
                  (should-not (plist-get ogent-edit--pending-request
                                         :structured)))))
            (setq buffer-file-name nil)
            (kill-buffer)))
      (when (buffer-live-p source)
        (with-current-buffer source
          (setq buffer-file-name nil))
        (kill-buffer source)))))

(ert-deftest ogent-edit-request-honors-structured-opt-out ()
  "Edit requests skip the schema path when the custom is disabled."
  (let ((source (generate-new-buffer "ogent-edit-schema-optout")))
    (unwind-protect
        (progn
          (with-current-buffer source
            (insert "(defun foo () nil)")
            (setq buffer-file-name "/nonexistent/ogent-edit-schema-optout.el")
            (emacs-lisp-mode)
            (cl-letf (((symbol-function 'gptel--parse-schema)
                       (lambda (_backend schema) schema)))
              (let ((ogent-edit-use-structured-output nil))
                (ogent-test-with-mock-gptel
                  (ogent-request-edit "Fix this")
                  (let* ((captured (ogent-test-last-request))
                         (args (plist-get captured :args)))
                    (should-not (plist-member args :schema))
                    (should-not (plist-get ogent-edit--pending-request
                                           :structured))))))
            (setq buffer-file-name nil)
            (kill-buffer)))
      (when (buffer-live-p source)
        (with-current-buffer source
          (setq buffer-file-name nil))
        (kill-buffer source)))))

(ert-deftest ogent-edit-process-response-structured-payload ()
  "Process-response converts a structured payload into displayed edits."
  (let ((source-buffer (get-buffer-create "*process-structured*")))
    (unwind-protect
        (with-current-buffer source-buffer
          (insert "(defun foo () 1)\n")
          (let ((ogent-edit--pending-request
                 (list :source-buffer source-buffer :structured t))
                (ogent-edit-log-to-companion nil)
                (ogent-edit-auto-display nil)
                (ogent-edit-auto-apply nil))
            (let ((edits (ogent-edit--process-response
                          "[{\"file\": \"a.el\", \"search\": \"(defun foo () 1)\", \"replace\": \"(defun foo () 2)\"}]")))
              (should (= (length edits) 1))
              (should (eq (ogent-edit-status (car edits)) 'pending))
              (should (= (ogent-edit-start-pos (car edits)) 1)))))
      (kill-buffer source-buffer))))

;;; Structured Output Toggle Tests (bead ogent-jk5.1)

(ert-deftest ogent-edit-toggle-structured-output-flips-custom ()
  "Toggling structured output flips the defcustom in both directions."
  (let ((ogent-edit-use-structured-output t))
    (ogent-edit-toggle-structured-output)
    (should-not ogent-edit-use-structured-output)
    (ogent-edit-toggle-structured-output)
    (should ogent-edit-use-structured-output)))

(ert-deftest ogent-edit-menu-has-structured-output-toggle ()
  "The edit transient exposes the structured-output toggle on \"s\".
Runtime registration is checked shape-agnostically; the key->command
binding is asserted from the source form, independent of the
installed transient's private layout representation."
  (require 'transient)
  (when (fboundp 'transient-get-suffix)
    (should (transient-get-suffix 'ogent-edit-menu "s")))
  (let ((row (ogent-test-transient-row
              'ogent-edit-menu "lisp/ogent-edit.el" "s")))
    (should row)
    (should (eq (cadr row) 'ogent-edit-toggle-structured-output))))

;;; Analytics Completion Stamping Tests (bead ogent-z0k.2)

(ert-deftest ogent-edit-process-response-stamps-completion-id ()
  "Every edit parsed from one response shares the recorded completion id.
One request records one completion; the row id lands both in the
pending-request plist (like :attempt/:tried) and on each parsed edit
struct, which is the linkage `ogent-edit-resolved-hook' consumers
read -- quick edits have no org drawer to stamp."
  (skip-unless (and (fboundp 'sqlite-available-p) (sqlite-available-p)))
  (ogent-test-with-real-store 'analytics
    (let ((source-buffer (get-buffer-create "*test-stamp-completion*")))
      (unwind-protect
          (with-current-buffer source-buffer
            (erase-buffer)
            (insert "(defun one () 1)\n(defun two () 2)\n")
            (let ((ogent-edit--pending-request
                   (list :source-buffer source-buffer
                         :prompt "bump both" :model "stamp-model"))
                  (ogent-edit-log-to-companion nil)
                  (ogent-edit-auto-display nil)
                  (ogent-edit-auto-apply nil))
              (let* ((edits (ogent-edit--process-response
                             (concat "<<<<<<< SEARCH\n(defun one () 1)\n"
                                     "=======\n(defun one () 10)\n"
                                     ">>>>>>> REPLACE\n\n"
                                     "<<<<<<< SEARCH\n(defun two () 2)\n"
                                     "=======\n(defun two () 20)\n"
                                     ">>>>>>> REPLACE")))
                     (stamped (plist-get ogent-edit--pending-request
                                         :completion-id)))
                (should (= (length edits) 2))
                (should (integerp stamped))
                ;; Multi-edit responses map every edit to the SAME id.
                (dolist (edit edits)
                  (should (eql (ogent-edit-completion-id edit) stamped)))
                ;; One request = one completion row, tagged as an edit.
                (should (equal (sqlite-select
                                (ogent-analytics--get-db)
                                "SELECT COUNT(*) FROM completions")
                               '((1))))
                (should (equal (sqlite-select
                                (ogent-analytics--get-db)
                                "SELECT model, prompt_template FROM completions WHERE id = ?"
                                (list stamped))
                               '(("stamp-model" "edit")))))))
        (kill-buffer source-buffer)))))

(ert-deftest ogent-edit-process-response-disabled-analytics-no-stamp ()
  "With analytics disabled nothing is recorded and no id is stamped.
The store guard forces `ogent-analytics-enabled' off under ert, so a
plain `ogent-edit--process-response' call is the disabled path."
  (let ((source-buffer (get-buffer-create "*test-stamp-disabled*")))
    (unwind-protect
        (with-current-buffer source-buffer
          (erase-buffer)
          (insert "(defun foo () 1)\n")
          (let ((ogent-edit--pending-request
                 (list :source-buffer source-buffer :prompt "p" :model "m"))
                (ogent-edit-log-to-companion nil)
                (ogent-edit-auto-display nil)
                (ogent-edit-auto-apply nil))
            (let ((edits (ogent-edit--process-response
                          "<<<<<<< SEARCH\n(defun foo () 1)\n=======\n(defun foo () 2)\n>>>>>>> REPLACE")))
              (should (= (length edits) 1))
              (should-not (ogent-edit-completion-id (car edits)))
              (should-not (plist-get ogent-edit--pending-request
                                     :completion-id)))))
      (kill-buffer source-buffer))))

(provide 'ogent-edit-tests)
;;; ogent-edit-tests.el ends here
