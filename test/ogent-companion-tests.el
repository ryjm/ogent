;;; ogent-companion-tests.el --- Tests for companion buffer management -*- lexical-binding: t; -*-

(require 'ogent-test-helper)
(require 'ogent-companion)
(require 'org)

(ert-deftest ogent-companion-detects-org-buffer ()
  "Detect when a buffer is in org-mode."
  (let ((org-buffer (get-buffer-create "*test-org*"))
        (text-buffer (get-buffer-create "*test-text*")))
    (unwind-protect
        (progn
          (with-current-buffer org-buffer
            (org-mode)
            (should (ogent-companion--org-buffer-p)))
          (with-current-buffer text-buffer
            (fundamental-mode)
            (should-not (ogent-companion--org-buffer-p))))
      (kill-buffer org-buffer)
      (kill-buffer text-buffer))))

(ert-deftest ogent-companion-returns-org-buffer-as-is ()
  "When invoked in an Org buffer, return that buffer directly."
  (let ((org-buffer (get-buffer-create "*test-org*")))
    (unwind-protect
        (with-current-buffer org-buffer
          (org-mode)
          (should (eq (ogent-companion-get-or-create) org-buffer)))
      (kill-buffer org-buffer))))

(ert-deftest ogent-companion-creates-for-non-org ()
  "When invoked in a non-Org buffer, create a companion Org buffer."
  (let ((text-buffer (get-buffer-create "*test-text*")))
    (unwind-protect
        (with-current-buffer text-buffer
          (fundamental-mode)
          (let ((companion (ogent-companion-get-or-create)))
            (should (buffer-live-p companion))
            (should-not (eq companion text-buffer))
            (should (string-prefix-p "*ogent:" (buffer-name companion)))
            (with-current-buffer companion
              (should (derived-mode-p 'org-mode)))
            (kill-buffer companion)))
      (kill-buffer text-buffer))))

(ert-deftest ogent-companion-reuses-existing ()
  "Companion buffers are reused for the same source buffer."
  (let ((text-buffer (get-buffer-create "*test-text*")))
    (unwind-protect
        (with-current-buffer text-buffer
          (fundamental-mode)
          (let* ((companion1 (ogent-companion-get-or-create))
                 (companion2 (ogent-companion-get-or-create)))
            (should (eq companion1 companion2))
            (kill-buffer companion1)))
      (kill-buffer text-buffer))))

(ert-deftest ogent-companion-bidirectional-linking ()
  "Source and companion buffers have bidirectional links."
  (let ((text-buffer (get-buffer-create "*test-text*")))
    (unwind-protect
        (with-current-buffer text-buffer
          (fundamental-mode)
          (let ((companion (ogent-companion-get-or-create)))
            (should (eq (ogent-companion--get-linked-buffer text-buffer) companion))
            (should (eq (ogent-companion--get-linked-buffer companion) text-buffer))
            (kill-buffer companion)))
      (kill-buffer text-buffer))))

(ert-deftest ogent-companion-source-buffer-returns-original ()
  "ogent-companion-source-buffer returns the source for a companion."
  (let ((text-buffer (get-buffer-create "*test-text*")))
    (unwind-protect
        (with-current-buffer text-buffer
          (fundamental-mode)
          (let ((companion (ogent-companion-get-or-create)))
            (should (eq (ogent-companion-source-buffer companion) text-buffer))
            (should (eq (ogent-companion-source-buffer text-buffer) text-buffer))
            (kill-buffer companion)))
      (kill-buffer text-buffer))))

(ert-deftest ogent-companion-initializes-with-header ()
  "Newly created companion buffers have a basic Org header."
  (let ((text-buffer (get-buffer-create "*test-text*")))
    (unwind-protect
        (with-current-buffer text-buffer
          (fundamental-mode)
          (let ((companion (ogent-companion-get-or-create)))
            (with-current-buffer companion
              (goto-char (point-min))
              (should (looking-at "#\\+title:"))
              (should (search-forward "* Session" nil t)))
            (kill-buffer companion)))
      (kill-buffer text-buffer))))

(ert-deftest ogent-companion-naming-uses-file-name ()
  "Companion buffer name uses file name when available.
Fake file-backed buffer (bound `buffer-file-name'); no filesystem
footprint."
  (with-temp-buffer
    (setq buffer-file-name "/nonexistent/ogent-naming-test.txt")
    (fundamental-mode)
    (let* ((filename (file-name-nondirectory (buffer-file-name)))
           (expected-name (format "*ogent:%s*" filename))
           (companion (ogent-companion-get-or-create)))
      (unwind-protect
          (should (string= (buffer-name companion) expected-name))
        (kill-buffer companion)))
    (setq buffer-file-name nil)))

(ert-deftest ogent-companion-separates-same-named-sources ()
  "Keep distinct histories and reverse links for files sharing a basename."
  (let ((ogent-companion-persist-links nil)
        first second)
    (unwind-protect
        (with-temp-buffer
          (setq-local buffer-file-name (expand-file-name "dir-a/main.el"))
          (setq first (ogent-companion-get-or-create))
          (let ((source (current-buffer)))
            (with-current-buffer first (insert "First history\n"))
            (with-temp-buffer
              (setq-local buffer-file-name (expand-file-name "dir-b/main.el"))
              (setq second (ogent-companion-get-or-create))
              (should-not (eq first second))
              (should (eq (ogent-companion-source-buffer second) (current-buffer)))
              (should (eq (ogent-companion-source-buffer first) source))
              (with-current-buffer second
                (should-not (string-match-p "First history" (buffer-string)))
                (insert "Second history\n")
                (setq-local ogent-companion--source-id nil))
              ;; Reciprocal links repair lost metadata, one-way links do not.
              (should (eq second (ogent-companion--get-linked-buffer)))
              (setq-local ogent-companion--linked-buffer first)
              (should-not (ogent-companion--get-linked-buffer))
              (should-not (ogent-companion--get-linked-buffer second)))
            (should (eq first (ogent-companion-get-or-create)))
            (with-current-buffer first
              (should-not (string-match-p "Second history" (buffer-string))))))
      (when (buffer-live-p first) (kill-buffer first))
      (when (buffer-live-p second) (kill-buffer second)))))

(ert-deftest ogent-companion-restore-rejects-another-projects-history ()
  "Keep an orphaned transcript private even when a saved name collides."
  (ogent-test-with-real-store 'companion
    (let (first second)
      (unwind-protect
          (progn
            (with-temp-buffer
              (setq-local buffer-file-name (expand-file-name "one/shared.el"))
              (setq first (ogent-companion-get-or-create))
              (with-current-buffer first (insert "Private history\n")))
            (with-temp-buffer
              (setq-local buffer-file-name (expand-file-name "two/shared.el")
                          ogent-companion-file (buffer-name first))
              (ogent-companion--restore-link)
              (should-not ogent-companion--linked-buffer)
              (setq second (ogent-companion-get-or-create))
              (should (string-search "two/" (buffer-name second)))
              (should (eq (current-buffer) (ogent-companion-source-buffer second)))
              (with-current-buffer second
                (should-not (string-search "Private history" (buffer-string))))))
        (when (buffer-live-p first) (kill-buffer first))
        (when (buffer-live-p second) (kill-buffer second))))))

(ert-deftest ogent-companion-preserves-transcript-through-save-and-rename ()
  "Keep the same transcript through mode changes, first save and rename."
  (let* ((dir (ogent-test--provision-store-directory 'companion))
         (first (expand-file-name "first.txt" dir))
         (second (expand-file-name "second.txt" dir))
         (ogent-companion-persist-links nil)
         companion)
    (unwind-protect
        (progn
          (with-temp-buffer
            (setq companion (ogent-companion-get-or-create))
            (with-current-buffer companion (insert "Saved history\n"))
            (text-mode)
            (should (eq companion (ogent-companion-get-or-create)))
            (write-file first)
            (should (eq companion (ogent-companion-get-or-create)))
            (should (equal (file-truename first)
                           (buffer-local-value 'ogent-companion--source-id companion)))
            (rename-file first second)
            (set-visited-file-name second t t)
            (should (eq (current-buffer) (ogent-companion-source-buffer companion)))
            (should (eq companion (ogent-companion-get-or-create)))
            (should (equal (file-truename second)
                           (buffer-local-value 'ogent-companion--source-id companion))))
          ;; Reopening the same file can also repair a dead reverse link.
          (with-temp-buffer
            (setq-local buffer-file-name second)
            (should (eq companion (ogent-companion-get-or-create)))
            (should (eq (current-buffer) (ogent-companion-source-buffer companion)))
            (with-current-buffer companion
              (should (string-match-p "Saved history" (buffer-string))))))
      (when (buffer-live-p companion) (kill-buffer companion)))))

(ert-deftest ogent-companion-migrates-symlink-registry-key ()
  "Move a saved link from its old symlink spelling to the canonical path."
  (let* ((dir (ogent-test--provision-store-directory 'companion))
         (target (expand-file-name "target.txt" dir))
         (alias (expand-file-name "alias.txt" dir))
         (ogent-companion-link-registry-file (expand-file-name "links.el" dir)))
    (make-empty-file target)
    (make-symbolic-link target alias)
    (ogent-companion--write-link-registry (list (cons alias "*ogent:old*")))
    (with-temp-buffer
      (setq-local buffer-file-name alias)
      (should (equal "*ogent:old*"
                     (ogent-companion--lookup-persistent-link (current-buffer))))
      (should (equal (ogent-companion--read-link-registry)
                     (list (cons (file-truename target) "*ogent:old*")))))))

(ert-deftest ogent-companion-registry-survives-failed-updates ()
  "Preserve the previous links on write failure and refuse corrupt input."
  (ogent-test-with-real-store 'companion
    (let ((file ogent-companion-link-registry-file))
      (ogent-companion--write-link-registry '(("a" . "first")))
      (with-temp-buffer
        (setq-local buffer-file-name (expand-file-name "b" (file-name-directory file)))
        (let ((source (current-buffer)))
          (ogent-test--check-interrupted-write
           file (lambda ()
                  (should-error (ogent-companion--save-persistent-link source source)
                                :type 'file-error)))
          (with-temp-file file (insert "((\"broken\""))
          (should-error (ogent-companion--save-persistent-link source source))
          (with-temp-buffer
            (insert-file-contents file)
            (should (equal (buffer-string) "((\"broken\""))))))))

(ert-deftest ogent-companion-saves-link-to-file-local ()
  "Companion link is saved to buffer-local variable.
Fake file-backed buffer (bound `buffer-file-name'); registry writes
stubbed - no filesystem footprint."
  (let ((ogent-companion-persist-links t))  ; helper guard defaults it off
    (with-temp-buffer
      (cl-letf (((symbol-function 'ogent-companion--write-link-registry)
                 #'ignore))
        (setq buffer-file-name "/nonexistent/ogent-test-saves-link.txt")
        (fundamental-mode)
        (let ((companion (ogent-companion-get-or-create)))
          (unwind-protect
              (progn
                ;; Link should be saved automatically
                (should (local-variable-p 'ogent-companion-file))
                (should ogent-companion-file)
                (should (or (string-prefix-p "*ogent:" ogent-companion-file)
                            (file-name-absolute-p ogent-companion-file))))
            (kill-buffer companion)))
        (setq buffer-file-name nil)))))

(ert-deftest ogent-companion-identifier-for-temp-buffer ()
  "Get companion identifier returns buffer name for temp buffers."
  (let ((temp-buffer (get-buffer-create "*test-temp*")))
    (unwind-protect
        (should (string= (ogent-companion--get-companion-identifier temp-buffer)
                         "*test-temp*"))
      (kill-buffer temp-buffer))))

(ert-deftest ogent-companion-identifier-for-file-buffer ()
  "Get companion identifier returns file path for file buffers."
  (let* ((dir (ogent-test--provision-store-directory 'companion))
         (test-file (expand-file-name "identifier.txt" dir))
         file-buffer)
    (make-empty-file test-file)
    (setq file-buffer (find-file-noselect test-file))
    (unwind-protect
        (let ((identifier (ogent-companion--get-companion-identifier file-buffer)))
          (should (file-name-absolute-p identifier))
          (should (file-exists-p identifier)))
      (kill-buffer file-buffer))))

(ert-deftest ogent-companion-find-from-buffer-name ()
  "Find or create companion from buffer name identifier."
  (let ((identifier "*ogent:test-buffer.el*"))
    (unwind-protect
        (let ((companion (ogent-companion--find-or-create-from-identifier identifier)))
          (should (buffer-live-p companion))
          (should (string= (buffer-name companion) identifier))
          (kill-buffer companion))
      (when (get-buffer identifier)
        (kill-buffer identifier)))))

(ert-deftest ogent-companion-find-from-file-path ()
  "Find or create companion from file path identifier."
  (let* ((dir (ogent-test--provision-store-directory 'companion))
         (identifier (expand-file-name "find-from-path.org" dir)))
    ;; Create the file first
    (with-temp-file identifier
      (insert "#+title: Test\n"))
    (let ((companion (ogent-companion--find-or-create-from-identifier identifier)))
      (should (buffer-live-p companion))
      (should (string= (buffer-file-name companion) identifier))
      (kill-buffer companion))))

(ert-deftest ogent-companion-restore-link-creates-companion ()
  "Restoring a link creates the companion buffer if it doesn't exist."
  (let ((ogent-companion-persist-links t)  ; helper guard defaults it off
        (text-buffer (get-buffer-create "*test-restore*")))
    (unwind-protect
        (with-current-buffer text-buffer
          (fundamental-mode)
          ;; Manually set the file-local variable
          (setq-local ogent-companion-file "*ogent:test-restore*")
          ;; Simulate the restore hook
          (ogent-companion--restore-link)
          ;; Should have created and linked the companion
          (should (buffer-live-p ogent-companion--linked-buffer))
          (should (string= (buffer-name ogent-companion--linked-buffer)
                           "*ogent:test-restore*"))
          (kill-buffer ogent-companion--linked-buffer))
      (kill-buffer text-buffer))))

(ert-deftest ogent-companion-persistence-disabled ()
  "Persistence can be disabled via customization.
Fake file-backed buffer (bound `buffer-file-name'); no filesystem
footprint."
  (let ((ogent-companion-persist-links nil))
    (with-temp-buffer
      (setq buffer-file-name "/nonexistent/ogent-persistence-disabled.txt")
      (fundamental-mode)
      (let ((companion (ogent-companion-get-or-create)))
        (unwind-protect
            ;; Link should NOT be saved when persistence is disabled
            (should-not ogent-companion-file)
          (kill-buffer companion)))
      (setq buffer-file-name nil))))

(ert-deftest ogent-companion-rebind-changes-link ()
  "Rebinding companion changes the linked buffer."
  (let ((text-buffer (get-buffer-create "*test-rebind*"))
        (org1 (get-buffer-create "*org1*"))
        (org2 (get-buffer-create "*org2*")))
    (unwind-protect
        (progn
          (with-current-buffer org1 (org-mode))
          (with-current-buffer org2 (org-mode))
          (with-current-buffer text-buffer
            (fundamental-mode)
            ;; Get initial companion (auto-created)
            (let ((initial (ogent-companion-get-or-create)))
              ;; Rebind to org2
              (ogent-companion-rebind text-buffer org2)
              ;; Check new link
              (should (eq (ogent-companion--get-linked-buffer text-buffer) org2))
              (should (eq (ogent-companion--get-linked-buffer org2) text-buffer))
              ;; Old link should be cleared
              (should-not (ogent-companion--get-linked-buffer initial))
              (kill-buffer initial))))
      (kill-buffer text-buffer)
      (kill-buffer org1)
      (kill-buffer org2))))

(ert-deftest ogent-companion-unlink-removes-link ()
  "Unlinking companion removes all links."
  (let ((text-buffer (get-buffer-create "*test-unlink*")))
    (unwind-protect
        (with-current-buffer text-buffer
          (fundamental-mode)
          (let ((companion (ogent-companion-get-or-create)))
            ;; Should have link
            (should (ogent-companion--get-linked-buffer text-buffer))
            ;; Unlink
            (ogent-companion-unlink text-buffer)
            ;; Should have no link
            (should-not (ogent-companion--get-linked-buffer text-buffer))
            (should-not (ogent-companion--get-linked-buffer companion))
            (let ((next (ogent-companion-get-or-create)))
              (unwind-protect
                  (progn
                    (should-not (eq next companion))
                    (ogent-companion-unlink next)
                    (should-not (ogent-companion--find-live text-buffer)))
                (kill-buffer next)))
            (kill-buffer companion)))
      (kill-buffer text-buffer))))

(ert-deftest ogent-companion-list-org-buffers ()
  "List org buffers returns only Org mode buffers."
  (let ((org-buffer (get-buffer-create "*test-list-org*"))
        (text-buffer (get-buffer-create "*test-list-text*")))
    (unwind-protect
        (progn
          (with-current-buffer org-buffer (org-mode))
          (with-current-buffer text-buffer (fundamental-mode))
          (let ((org-buffers (ogent-companion--list-org-buffers)))
            (should (member org-buffer org-buffers))
            (should-not (member text-buffer org-buffers))))
      (kill-buffer org-buffer)
      (kill-buffer text-buffer))))

(ert-deftest ogent-companion-marks-session-buffer ()
  "Companion buffers are marked as session buffers."
  (let ((text-buffer (get-buffer-create "*test-session*")))
    (unwind-protect
        (with-current-buffer text-buffer
          (fundamental-mode)
          (let ((companion (ogent-companion-get-or-create)))
            (with-current-buffer companion
              (should ogent-session-buffer-p))
            (kill-buffer companion)))
      (kill-buffer text-buffer))))

(ert-deftest ogent-companion-session-buffer-append-behavior ()
  "Session buffers should support append-at-end insertion.
This test verifies the buffer-local variable is set correctly,
but doesn't test actual insertion behavior (that's in UI tests)."
  (let ((text-buffer (get-buffer-create "*test-append*")))
    (unwind-protect
        (with-current-buffer text-buffer
          (fundamental-mode)
          (let ((companion (ogent-companion-get-or-create)))
            (with-current-buffer companion
              ;; Verify it's marked as a session buffer
              (should ogent-session-buffer-p)
              ;; Move to beginning
              (goto-char (point-min))
              ;; Position should be ignored by UI code when inserting
              ;; (actual insertion tested in ogent-ui-tests.el)
              (should (= (point) (point-min))))
            (kill-buffer companion)))
      (kill-buffer text-buffer))))

(ert-deftest ogent-companion-regular-org-not-session ()
  "Regular Org buffers should not be marked as session buffers."
  (let ((org-buffer (get-buffer-create "*test-regular-org*")))
    (unwind-protect
        (with-current-buffer org-buffer
          (org-mode)
          ;; Regular org buffers shouldn't have the flag
          (should-not ogent-session-buffer-p)
          ;; Getting companion for an org buffer returns itself
          (should (eq (ogent-companion-get-or-create org-buffer) org-buffer)))
      (kill-buffer org-buffer))))

;;; Lifecycle Edge Cases

(ert-deftest ogent-companion-kill-companion-keeps-source ()
  "Killing companion buffer doesn't affect source buffer."
  (let ((text-buffer (get-buffer-create "*test-kill-companion*")))
    (unwind-protect
        (with-current-buffer text-buffer
          (fundamental-mode)
          (insert "source content")
          (let ((companion (ogent-companion-get-or-create)))
            ;; Kill companion
            (kill-buffer companion)
            ;; Source buffer should still be alive and have content
            (should (buffer-live-p text-buffer))
            (with-current-buffer text-buffer
              (should (string-match-p "source content" (buffer-string))))
            ;; Link should be cleared
            (should-not (ogent-companion--get-linked-buffer text-buffer))
            ;; Can create new companion
            (let ((new-companion (ogent-companion-get-or-create)))
              (should (buffer-live-p new-companion))
              (should-not (eq companion new-companion))
              (kill-buffer new-companion))))
      (when (buffer-live-p text-buffer)
        (kill-buffer text-buffer)))))

(ert-deftest ogent-companion-kill-source-orphans-companion ()
  "Killing source buffer orphans companion but keeps content."
  (let ((text-buffer (get-buffer-create "*test-kill-source*"))
        companion-buffer)
    (unwind-protect
        (progn
          (with-current-buffer text-buffer
            (fundamental-mode)
            (setq companion-buffer (ogent-companion-get-or-create))
            ;; Add some content to companion
            (with-current-buffer companion-buffer
              (goto-char (point-max))
              (insert "\n* Test Response\nContent here")))
          ;; Kill source
          (kill-buffer text-buffer)
          ;; Companion should still be alive
          (should (buffer-live-p companion-buffer))
          ;; Companion content preserved
          (with-current-buffer companion-buffer
            (should (string-match-p "Test Response" (buffer-string)))))
      (when (buffer-live-p companion-buffer)
        (kill-buffer companion-buffer)))))

(ert-deftest ogent-companion-multiple-sources-independent ()
  "Multiple source buffers have independent companions."
  (let ((source1 (get-buffer-create "*test-source1*"))
        (source2 (get-buffer-create "*test-source2*")))
    (unwind-protect
        (let (companion1 companion2)
          (with-current-buffer source1
            (fundamental-mode)
            (setq companion1 (ogent-companion-get-or-create)))
          (with-current-buffer source2
            (fundamental-mode)
            (setq companion2 (ogent-companion-get-or-create)))
          ;; Should be different companions
          (should-not (eq companion1 companion2))
          ;; Kill one doesn't affect other
          (kill-buffer source1)
          (should (buffer-live-p source2))
          (should (buffer-live-p companion2))
          (kill-buffer companion1)
          (kill-buffer companion2))
      (when (buffer-live-p source1) (kill-buffer source1))
      (when (buffer-live-p source2) (kill-buffer source2)))))

(ert-deftest ogent-companion-switch-and-return ()
  "Switching away from source and returning maintains link."
  (let ((source-buffer (get-buffer-create "*test-switch*"))
        (other-buffer (get-buffer-create "*test-other*")))
    (unwind-protect
        (with-current-buffer source-buffer
          (fundamental-mode)
          (let ((companion (ogent-companion-get-or-create)))
            ;; Switch away
            (switch-to-buffer other-buffer)
            ;; Return to source
            (switch-to-buffer source-buffer)
            ;; Link should still work
            (should (eq (ogent-companion-get-or-create) companion))
            (kill-buffer companion)))
      (kill-buffer source-buffer)
      (kill-buffer other-buffer))))

(ert-deftest ogent-companion-recreate-after-kill ()
  "New companion after kill has fresh content."
  (let ((text-buffer (get-buffer-create "*test-recreate*")))
    (unwind-protect
        (with-current-buffer text-buffer
          (fundamental-mode)
          (let ((companion1 (ogent-companion-get-or-create)))
            ;; Add content
            (with-current-buffer companion1
              (goto-char (point-max))
              (insert "\n* Old Content\nThis should be gone"))
            ;; Kill companion
            (kill-buffer companion1)
            ;; Create new companion
            (let ((companion2 (ogent-companion-get-or-create)))
              ;; Should be fresh (no old content)
              (with-current-buffer companion2
                (should-not (string-match-p "Old Content" (buffer-string))))
              (kill-buffer companion2))))
      (kill-buffer text-buffer))))

(ert-deftest ogent-companion-works-from-companion-buffer ()
  "Calling get-or-create from companion returns itself."
  (let ((text-buffer (get-buffer-create "*test-from-companion*")))
    (unwind-protect
        (with-current-buffer text-buffer
          (fundamental-mode)
          (let ((companion (ogent-companion-get-or-create)))
            ;; Call from companion should return the companion
            (with-current-buffer companion
              (should (eq (ogent-companion-get-or-create) companion)))
            (kill-buffer companion)))
      (kill-buffer text-buffer))))

;;; Display Function Tests

(ert-deftest ogent-companion-display-buffer-popup-or-side-standard ()
  "Test display function falls back to side window when no Doom."
  (let ((displayed-buffer nil)
        (displayed-alist nil))
    (cl-letf (((symbol-function 'display-buffer-in-side-window)
               (lambda (buf alist)
                 (setq displayed-buffer buf
                       displayed-alist alist)
                 nil)))
      (let ((buf (get-buffer-create " *test-display*")))
        (unwind-protect
            (progn
              (ogent-companion--display-buffer-popup-or-side
               buf '((side . right) (window-width . 0.4)))
              (should (eq displayed-buffer buf))
              ;; Should pass through side parameter
              (should (eq (alist-get 'side displayed-alist) 'right)))
          (kill-buffer buf))))))

(ert-deftest ogent-companion-display-buffer-uses-display-action ()
  "Test display-buffer uses configured display action."
  (let ((called-with nil))
    (cl-letf (((symbol-function 'display-buffer)
               (lambda (buf action)
                 (setq called-with (list buf action))
                 nil)))
      (let ((buf (get-buffer-create " *test-display-2*")))
        (unwind-protect
            (progn
              (ogent-companion-display-buffer buf)
              (should called-with)
              (should (eq (car called-with) buf)))
          (kill-buffer buf))))))

;;; Companion Display Interactive

(ert-deftest ogent-companion-display-returns-companion ()
  "Test companion-display returns the companion buffer."
  (let ((text-buffer (get-buffer-create "*test-display-3*")))
    (unwind-protect
        (with-current-buffer text-buffer
          (fundamental-mode)
          (let ((companion (ogent-companion-display)))
            (should companion)
            (should (buffer-live-p companion))
            (kill-buffer companion)))
      (kill-buffer text-buffer))))

;;; Save Link Tests

(ert-deftest ogent-companion-save-link-file-backed ()
  "Test save-link saves identifier for file-backed buffer.
Fake file-backed buffer (bound `buffer-file-name'); registry writes
stubbed - no filesystem footprint."
  (let ((ogent-companion-persist-links t))  ; helper guard defaults it off
    (with-temp-buffer
      (cl-letf (((symbol-function 'ogent-companion--write-link-registry)
                 #'ignore))
        (setq buffer-file-name "/nonexistent/ogent-save-link.el")
        (fundamental-mode)
        (let ((companion (ogent-companion-get-or-create)))
          (unwind-protect
              (progn
                ;; companion-file should be set
                (should (local-variable-p 'ogent-companion-file))
                (should ogent-companion-file))
            (kill-buffer companion)))
        (setq buffer-file-name nil)))))

(ert-deftest ogent-companion-save-link-writes-registry ()
  "File-backed companion links are written to the registry."
  (let* ((dir (ogent-test--provision-store-directory 'companion))
         (temp-file (expand-file-name "save-registry.el" dir))
         (registry-file (expand-file-name "link-registry.el" dir)))
    (make-empty-file temp-file)
    (let ((ogent-companion-link-registry-file registry-file)
          (ogent-companion-persist-links t)
          src-buf companion)
      (setq src-buf (find-file-noselect temp-file))
      (with-current-buffer src-buf
        (fundamental-mode)
        (setq companion (ogent-companion-get-or-create))
        (let ((registry (ogent-companion--read-link-registry)))
          (should (equal (cdr (assoc temp-file registry))
                         (buffer-name companion)))))
      (kill-buffer companion)
      (kill-buffer src-buf))))

(ert-deftest ogent-companion-restore-link-from-registry ()
  "A reopened source buffer restores its companion from the registry."
  (let* ((dir (ogent-test--provision-store-directory 'companion))
         (temp-file (expand-file-name "restore-registry.el" dir))
         (registry-file (expand-file-name "link-registry.el" dir))
         companion-name)
    (make-empty-file temp-file)
    (let ((ogent-companion-link-registry-file registry-file)
          (ogent-companion-persist-links t)
          src-buf companion reopened restored)
      (setq src-buf (find-file-noselect temp-file))
      (with-current-buffer src-buf
        (fundamental-mode)
        (setq companion (ogent-companion-get-or-create))
        (setq companion-name (buffer-name companion)))
      (kill-buffer src-buf)
      (kill-buffer companion)
      (setq reopened (find-file-noselect temp-file))
      (with-current-buffer reopened
        (fundamental-mode)
        (setq-local ogent-companion--linked-buffer nil)
        (setq-local ogent-companion-file nil)
        (ogent-companion--restore-link)
        (setq restored ogent-companion--linked-buffer)
        (should (buffer-live-p restored))
        (should (equal (buffer-name restored) companion-name))
        (with-current-buffer restored
          (should (derived-mode-p 'org-mode))))
      (kill-buffer restored)
      (kill-buffer reopened))))

(ert-deftest ogent-companion-unlink-removes-registry-entry ()
  "Unlinking clears the persisted companion mapping."
  (let* ((dir (ogent-test--provision-store-directory 'companion))
         (temp-file (expand-file-name "unlink-registry.el" dir))
         (registry-file (expand-file-name "link-registry.el" dir)))
    (make-empty-file temp-file)
    (let ((ogent-companion-link-registry-file registry-file)
          (ogent-companion-persist-links t)
          src-buf companion)
      (setq src-buf (find-file-noselect temp-file))
      (with-current-buffer src-buf
        (fundamental-mode)
        (setq companion (ogent-companion-get-or-create))
        (should (assoc temp-file (ogent-companion--read-link-registry)))
        (ogent-companion-unlink)
        (should-not (assoc temp-file (ogent-companion--read-link-registry)))
        (ogent-companion--link-buffers src-buf companion)
        (with-current-buffer companion (ogent-companion-unlink))
        (should-not ogent-companion-file)
        (should-not (ogent-companion--find-live src-buf))
        (should-not (assoc temp-file (ogent-companion--read-link-registry))))
      (kill-buffer companion)
      (kill-buffer src-buf))))

;;; Restore Link Tests

(ert-deftest ogent-companion-restore-link-with-buffer-name ()
  "Test restore-link works with buffer name identifier."
  (let ((companion-buf (get-buffer-create "*ogent:test-restore*")))
    (unwind-protect
        (with-temp-buffer
          (setq-local ogent-companion-persist-links t)
          (setq-local ogent-companion-file (buffer-name companion-buf))
          (setq-local ogent-companion--linked-buffer nil)
          (ogent-companion--restore-link)
          ;; Should now be linked
          (should (buffer-live-p ogent-companion--linked-buffer))
          (should (eq ogent-companion--linked-buffer companion-buf)))
      (kill-buffer companion-buf))))

(ert-deftest ogent-companion-restore-link-nil-when-no-file ()
  "Test restore-link does nothing when no companion-file."
  (with-temp-buffer
    (setq-local ogent-companion-persist-links t)
    (setq-local ogent-companion-file nil)
    (ogent-companion--restore-link)
    (should-not ogent-companion--linked-buffer)))

;;; Find or Create from Identifier Tests

(ert-deftest ogent-companion-find-from-buffer-name-identifier ()
  "Test find-or-create-from-identifier with buffer name."
  (let ((buf (ogent-companion--find-or-create-from-identifier "*ogent:test-find*")))
    (unwind-protect
        (progn
          (should buf)
          (should (buffer-live-p buf))
          (should (equal (buffer-name buf) "*ogent:test-find*")))
      (when buf (kill-buffer buf)))))

(ert-deftest ogent-companion-find-from-identifier-returns-nil ()
  "Test find-or-create-from-identifier returns nil for bad input."
  (should-not (ogent-companion--find-or-create-from-identifier "not-ogent-prefix"))
  (should-not (ogent-companion--find-or-create-from-identifier nil)))

;;; Get Companion Identifier Tests

(ert-deftest ogent-companion-get-identifier-for-file-backed ()
  "Test get-companion-identifier returns file path for file buffers.
Fake file-backed buffer (bound `buffer-file-name'); no filesystem
footprint."
  (with-temp-buffer
    (setq buffer-file-name "/nonexistent/ogent-id-test")
    (should (equal (ogent-companion--get-companion-identifier (current-buffer))
                   "/nonexistent/ogent-id-test"))
    (setq buffer-file-name nil)))

(ert-deftest ogent-companion-get-identifier-for-temp-buffer ()
  "Test get-companion-identifier returns buffer name for temp buffers."
  (let ((buf (get-buffer-create "*test-id*")))
    (unwind-protect
        (should (equal (ogent-companion--get-companion-identifier buf) "*test-id*"))
      (kill-buffer buf))))

;;; Persistence Activation Tests (ogent-cnw.8)

(ert-deftest ogent-companion-load-installs-no-hook ()
  "Loading ogent-companion must not touch `hack-local-variables-hook'.
Start from a known-clean hook state, re-load the module, and assert
the load itself left the restore hook uninstalled."
  (ogent-companion-disable-persistence)
  (load "ogent-companion" nil t)
  (should-not (memq #'ogent-companion--restore-link
                    (default-value 'hack-local-variables-hook))))

(ert-deftest ogent-companion-enable-persistence-idempotent ()
  "Enabling persistence twice installs the restore hook exactly once."
  (unwind-protect
      (with-temp-buffer                 ; no file: catch-up must not run
        (ogent-companion-enable-persistence)
        (ogent-companion-enable-persistence)
        (should (= 1 (seq-count
                      (lambda (fn) (eq fn #'ogent-companion--restore-link))
                      (default-value 'hack-local-variables-hook)))))
    (ogent-companion-disable-persistence)))

(ert-deftest ogent-companion-disable-persistence-removes-hook ()
  "Disabling persistence removes the restore hook; second call is a no-op."
  (ogent-companion-enable-persistence)
  (ogent-companion-disable-persistence)
  (ogent-companion-disable-persistence)
  (should-not (memq #'ogent-companion--restore-link
                    (default-value 'hack-local-variables-hook))))

(ert-deftest ogent-companion-enable-persistence-restores-current-buffer ()
  "First enable restores the activating file buffer's persisted link.
`hack-local-variables-hook' has already run for that buffer, so the
catch-up call inside `ogent-companion-enable-persistence' is what
links it.  The buffer only pretends to visit a file (bound
`buffer-file-name'), and the registry writer is stubbed, so no
filesystem is touched."
  (let ((companion-buf (get-buffer-create "*ogent:test-enable-restore*"))
        (registry-writes 0))
    (unwind-protect
        ;; The fake file name makes --link-buffers persist the link;
        ;; stub the registry writer so nothing touches disk.
        (cl-letf (((symbol-function 'ogent-companion--write-link-registry)
                   (lambda (_registry) (setq registry-writes (1+ registry-writes)))))
          (with-temp-buffer
            (setq buffer-file-name "/nonexistent/ogent-enable-restore.txt")
            (setq-local ogent-companion-persist-links t)
            (setq-local ogent-companion-file (buffer-name companion-buf))
            (setq-local ogent-companion--linked-buffer nil)
            (ogent-companion-enable-persistence)
            (should (eq ogent-companion--linked-buffer companion-buf))
            ;; Linking succeeded before/independent of registry I/O; the
            ;; stub only absorbed the persistence side effect.
            (should (<= registry-writes 1))
            ;; Detach the fake file name so temp-buffer teardown never
            ;; consults the (nonexistent) file.
            (setq buffer-file-name nil)))
      (ogent-companion-disable-persistence)
      (kill-buffer companion-buf))))

(provide 'ogent-companion-tests)
;;; ogent-companion-tests.el ends here
