;;; ogent-context-tests.el --- Tests for ogent-context -*- lexical-binding: t; -*-

(require 'ogent-test-helper)
(require 'ogent-context)
(require 'org)
(require 'seq)

(ert-deftest ogent-context-resolve-by-ogent-id ()
  "Handles using explicit OGENT_ID are resolved."
  (ogent-test-with-fixture "data/fixture.org"
                           (lambda ()
                             (let ((node (ogent-resolve-handle "details-block")))
                               (should (ogent-context-node-p node))
                               (should (string= (ogent-context-node-title node)
                                                "Details Block"))))))

(ert-deftest ogent-context-resolve-by-slug ()
  "Handles derived from title slugs resolve when OGENT_ID is absent."
  (ogent-test-with-fixture "data/fixture.org"
                           (lambda ()
                             (let ((node (ogent-resolve-handle "deep-note")))
                               (should (ogent-context-node-p node))
                               (should (string= (ogent-context-node-title node)
                                                "Deep Note"))))))

(ert-deftest ogent-context-build-collects-dependencies ()
  "Context builder tracks handles, ancestors, and missing nodes."
  (ogent-test-with-fixture "data/fixture.org"
                           (lambda ()
                             (goto-char (point-min))
                             (search-forward "Root Overview")
                             (org-back-to-heading t)
                             (let* ((ctx (ogent-context-build))
                                    (handles (plist-get ctx :handles))
                                    (deps (plist-get ctx :dependencies)))
                               (should (equal handles
                                              '("details-block" "deep-note" "appendix-note"
                                                "missing-note")))
                               (should (= (length deps) 4))
                               (should-not (plist-get (nth 0 deps) :missing-p))
                               (should (ogent-context-node-p
                                        (plist-get (nth 1 deps) :node)))
                               (should-not (plist-get (nth 2 deps) :missing-p))
                               (should (plist-get (nth 3 deps) :missing-p))))))

(ert-deftest ogent-context-build-provides-ancestors ()
  "Ancestors are ordered from top-level down to the immediate parent."
  ;; Skip on Emacs 28.x due to org-element :parent behavior differences
  (skip-unless (>= emacs-major-version 29))
  (ogent-test-with-fixture "data/fixture.org"
                           (lambda ()
                             (goto-char (point-min))
                             (search-forward "Details Block")
                             (org-back-to-heading t)
                             (let* ((ctx (ogent-context-build))
                                    (ancestors (plist-get ctx :ancestors)))
                               (should (= (length ancestors) 1))
                               (should (string= (ogent-context-node-title (car ancestors))
                                                "Root Overview"))))))

;;; Source buffer context tests

(ert-deftest ogent-context-source-context-builds ()
  "Source context is built for non-Org buffers."
  (let ((source-buffer (get-buffer-create "*test-source.el*")))
    (unwind-protect
        (with-current-buffer source-buffer
          (emacs-lisp-mode)
          (insert "(defun foo () \"test\")")
          (let ((ctx (ogent-context-build-for-buffer)))
            (should (plist-get ctx :source-context))
            (should (ogent-source-context-p
                     (plist-get ctx :source-context)))
            (should (string= (ogent-source-context-mode
                              (plist-get ctx :source-context))
                             "emacs-lisp-mode"))
            (should (string-match-p "defun foo"
                                    (ogent-source-context-content
                                     (plist-get ctx :source-context))))))
      (kill-buffer source-buffer))))

(ert-deftest ogent-context-source-context-with-region ()
  "Source context respects region selection."
  (let ((source-buffer (get-buffer-create "*test-region.el*")))
    (unwind-protect
        (with-current-buffer source-buffer
          (emacs-lisp-mode)
          (insert "line1\nline2\nline3\nline4\n")
          (goto-char (point-min))
          (forward-line 1)
          (let* ((start (point))
                 (end (progn (forward-line 2) (point)))
                 (ctx (ogent-context-build-for-buffer
                       source-buffer start end))
                 (source-ctx (plist-get ctx :source-context)))
            (should source-ctx)
            (should (equal (ogent-source-context-region-start source-ctx)
                           start))
            (should (equal (ogent-source-context-region-end source-ctx)
                           end))
            (should (string= (ogent-source-context-content source-ctx)
                             "line2\nline3\n"))))
      (kill-buffer source-buffer))))

(ert-deftest ogent-context-build-with-source-combines-contexts ()
  "Combined context includes both source and Org context."
  (ogent-test-with-fixture "data/fixture.org"
                           (lambda ()
                             (let ((source-buffer (get-buffer-create "*test-combined.py*")))
                               (unwind-protect
                                   (progn
                                     (with-current-buffer source-buffer
                                       (python-mode)
                                       (insert "def hello(): pass"))
                                     ;; In the Org buffer, build combined context
                                     (goto-char (point-min))
                                     (search-forward "Root Overview")
                                     (org-back-to-heading t)
                                     (let ((ctx (ogent-context-build-with-source source-buffer)))
                                       ;; Should have source context
                                       (should (plist-get ctx :source-context))
                                       (should (string-match-p
                                                "def hello"
                                                (ogent-source-context-content
                                                 (plist-get ctx :source-context))))
                                       ;; Should also have Org context
                                       (should (plist-get ctx :root))
                                       (should (string= (ogent-context-node-title
                                                         (plist-get ctx :root))
                                                        "Root Overview"))))
                                 (kill-buffer source-buffer))))))

(ert-deftest ogent-context-build-distinguishes-preamble-from-failure ()
  "Keep source context in a preamble but report a broken Org node."
  (with-temp-buffer
    (insert "Source")
    (let ((source (current-buffer)))
      (with-temp-buffer
        (org-mode)
        (insert "#+title: Topic\n* Heading\n")
        (goto-char (point-min))
        (let ((context (ogent-context-build-with-source source)))
          (should (plist-get context :source-context))
          (should-not (plist-get context :root)))
        (cl-letf (((symbol-function 'ogent-context--node-from-element)
                   (lambda (&rest _) (error "Invalid node"))))
          (let ((err (should-error
                      (ogent-context-build-with-source source nil nil (point-max))
                      :type 'ogent-context-build-error)))
            (should (string-search "Invalid node" (error-message-string err))))
          (goto-char (point-max))
          (should-error (ogent-context-build-for-buffer)
                        :type 'ogent-context-build-error))))))

(ert-deftest ogent-context-build-with-source-respects-exclusions ()
  "Combined context filters dependencies using excluded handles."
  (ogent-test-with-fixture "data/fixture.org"
                           (lambda ()
                             (goto-char (point-min))
                             (search-forward "Root Overview")
                             (org-back-to-heading t)
                             (let* ((ogent-context-excluded-handles '("details-block"))
                                    (ctx (ogent-context-build-with-source (current-buffer)))
                                    (deps (plist-get ctx :dependencies))
                                    (handles (mapcar (lambda (dep)
                                                       (plist-get dep :handle))
                                                     deps)))
                               (should-not (member "details-block" handles))
                               (should (member "deep-note" handles))
                               (should (equal (plist-get ctx :excluded-handles)
                                              '("details-block")))))))

(ert-deftest ogent-context-render-prompt-hydrates-dependencies ()
  "Rendered prompt includes resolved dependency content, not just names."
  (ogent-test-with-fixture "data/fixture.org"
                           (lambda ()
                             (goto-char (point-min))
                             (search-forward "Root Overview")
                             (org-back-to-heading t)
                             (let* ((ctx (ogent-context-build-filtered))
                                    (payload (ogent-context-render-prompt
                                              "Explain this tree" ctx)))
                               (should (string-match-p "# User Prompt" payload))
                               (should (string-match-p "Explain this tree" payload))
                               (should (string-match-p "# Resolved @handles" payload))
                               (should (string-match-p "## @details-block: Details Block" payload))
                               (should (string-match-p "This paragraph cites @appendix-note" payload))
                               (should (string-match-p "## @appendix-note: Appendix Note" payload))
                               (should (string-match-p "Final supporting text" payload))
                               (should (string-match-p "# Missing @handles" payload))
                               (should (string-match-p "- @missing-note" payload))))))

(ert-deftest ogent-context-render-prompt-truncates-nodes-after-discovery ()
  "Rendered prompt caps Org node payloads after handle discovery."
  (let ((ogent-context-max-item-chars 3))
    (with-temp-buffer
      (org-mode)
      (insert "* Root\nabcde @dep\n* Dep\n0123456789\n")
      (goto-char (point-min))
      (let* ((ctx (ogent-context-build-filtered))
             (payload (ogent-context-render-prompt "Explain" ctx)))
        (should (string-match-p "## Root: Root" payload))
        (should (string-match-p "truncated node Root" payload))
        (should (string-match-p "## @dep: Dep" payload))
        (should (string-match-p "truncated node Dep" payload))))))

(ert-deftest ogent-context-manifest-includes-hashes-and-reasons ()
  "Context manifest records provenance for root and handles."
  (with-temp-buffer
    (org-mode)
    (insert "* Root\nSee @dep.\n* Dep\nSupporting text.\n")
    (goto-char (point-min))
    (let* ((ctx (ogent-context-build-filtered))
           (manifest (ogent-context-manifest ctx))
           (root (seq-find (lambda (entry)
                             (eq (plist-get entry :kind) 'root))
                           manifest))
           (handle (seq-find (lambda (entry)
                               (eq (plist-get entry :kind) 'handle))
                             manifest)))
      (should root)
      (should handle)
      (should (string= (plist-get root :reason) "current Org subtree"))
      (should (string= (plist-get handle :reason) "@dep reference"))
      (should (= (length (plist-get root :hash)) 64))
      (should (= (length (plist-get handle :hash)) 64)))))

(ert-deftest ogent-context-render-prompt-includes-provenance ()
  "Rendered prompt manifest includes provenance hashes."
  (with-temp-buffer
    (org-mode)
    (insert "* Root\nSee @dep.\n* Dep\nSupporting text.\n")
    (goto-char (point-min))
    (let* ((ctx (ogent-context-build-filtered))
           (payload (ogent-context-render-prompt "Explain" ctx)))
      (should (string-match-p "- Provenance:" payload))
      (should (string-match-p "sha256:" payload))
      (should (string-match-p "reason: @dep reference" payload)))))

;;; Lazy context building tests

(ert-deftest ogent-context-build-lazy-defers-evaluation ()
  "Lazy context building defers evaluation until forced."
  (ogent-test-with-fixture "data/fixture.org"
                           (lambda ()
                             (goto-char (point-min))
                             (search-forward "Root Overview")
                             (org-back-to-heading t)
                             (let* ((thunk (progn
                                             ;; Create thunk - should not call ogent-context-build yet
                                             (ogent-context-build-lazy))))
                               ;; Thunk should be a closure, not evaluated yet
                               (should (functionp thunk))
                               ;; Force the thunk - now it evaluates
                               (let ((ctx (thunk-force thunk)))
                                 (should (plist-get ctx :root))
                                 (should (string= (ogent-context-node-title (plist-get ctx :root))
                                                  "Root Overview")))))))

(ert-deftest ogent-context-build-lazy-caches-result ()
  "Lazy context building caches result after first force."
  (ogent-test-with-fixture "data/fixture.org"
                           (lambda ()
                             (goto-char (point-min))
                             (search-forward "Root Overview")
                             (org-back-to-heading t)
                             (let ((thunk (ogent-context-build-lazy)))
                               ;; Force multiple times - should return same result
                               (let ((ctx1 (thunk-force thunk))
                                     (ctx2 (thunk-force thunk)))
                                 ;; Results should be identical (same object due to caching)
                                 (should (eq ctx1 ctx2)))))))

(ert-deftest ogent-context-build-source-lazy-works ()
  "Lazy source context building works correctly."
  (let ((source-buffer (get-buffer-create "*test-lazy-source.el*")))
    (unwind-protect
        (with-current-buffer source-buffer
          (emacs-lisp-mode)
          (insert "(defun lazy-test () t)")
          (let ((thunk (ogent-context-build-source-lazy source-buffer)))
            (should (functionp thunk))
            (let ((ctx (thunk-force thunk)))
              (should (ogent-source-context-p ctx))
              (should (string-match-p "lazy-test"
                                      (ogent-source-context-content ctx))))))
      (kill-buffer source-buffer))))

(ert-deftest ogent-context-with-lazy-binds-thunks ()
  "ogent-context-with-lazy creates thunk bindings."
  (ogent-test-with-fixture "data/fixture.org"
                           (lambda ()
                             (goto-char (point-min))
                             (search-forward "Root Overview")
                             (org-back-to-heading t)
                             (let ((forced-count 0))
                               (ogent-context-with-lazy
                                   ((ctx (progn
                                           (cl-incf forced-count)
                                           (ogent-context-build))))
                                 ;; Not forced yet
                                 (should (= forced-count 0))
                                 ;; Force once
                                 (let ((result (thunk-force ctx)))
                                   (should (= forced-count 1))
                                   (should (plist-get result :root)))
                                 ;; Force again - count shouldn't increase (cached)
                                 (thunk-force ctx)
                                 (should (= forced-count 1)))))))

;;; Completion-at-point tests

(ert-deftest ogent-context-completion-triggers-after-at ()
  "Completion triggers when point is after @ character."
  (ogent-test-with-fixture "data/fixture.org"
                           (lambda ()
                             (goto-char (point-max))
                             (insert "\n* Test\nHere is @")
                             ;; Should return nil when no text after @
                             (should-not (ogent-context-completion-at-point))
                             ;; Type partial text
                             (insert "det")
                             (let ((result (ogent-context-completion-at-point)))
                               (should result)
                               (should (= (nth 0 result)
                                          (- (point) 3)))  ; start of "det"
                               (should (= (nth 1 result)
                                          (point)))))))      ; end of "det"

(ert-deftest ogent-context-completion-includes-buffer-handles ()
  "Completion includes handles from current buffer."
  (ogent-test-with-fixture "data/fixture.org"
                           (lambda ()
                             (goto-char (point-max))
                             (insert "\n* Test\nHere is @d")
                             (let* ((result (ogent-context-completion-at-point))
                                    (collection (nth 2 result)))
                               (should (member "details-block" collection))
                               (should (member "deep-note" collection))
                               (should (member "appendix-note" collection))))))

(ert-deftest ogent-context-completion-annotation-works ()
  "Completion annotation shows content preview."
  (ogent-test-with-fixture "data/fixture.org"
                           (lambda ()
                             (goto-char (point-max))
                             (insert "\n* Test\nHere is @d")
                             (let* ((result (ogent-context-completion-at-point))
                                    (annot-fn (plist-get (nthcdr 3 result) :annotation-function)))
                               (should (functionp annot-fn))
                               (let ((annotation (funcall annot-fn "details-block")))
                                 (should (stringp annotation))
                                 (should (string-match-p "This paragraph" annotation)))))))

(ert-deftest ogent-context-completion-not-in-non-org-buffer ()
  "Completion does not activate in non-Org buffers."
  (let ((buf (get-buffer-create "*test-non-org*")))
    (unwind-protect
        (with-current-buffer buf
          (emacs-lisp-mode)
          (insert "@handle")
          (should-not (ogent-context-completion-at-point)))
      (kill-buffer buf))))

(ert-deftest ogent-context-collect-all-handles-from-current ()
  "ogent-context--collect-all-handles gathers from current buffer."
  (ogent-test-with-fixture "data/fixture.org"
                           (lambda ()
                             (let ((handles (ogent-context--collect-all-handles)))
                               (should (> (length handles) 0))
                               (let ((handle-names (mapcar (lambda (entry)
                                                             (plist-get entry :handle))
                                                           handles)))
                                 (should (member "details-block" handle-names))
                                 (should (member "overview-root" handle-names))
                                 (should (member "appendix-note" handle-names)))))))

;;; Handle exclusion tests

(ert-deftest ogent-context-exclude-handle-adds-to-list ()
  "ogent-context-exclude-handle adds handle to exclusion list."
  (let ((ogent-context-excluded-handles nil))
    (ogent-context-exclude-handle "test-handle")
    (should (member "test-handle" ogent-context-excluded-handles))
    ;; Adding same handle twice should not duplicate
    (ogent-context-exclude-handle "test-handle")
    (should (= 1 (cl-count "test-handle" ogent-context-excluded-handles
                           :test #'string=)))))

(ert-deftest ogent-context-include-handle-removes-from-list ()
  "ogent-context-include-handle removes handle from exclusion list."
  (let ((ogent-context-excluded-handles '("handle1" "handle2" "handle3")))
    (ogent-context-include-handle "handle2")
    (should-not (member "handle2" ogent-context-excluded-handles))
    (should (member "handle1" ogent-context-excluded-handles))
    (should (member "handle3" ogent-context-excluded-handles))))

(ert-deftest ogent-context-toggle-exclusion-works ()
  "ogent-context-toggle-exclusion adds and removes handles."
  (let ((ogent-context-excluded-handles nil))
    ;; Toggle to exclude
    (ogent-context-toggle-exclusion "toggle-handle")
    (should (member "toggle-handle" ogent-context-excluded-handles))
    ;; Toggle to include
    (ogent-context-toggle-exclusion "toggle-handle")
    (should-not (member "toggle-handle" ogent-context-excluded-handles))))

(ert-deftest ogent-context-clear-exclusions-empties-list ()
  "ogent-context-clear-exclusions clears all exclusions."
  (let ((ogent-context-excluded-handles '("a" "b" "c")))
    (ogent-context-clear-exclusions)
    (should (null ogent-context-excluded-handles))))

(ert-deftest ogent-context-get-exclusions-returns-copy ()
  "ogent-context-get-exclusions returns a copy of exclusion list."
  (let ((ogent-context-excluded-handles '("handle1" "handle2")))
    (let ((exclusions (ogent-context-get-exclusions)))
      (should (equal exclusions '("handle1" "handle2")))
      ;; Modifying returned list should not affect original
      (setcar exclusions "modified")
      (should (equal ogent-context-excluded-handles '("handle1" "handle2"))))))

(ert-deftest ogent-context-excluded-task-never-resolves ()
  "Skip excluded codemaps before any resolver can start generation."
  (with-temp-buffer
    (org-mode)
    (insert "* Request\n@codemap @codemap-task:Review API\n")
    (goto-char (point-min))
    (let ((ogent-context-excluded-handles '("CODEMAP" "codemap-task:review api")))
      (cl-letf (((symbol-function 'ogent-context--dependency)
                 (lambda (handle) (ert-fail (format "Resolved %s" handle)))))
        (let ((ctx (ogent-context-build-filtered)))
          (should (equal (plist-get ctx :handles) '("codemap" "codemap-task:Review API")))
          (should-not (plist-get ctx :dependencies)))))))

(ert-deftest ogent-context-explicit-identifiers-win-across-buffers ()
  "Prefer explicit identifiers to earlier titles in every search buffer."
  (with-temp-buffer
    (org-mode)
    (insert "* Policy\nTitle fallback\n")
    (let ((first (current-buffer)))
      (with-temp-buffer
        (org-mode)
        (dolist (property '("OGENT_HANDLE" "OGENT_ID" "CUSTOM_ID" "ID"))
          (erase-buffer)
          (insert "* Policy\n* Chosen\n:PROPERTIES:\n:" property ": PoLiCy\n:END:\n")
          (let ((node (ogent-resolve-handle "POLICY" (list first (current-buffer))))
                (entries (ogent-context--collect-all-handles)))
            (should (equal "Chosen" (ogent-context-node-title node)))
            (should (equal "policy" (plist-get (car entries) :handle)))
            (should (equal "Chosen" (ogent-context-node-title
                                     (plist-get (car entries) :node))))))))))

(ert-deftest ogent-context-case-insensitive-exclusion ()
  "Use the same handle identity for resolution, deduplication and exclusion."
  (with-temp-buffer
    (org-mode)
    (insert "* Request\n@Policy @POLICY\n* Policy\n")
    (goto-char (point-min))
    (let ((ogent-context-excluded-handles nil))
      (ogent-context-exclude-handle "pOLicy")
      (should-not (plist-get (ogent-context-build-filtered) :dependencies))
      (ogent-context-toggle-exclusion "POLICY")
      (let ((deps (plist-get (ogent-context-build-filtered) :dependencies)))
        (should (= 1 (length deps)))
        (should (equal "Policy" (ogent-context-node-title (plist-get (car deps) :node))))))))

(ert-deftest ogent-context-build-filtered-excludes-handles ()
  "ogent-context-build-filtered filters out excluded handles."
  (ogent-test-with-fixture "data/fixture.org"
                           (lambda ()
                             (goto-char (point-min))
                             (search-forward "Root Overview")
                             (org-back-to-heading t)
                             (let ((ogent-context-excluded-handles '("details-block" "missing-note")))
                               (let* ((ctx (ogent-context-build-filtered))
                                      (deps (plist-get ctx :dependencies))
                                      (excluded (plist-get ctx :excluded-handles))
                                      (dep-handles (mapcar (lambda (dep)
                                                             (plist-get dep :handle))
                                                           deps)))
                                 ;; Excluded handles should not be in dependencies
                                 (should-not (member "details-block" dep-handles))
                                 (should-not (member "missing-note" dep-handles))
                                 ;; Non-excluded handles should be present
                                 (should (member "deep-note" dep-handles))
                                 (should (member "appendix-note" dep-handles))
                                 ;; :excluded-handles should contain the exclusion list
                                 (should (equal excluded '("details-block" "missing-note"))))))))

(ert-deftest ogent-context-build-filtered-with-no-exclusions ()
  "ogent-context-build-filtered works with empty exclusion list."
  (ogent-test-with-fixture "data/fixture.org"
                           (lambda ()
                             (goto-char (point-min))
                             (search-forward "Root Overview")
                             (org-back-to-heading t)
                             (let ((ogent-context-excluded-handles nil))
                               (let* ((ctx (ogent-context-build-filtered))
                                      (deps (plist-get ctx :dependencies))
                                      (excluded (plist-get ctx :excluded-handles)))
                                 ;; All dependencies should be present
                                 (should (= (length deps) 4))
                                 ;; Excluded list should be empty
                                 (should (null excluded)))))))

(ert-deftest ogent-context-build-filtered-preserves-other-fields ()
  "ogent-context-build-filtered preserves :root and :ancestors."
  ;; Skip on Emacs 28.x due to org-element :parent behavior differences
  (skip-unless (>= emacs-major-version 29))
  (ogent-test-with-fixture "data/fixture.org"
                           (lambda ()
                             (goto-char (point-min))
                             (search-forward "Details Block")
                             (org-back-to-heading t)
                             (let ((ogent-context-excluded-handles '("details-block")))
                               (let* ((ctx (ogent-context-build-filtered))
                                      (root (plist-get ctx :root))
                                      (ancestors (plist-get ctx :ancestors)))
                                 ;; Root should be present
                                 (should (ogent-context-node-p root))
                                 (should (string= (ogent-context-node-title root)
                                                  "Details Block"))
                                 ;; Ancestors should be present
                                 (should (= (length ancestors) 1))
                                 (should (string= (ogent-context-node-title (car ancestors))
                                                  "Root Overview")))))))

;;; Slug generation tests

(ert-deftest ogent-context-slug-basic ()
  "Slug downcases and replaces non-alnum with hyphens."
  (should (string= (ogent-context--slug "Hello World")
                   "hello-world")))

(ert-deftest ogent-context-slug-strips-leading-trailing-hyphens ()
  "Slug strips leading and trailing hyphens."
  (should (string= (ogent-context--slug "  Hello  ")
                   "hello")))

(ert-deftest ogent-context-slug-consecutive-special-chars ()
  "Consecutive special chars collapse to a single hyphen."
  (should (string= (ogent-context--slug "foo!!!bar")
                   "foo-bar")))

(ert-deftest ogent-context-slug-already-slug ()
  "A string that is already a slug passes through unchanged."
  (should (string= (ogent-context--slug "my-slug-123")
                   "my-slug-123")))

(ert-deftest ogent-context-slug-empty ()
  "Empty string yields empty slug."
  (should (string= (ogent-context--slug "") "")))

(ert-deftest ogent-context-slug-underscores ()
  "Underscores are replaced with hyphens in slug."
  (should (string= (ogent-context--slug "foo_bar_baz")
                   "foo-bar-baz")))

;;; Collect handles tests

(ert-deftest ogent-context-collect-handles-basic ()
  "Handles are collected from text containing @ references."
  (let ((handles (ogent-context--collect-handles "See @foo and @bar-baz.")))
    (should (member "foo" handles))
    (should (member "bar-baz" handles))))

(ert-deftest ogent-context-collect-handles-no-duplicates ()
  "Duplicate handles are removed."
  (let ((handles (ogent-context--collect-handles "@alpha @beta @alpha")))
    (should (= (cl-count "alpha" handles :test #'string=) 1))
    (should (= (length handles) 2))))

(ert-deftest ogent-context-collect-handles-nil-input ()
  "Nil input returns empty list."
  (should (null (ogent-context--collect-handles nil))))

(ert-deftest ogent-context-collect-handles-no-handles ()
  "Text without handles returns empty list."
  (should (null (ogent-context--collect-handles "No handles here."))))

(ert-deftest ogent-context-collect-handles-colon-suffix ()
  "Handles with colon suffix are collected."
  (let ((handles (ogent-context--collect-handles "See @codemap-task:my question")))
    (should (= (length handles) 1))
    (should (string-match-p "codemap-task:" (car handles)))))

;;; Format source context tests

(ert-deftest ogent-context-format-source-basic ()
  "Format source context produces expected output."
  (let* ((buf (generate-new-buffer "*test-format*")))
    (unwind-protect
        (with-current-buffer buf
          (emacs-lisp-mode)
          (insert "(message \"hello\")")
          (let* ((ctx (ogent-context--build-source-context buf))
                 (formatted (ogent-context--format-source-context ctx)))
            (should (string-match-p "Mode: emacs-lisp-mode" formatted))
            (should (string-match-p "Full buffer:" formatted))
            (should (string-match-p "(message \"hello\")" formatted))))
      (kill-buffer buf))))

(ert-deftest ogent-context-format-source-with-region ()
  "Format source context shows region info when region is provided."
  (let ((buf (generate-new-buffer "*test-fmt-region*")))
    (unwind-protect
        (with-current-buffer buf
          (emacs-lisp-mode)
          (insert "line1\nline2\nline3\n")
          (let* ((ctx (ogent-context--build-source-context buf 7 12))
                 (formatted (ogent-context--format-source-context ctx)))
            (should (string-match-p "Selected region" formatted))))
      (kill-buffer buf))))

(ert-deftest ogent-context-format-source-unsaved-buffer ()
  "Format source context shows (unsaved) for buffers without files."
  (let ((buf (generate-new-buffer "*test-unsaved*")))
    (unwind-protect
        (with-current-buffer buf
          (emacs-lisp-mode)
          (insert "test")
          (let* ((ctx (ogent-context--build-source-context buf))
                 (formatted (ogent-context--format-source-context ctx)))
            (should (string-match-p "(unsaved)" formatted))))
      (kill-buffer buf))))

;;; Build source context tests

(ert-deftest ogent-context-build-source-captures-mode ()
  "Source context captures the major mode name."
  (let ((buf (generate-new-buffer "*test-mode*")))
    (unwind-protect
        (with-current-buffer buf
          (emacs-lisp-mode)
          (insert "hello")
          (let ((ctx (ogent-context--build-source-context buf)))
            (should (string= (ogent-source-context-mode ctx) "emacs-lisp-mode"))))
      (kill-buffer buf))))

(ert-deftest ogent-context-build-source-full-content ()
  "Source context captures full buffer content without region."
  (let ((buf (generate-new-buffer "*test-full*")))
    (unwind-protect
        (with-current-buffer buf
          (insert "abc\ndef\n")
          (let ((ctx (ogent-context--build-source-context buf)))
            (should (string= (ogent-source-context-content ctx) "abc\ndef\n"))
            (should-not (ogent-source-context-region-start ctx))
            (should-not (ogent-source-context-region-end ctx))))
      (kill-buffer buf))))

(ert-deftest ogent-context-build-source-truncates-large-buffer ()
  "Source context caps large buffer content."
  (let ((buf (generate-new-buffer "*test-truncated-source*"))
        (ogent-context-max-item-chars 4))
    (unwind-protect
        (with-current-buffer buf
          (insert "abcdef")
          (let ((ctx (ogent-context--build-source-context buf)))
            (should (string-prefix-p "abcd" (ogent-source-context-content ctx)))
            (should (string-match-p "truncated source buffer"
                                    (ogent-source-context-content ctx)))))
      (kill-buffer buf))))

(ert-deftest ogent-context-build-source-region-content ()
  "Source context extracts only region content when given."
  (let ((buf (generate-new-buffer "*test-region-ctx*")))
    (unwind-protect
        (with-current-buffer buf
          (insert "aaa\nbbb\nccc\n")
          (let ((ctx (ogent-context--build-source-context buf 5 8)))
            (should (string= (ogent-source-context-content ctx) "bbb"))
            (should (= (ogent-source-context-region-start ctx) 5))
            (should (= (ogent-source-context-region-end ctx) 8))))
      (kill-buffer buf))))

;;; Pin label tests

(ert-deftest ogent-pin-make-label-file ()
  "File pin label is the base filename."
  (should (string= (ogent-pin--make-label 'file "/home/user/foo.el")
                   "foo.el")))

(ert-deftest ogent-pin-make-label-buffer ()
  "Buffer pin label is the buffer name."
  (let ((buf (generate-new-buffer "*pin-label-test*")))
    (unwind-protect
        (should (string= (ogent-pin--make-label 'buffer nil buf)
                         (buffer-name buf)))
      (kill-buffer buf))))

(ert-deftest ogent-pin-make-label-region ()
  "Region pin label includes buffer name and line numbers."
  (let ((buf (generate-new-buffer "*pin-region-label*")))
    (unwind-protect
        (with-current-buffer buf
          (insert "line1\nline2\nline3\nline4\n")
          (let ((label (ogent-pin--make-label 'region nil buf 7 18)))
            (should (string-match-p (regexp-quote (buffer-name buf)) label))
            (should (string-match-p "2-3" label))))
      (kill-buffer buf))))

;;; Pinned count tests

(ert-deftest ogent-pinned-count-empty ()
  "Count is 0 when nothing is pinned."
  (let ((ogent-pinned-context nil))
    (should (= (ogent-pinned-count) 0))))

(ert-deftest ogent-pinned-count-with-valid-items ()
  "Count reflects only valid pinned items."
  (let* ((buf (generate-new-buffer "*pinned-count*"))
         (ogent-pinned-context
          (list (make-ogent-pinned-item :type 'buffer :buffer buf
                                        :label "test" :pinned-at (current-time)))))
    (unwind-protect
        (should (= (ogent-pinned-count) 1))
      (kill-buffer buf))))

(ert-deftest ogent-pinned-count-excludes-dead-buffers ()
  "Dead buffers are not counted."
  (let* ((buf (generate-new-buffer "*pinned-dead*"))
         (ogent-pinned-context
          (list (make-ogent-pinned-item :type 'buffer :buffer buf
                                        :label "test" :pinned-at (current-time)))))
    (kill-buffer buf)
    (should (= (ogent-pinned-count) 0))))

;;; Pinned item content tests

(ert-deftest ogent-pinned-item-content-file ()
  "File pinned items return file contents."
  (let* ((dir (ogent-test--provision-store-directory 'context))
         (tmp (expand-file-name "pin-test.txt" dir)))
    (write-region "file content" nil tmp)
    (let ((item (make-ogent-pinned-item :type 'file :path tmp
                                        :label "test" :pinned-at (current-time))))
      (should (string= (ogent-pinned-item-content item) "file content")))))

(ert-deftest ogent-pinned-item-content-file-truncates ()
  "File pinned items cap large file content."
  (let* ((dir (ogent-test--provision-store-directory 'context))
         (tmp (expand-file-name "pin-truncate.txt" dir))
         (ogent-context-max-item-chars 5))
    (write-region "0123456789" nil tmp)
    (let* ((item (make-ogent-pinned-item :type 'file :path tmp
                                         :label "test" :pinned-at (current-time)))
           (content (ogent-pinned-item-content item)))
      (should (string-prefix-p "01234" content))
      (should (string-match-p "truncated file" content)))))

(ert-deftest ogent-pinned-item-content-file-omits-binary ()
  "File pinned items omit binary content."
  (let* ((dir (ogent-test--provision-store-directory 'context))
         (tmp (expand-file-name "pin-binary.bin" dir)))
    (write-region "abc\0def" nil tmp nil 'silent)
    (let* ((item (make-ogent-pinned-item :type 'file :path tmp
                                         :label "test" :pinned-at (current-time)))
           (content (ogent-pinned-item-content item)))
      (should (string-match-p "binary file omitted" content))
      (should-not (string-match-p "abc" content)))))

(ert-deftest ogent-pinned-item-content-buffer ()
  "Buffer pinned items return buffer contents."
  (let ((buf (generate-new-buffer "*pin-content*")))
    (unwind-protect
        (progn
          (with-current-buffer buf (insert "buffer content"))
          (let ((item (make-ogent-pinned-item :type 'buffer :buffer buf
                                              :label "test" :pinned-at (current-time))))
            (should (string= (ogent-pinned-item-content item) "buffer content"))))
      (kill-buffer buf))))

(ert-deftest ogent-pinned-item-content-region ()
  "Region pinned items return region contents."
  (let ((buf (generate-new-buffer "*pin-region-content*")))
    (unwind-protect
        (with-current-buffer buf
          (insert "aaabbbccc")
          (let* ((start (copy-marker 4))
                 (end (copy-marker 7 t))
                 (item (make-ogent-pinned-item :type 'region :buffer buf
                                               :start-marker start :end-marker end
                                               :label "test" :pinned-at (current-time))))
            (should (string= (ogent-pinned-item-content item) "bbb"))))
      (kill-buffer buf))))

(ert-deftest ogent-pinned-item-content-dead-buffer ()
  "Dead buffer pinned items return nil."
  (let* ((buf (generate-new-buffer "*pin-dead*"))
         (item (make-ogent-pinned-item :type 'buffer :buffer buf
                                       :label "test" :pinned-at (current-time))))
    (kill-buffer buf)
    (should-not (ogent-pinned-item-content item))))

;;; Pinned items valid tests

(ert-deftest ogent-pinned-items-valid-filters-dead ()
  "Valid items list excludes dead buffer items."
  (let* ((live-buf (generate-new-buffer "*pin-valid-live*"))
         (dead-buf (generate-new-buffer "*pin-valid-dead*"))
         (ogent-pinned-context
          (list (make-ogent-pinned-item :type 'buffer :buffer live-buf
                                        :label "live" :pinned-at (current-time))
                (make-ogent-pinned-item :type 'buffer :buffer dead-buf
                                        :label "dead" :pinned-at (current-time)))))
    (kill-buffer dead-buf)
    (unwind-protect
        (let ((valid (ogent-pinned-items-valid)))
          (should (= (length valid) 1))
          (should (string= (ogent-pinned-item-label (car valid)) "live")))
      (kill-buffer live-buf))))

(ert-deftest ogent-pinned-items-valid-file-exists ()
  "Valid items include files that exist."
  (let* ((dir (ogent-test--provision-store-directory 'context))
         (tmp (expand-file-name "valid-test.txt" dir))
         (ogent-pinned-context
          (list (make-ogent-pinned-item :type 'file :path tmp
                                        :label "exists" :pinned-at (current-time))
                (make-ogent-pinned-item :type 'file :path "/no/such/file.txt"
                                        :label "missing" :pinned-at (current-time)))))
    (make-empty-file tmp)
    (let ((valid (ogent-pinned-items-valid)))
      (should (= (length valid) 1))
      (should (string= (ogent-pinned-item-label (car valid)) "exists")))))

;;; Pin file / buffer / region tests

(ert-deftest ogent-pin-file-adds-to-context ()
  "Pinning a file adds it to the pinned context list."
  (let* ((ogent-pinned-context nil)
         (dir (ogent-test--provision-store-directory 'context))
         (tmp (expand-file-name "pin-file-test.txt" dir)))
    (make-empty-file tmp)
    (ogent-pin-file tmp)
    (should (= (length ogent-pinned-context) 1))
    (should (eq (ogent-pinned-item-type (car ogent-pinned-context)) 'file))))

(ert-deftest ogent-pin-file-no-duplicate ()
  "Pinning the same file twice does not duplicate."
  (let* ((ogent-pinned-context nil)
         (dir (ogent-test--provision-store-directory 'context))
         (tmp (expand-file-name "pin-dup-test.txt" dir)))
    (make-empty-file tmp)
    (ogent-pin-file tmp)
    (ogent-pin-file tmp)
    (should (= (length ogent-pinned-context) 1))))

(ert-deftest ogent-pin-buffer-adds-to-context ()
  "Pinning a buffer adds it to the pinned context list."
  (let ((ogent-pinned-context nil)
        (buf (generate-new-buffer "*pin-buf-test*")))
    (unwind-protect
        (progn
          (ogent-pin-buffer buf)
          (should (= (length ogent-pinned-context) 1))
          (should (eq (ogent-pinned-item-type (car ogent-pinned-context)) 'buffer)))
      (kill-buffer buf))))

(ert-deftest ogent-pin-buffer-no-duplicate ()
  "Pinning the same buffer twice does not duplicate."
  (let ((ogent-pinned-context nil)
        (buf (generate-new-buffer "*pin-buf-dup*")))
    (unwind-protect
        (progn
          (ogent-pin-buffer buf)
          (ogent-pin-buffer buf)
          (should (= (length ogent-pinned-context) 1)))
      (kill-buffer buf))))

(ert-deftest ogent-pin-region-adds-to-context ()
  "Pinning a region adds it to the pinned context list."
  (let ((ogent-pinned-context nil)
        (buf (generate-new-buffer "*pin-region-test*")))
    (unwind-protect
        (with-current-buffer buf
          (insert "hello world")
          (ogent-pin-region 1 6 buf)
          (should (= (length ogent-pinned-context) 1))
          (should (eq (ogent-pinned-item-type (car ogent-pinned-context)) 'region)))
      (kill-buffer buf))))

;;; Unpin / unpin-all tests

(ert-deftest ogent-unpin-by-index ()
  "Unpinning by index removes the correct item."
  (let* ((buf1 (generate-new-buffer "*unpin1*"))
         (buf2 (generate-new-buffer "*unpin2*"))
         (ogent-pinned-context
          (list (make-ogent-pinned-item :type 'buffer :buffer buf1
                                        :label "first" :pinned-at (current-time))
                (make-ogent-pinned-item :type 'buffer :buffer buf2
                                        :label "second" :pinned-at (current-time)))))
    (unwind-protect
        (progn
          (ogent-unpin 0)
          (should (= (length ogent-pinned-context) 1))
          (should (string= (ogent-pinned-item-label (car ogent-pinned-context)) "second")))
      (kill-buffer buf1)
      (kill-buffer buf2))))

(ert-deftest ogent-unpin-by-item ()
  "Unpinning by item object removes it."
  (let* ((buf (generate-new-buffer "*unpin-item*"))
         (item (make-ogent-pinned-item :type 'buffer :buffer buf
                                       :label "target" :pinned-at (current-time)))
         (ogent-pinned-context (list item)))
    (unwind-protect
        (progn
          (ogent-unpin item)
          (should (null ogent-pinned-context)))
      (kill-buffer buf))))

(ert-deftest ogent-unpin-region-cleans-markers ()
  "Unpinning a region cleans up markers."
  (let ((buf (generate-new-buffer "*unpin-markers*")))
    (unwind-protect
        (with-current-buffer buf
          (insert "test content")
          (let* ((start (copy-marker 1))
                 (end (copy-marker 5 t))
                 (item (make-ogent-pinned-item :type 'region :buffer buf
                                               :start-marker start :end-marker end
                                               :label "region" :pinned-at (current-time)))
                 (ogent-pinned-context (list item)))
            (ogent-unpin item)
            (should-not (marker-position start))
            (should-not (marker-position end))))
      (kill-buffer buf))))

(ert-deftest ogent-unpin-all-clears-list ()
  "Unpin-all empties the pinned context."
  (let* ((buf (generate-new-buffer "*unpin-all*"))
         (ogent-pinned-context
          (list (make-ogent-pinned-item :type 'buffer :buffer buf
                                        :label "a" :pinned-at (current-time))
                (make-ogent-pinned-item :type 'buffer :buffer buf
                                        :label "b" :pinned-at (current-time)))))
    (unwind-protect
        (progn
          (ogent-unpin-all)
          (should (null ogent-pinned-context)))
      (kill-buffer buf))))

;;; List pinned tests

(ert-deftest ogent-list-pinned-empty ()
  "Listing pinned items when empty shows message."
  (let ((ogent-pinned-context nil))
    ;; Should not error
    (ogent-list-pinned)))

(ert-deftest ogent-list-pinned-with-items ()
  "Listing pinned items creates a help buffer."
  (let* ((buf (generate-new-buffer "*list-pinned*"))
         (ogent-pinned-context
          (list (make-ogent-pinned-item :type 'buffer :buffer buf
                                        :label "test-buf" :pinned-at (current-time)))))
    (unwind-protect
        (progn
          (ogent-list-pinned)
          (let ((help-buf (get-buffer "*ogent-pinned-context*")))
            (when help-buf
              (with-current-buffer help-buf
                (should (string-match-p "test-buf" (buffer-string))))
              (kill-buffer help-buf))))
      (kill-buffer buf))))

;;; Pin DWIM tests

(ert-deftest ogent-pin-dwim-pins-file ()
  "DWIM pins file when buffer visits a file."
  (let* ((ogent-pinned-context nil)
         (dir (ogent-test--provision-store-directory 'context))
         (tmp (expand-file-name "dwim-test.txt" dir)))
    (make-empty-file tmp)
    (let ((buf (find-file-noselect tmp)))
      (unwind-protect
          (with-current-buffer buf
            (ogent-pin-dwim)
            (should (= (length ogent-pinned-context) 1))
            (should (eq (ogent-pinned-item-type (car ogent-pinned-context)) 'file)))
        (kill-buffer buf)))))

(ert-deftest ogent-pin-dwim-pins-buffer ()
  "DWIM pins buffer when no file is associated."
  (let ((ogent-pinned-context nil)
        (buf (generate-new-buffer "*dwim-buffer*")))
    (unwind-protect
        (with-current-buffer buf
          (ogent-pin-dwim)
          (should (= (length ogent-pinned-context) 1))
          (should (eq (ogent-pinned-item-type (car ogent-pinned-context)) 'buffer)))
      (kill-buffer buf))))

;;; Handle and annotation tests

(ert-deftest ogent-context-completion-offers-one-handle-per-heading ()
  "Offer OGENT_ID, else ID, else the title, with the first line of text."
  (with-temp-buffer
    (org-mode)
    (insert "* Named\n:PROPERTIES:\n:ID: plain\n:OGENT_ID: chosen\n:END:\n\n  First.\nSecond.\n"
            "* Identified\n:PROPERTIES:\n:ID: 0f5c\n:END:\n"
            "* Blank ID\n:PROPERTIES:\n:ID:\n:END:\n" (make-string 60 ?x) "\n"
            "* ---\nNo handle.\n"
            "* Last\nSee @")
    (insert "l")
    (pcase-let ((`(,_ ,_ ,handles . ,properties)
                 (ogent-context-completion-at-point)))
      (should (equal handles '("chosen" "0f5c" "blank-id" "last")))
      (should (equal (mapcar (plist-get properties :annotation-function) handles)
                     (list ": First." ""
                           (concat ": " (make-string 50 ?x) "…")
                           ": See @l"))))))

;;; Ancestor elements tests

(ert-deftest ogent-context-ancestor-elements-nested ()
  "Ancestor elements returns parent headlines."
  (skip-unless (>= emacs-major-version 29))
  (with-temp-buffer
    (org-mode)
    (insert "* Parent\n** Child\n*** Grandchild\nContent.\n")
    (goto-char (point-min))
    (let* ((tree (org-element-parse-buffer 'headline))
           (grandchild (org-element-map tree 'headline
                         (lambda (el)
                           (when (string= (org-element-property :raw-value el)
                                          "Grandchild")
                             el))
                         nil t)))
      (when grandchild
        (let ((ancestors (ogent-context--ancestor-elements grandchild)))
          (should (>= (length ancestors) 1)))))))

(ert-deftest ogent-context-ancestor-elements-top-level ()
  "Top-level heading has no ancestors."
  (with-temp-buffer
    (org-mode)
    (insert "* Top Level\nContent.\n")
    (goto-char (point-min))
    (let* ((element (org-element-at-point))
           (ancestors (ogent-context--ancestor-elements element)))
      (should (null ancestors)))))

;;; Buffers to search tests

(ert-deftest ogent-context-buffers-to-search-includes-current ()
  "Buffers to search includes the current buffer."
  (with-temp-buffer
    (org-mode)
    (let ((ogent-context-extra-buffers nil))
      (should (memq (current-buffer) (ogent-context--buffers-to-search))))))

(ert-deftest ogent-context-buffers-to-search-includes-extras ()
  "Buffers to search includes extra buffers."
  (let ((extra (generate-new-buffer "*extra-search*")))
    (unwind-protect
        (with-temp-buffer
          (org-mode)
          (let ((ogent-context-extra-buffers (list extra)))
            (should (memq extra (ogent-context--buffers-to-search)))))
      (kill-buffer extra))))

(ert-deftest ogent-context-buffers-to-search-skips-dead ()
  "Dead extra buffers are excluded from search."
  (let ((dead (generate-new-buffer "*dead-extra*")))
    (kill-buffer dead)
    (with-temp-buffer
      (org-mode)
      (let ((ogent-context-extra-buffers (list dead)))
        (should-not (memq dead (ogent-context--buffers-to-search)))))))

;;; Find in buffer tests

(ert-deftest ogent-context-find-in-buffer-by-slug ()
  "Find in buffer locates heading by slug match."
  (with-temp-buffer
    (org-mode)
    (insert "* My Heading\nContent.\n* Another\nMore.\n")
    (let ((result (ogent-context--find-in-buffer "my-heading" (current-buffer))))
      (should result)
      (should (string= (org-element-property :raw-value result) "My Heading")))))

(ert-deftest ogent-context-find-in-buffer-is-case-insensitive ()
  "Match titles and identifiers in any letter case."
  (with-temp-buffer
    (org-mode)
    (insert "* Alpha Beta\n* Other\n:PROPERTIES:\n:OGENT_ID: Custom-ID\n:END:\n")
    (dolist (case '(("Alpha-Beta" . "Alpha Beta") ("alpha-beta" . "Alpha Beta")
                    ("custom-id" . "Other") ("CUSTOM-ID" . "Other")))
      (should (equal (org-element-property
                      :raw-value (ogent-context--find-in-buffer
                                  (car case) (current-buffer)))
                     (cdr case))))))

(ert-deftest ogent-context-find-in-buffer-follows-edits ()
  "Refresh the index after adding, renaming, moving or removing headings."
  (with-temp-buffer
    (org-mode)
    (insert "* One\n* Two\n")
    (let ((position (lambda (handle)
                      (when-let ((element (ogent-context--find-in-buffer
                                           handle (current-buffer))))
                        (org-element-property :begin element)))))
      (should (= (funcall position "two") 7))
      (goto-char (point-min))
      (insert "* Zero\n")
      (should (= (funcall position "two") 14))
      (should (= (funcall position "zero") 1))
      (re-search-forward "One")
      (replace-match "Two")
      (should (= (funcall position "two") 8))
      (should-not (funcall position "one"))
      (erase-buffer)
      (should-not (funcall position "two")))))

(ert-deftest ogent-context-find-in-buffer-not-found ()
  "Find in buffer returns nil when handle is not present."
  (with-temp-buffer
    (org-mode)
    (insert "* Something Else\nContent.\n")
    (should-not (ogent-context--find-in-buffer "nonexistent" (current-buffer)))))

;;; Completion annotation tests

(ert-deftest ogent-context-completion-annotation-returns-string ()
  "Completion annotation returns a string for a known handle."
  (with-temp-buffer
    (org-mode)
    (insert "* Test Node\nSome annotation content here.\n")
    (let ((annotation (ogent-context--completion-annotation "test-node")))
      (should (stringp annotation)))))

(ert-deftest ogent-context-completion-annotation-unknown ()
  "Completion annotation returns empty string for unknown handle."
  (with-temp-buffer
    (org-mode)
    (insert "* Known\nContent.\n")
    (let ((annotation (ogent-context--completion-annotation "totally-unknown-xyz")))
      (should (stringp annotation))
      (should (string= annotation "")))))

(ert-deftest ogent-context-build-ignores-narrowing ()
  "Narrowing to the subtree or its body does not change the context."
  (with-temp-buffer
    (org-mode)
    (insert "* Parent\nabove\n** Child\nbody @other\n* Other\nelsewhere\n")
    (search-backward "body")
    (let* ((prompt (lambda ()
                     (ogent-context-render-prompt
                      "ask" (ogent-context-build-with-source (current-buffer)))))
           (whole (funcall prompt)))
      (should (string-search "Org Ancestors" whole))
      (org-narrow-to-subtree)
      (should (equal (funcall prompt) whole))
      (narrow-to-region (point) (line-end-position))
      (should (equal (funcall prompt) whole)))))

(ert-deftest ogent-context-pinned-region-survives-narrowing ()
  "A pinned region stays readable, and labeled by its own buffer's lines."
  (with-temp-buffer
    (insert "one\ntwo\nthree\n")
    (let ((ogent-pinned-context nil)
          (source (current-buffer)))
      (narrow-to-region (point-min) (+ 3 (point-min)))
      (with-temp-buffer
        (ogent-pin-region 5 8 source))
      (let ((item (car ogent-pinned-context)))
        (should (equal (ogent-pinned-item-content item) "two"))
        (should (string-suffix-p ":2-2" (ogent-pinned-item-label item)))))))

(ert-deftest ogent-context-source-lines-outside-narrowing ()
  "Rendering a stored source region returns after the source is narrowed."
  (with-temp-buffer
    (insert "one\ntwo\nthree\n")
    (let ((source (ogent-context--build-source-context (current-buffer) 5 8)))
      (narrow-to-region (point-min) (+ 3 (point-min)))
      (should (string-search "(lines 2-2)"
                             (ogent-context--format-source-context source))))))

(ert-deftest ogent-context-pinned-file-limit-counts-characters ()
  "Multibyte files are cut at whole characters, and the cut is announced."
  (let ((file (make-temp-file "ogent-pin"))
        (ogent-context-max-item-chars 100))
    (unwind-protect
        (cl-flet ((content (count)
                    (let ((coding-system-for-write 'utf-8-unix))
                      (with-temp-file file (insert (make-string count ?語))))
                    (ogent-context--file-content file)))
          (should (equal (content 100) (make-string 100 ?語)))
          (dolist (count '(101 134 1000))
            (let ((text (content count)))
              (should (string-prefix-p (concat (make-string 100 ?語) "\n\n[ogent: truncated")
                                       text))
              (should (json-serialize text)))))
      (delete-file file))))

(ert-deftest ogent-context-collect-handles-from-prose ()
  "Handles end at punctuation, and email addresses are not handles."
  (dolist (case '(("- @parser: needs work" "parser")
                  ("(@a, @b) @c." "a" "b" "c")
                  ("mail me@example.com" . nil)
                  ("@codemap-task:how does it work?\n@d"
                   "codemap-task:how does it work?" "d")
                  ("@codemap-task:review @parser"
                   "codemap-task:review" "parser")))
    (should (equal (ogent-context--collect-handles (car case)) (cdr case)))))

(ert-deftest ogent-context-handles-resolve-to-their-own-heading ()
  "Offered handles resolve to the heading they were offered for."
  (with-temp-buffer
    (org-mode)
    (insert "* 中文\n* 日本語\n* Über Größe\n* !!!\n"
            "* Tracked\n:PROPERTIES:\n:ID: 0F5C-abc\n:END:\n")
    (dolist (case '(("日本語" . "日本語") ("über-größe" . "Über Größe")
                    ("0f5c-abc" . "Tracked")))
      (should (equal (ogent-context-node-title
                      (ogent-resolve-handle (car case)))
                     (cdr case))))
    (should-not (ogent-resolve-handle "---"))))

(ert-deftest ogent-context-completion-leaves-following-text ()
  "Completing inside a sentence keeps the space after the handle."
  (with-temp-buffer
    (org-mode)
    (insert "* Details\nsee @det and more")
    (search-backward " and")
    (should-not (plist-get (nthcdr 3 (ogent-context-completion-at-point))
                           :exit-function))))

(provide 'ogent-context-tests)
;;; ogent-context-tests.el ends here
