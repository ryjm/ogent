;;; ogent-context-fuzz-tests.el --- Context assembly properties -*- lexical-binding: t; -*-

;;; Commentary:
;; Build prompts from pseudo-random, often malformed Org documents and pins.

;;; Code:

(require 'ogent-test-helper)
(require 'ogent-fuzz)
(require 'ogent-context)
(require 'ogent-org-compat)

(defun ogent-context-fuzz--line ()
  "Return a pseudo-random line of an Org document."
  (pcase (ogent-fuzz-int 5)
    ((or 0 1)
     (concat (make-string (1+ (ogent-fuzz-int (ogent-fuzz-pick [2 4 12]))) ?*)
             " "
             (ogent-fuzz-pick
              ["Parser" "Parser" "TODO Build it" "Über Größe" "日本語" "!!!" ""
               "A [[link][b]] :tag:" "*bold*" "two  words" "COMMENT x"])))
    (2 (ogent-fuzz-pick
        [":PROPERTIES:" ":OGENT_ID: Custom-1" ":ID: 0F5C-abc" ":END:"
         ":OGENT_ID:" ":LOGBOOK:" "SCHEDULED: <2026-12-24 Thu>" ":orphan: x"]))
    (3 (ogent-fuzz-pick
        ["#+begin_src c" "#+end_src" "#+begin_quote" "#+end_quote" "| a | b |"
         "#+begin_src" ",* escaped" "\t- item" "%%(diary)" "[fn:1] note"]))
    (_ (ogent-fuzz-pick
        ["text" "" "see @parser: soon" "@custom-1 and @0f5c-abc" "@missing"
         "me@example.com" "@日本語" "(@two-words)" "é \0"]))))

(defun ogent-context-fuzz--document ()
  "Return the lines of a pseudo-random Org document."
  (ogent-fuzz-list 25 #'ogent-context-fuzz--line))

(defun ogent-context-fuzz--prompt ()
  "Return the prompt rendered for point in the current buffer."
  (let ((context (ogent-context-build-with-source (current-buffer))))
    (cons (plist-get context :root)
          (ogent-context-render-prompt "ask" context))))

(ert-deftest ogent-context-fuzz-prompts-cover-any-document ()
  "Check context at every line without disturbing the buffer."
  (let ((ogent-pinned-context nil)
        (ogent-context-excluded-handles nil))
    (ogent-fuzz-check
     60
     #'ogent-context-fuzz--document
     (lambda (lines)
       (with-temp-buffer
         (org-mode)
         (insert (string-join lines "\n"))
         (let ((text (buffer-string)))
           (set-buffer-modified-p nil)
           (goto-char (point-min))
           (while (not (eobp))
             (let* ((point (point))
                    (heading (ignore-errors (org-back-to-heading t) (point)))
                    (_ (goto-char point))
                    (whole (ogent-context-fuzz--prompt)))
               (should (eq (and heading t) (and (car whole) t)))
               (should (json-serialize (cdr whole)))
               (when heading
                 (should (= heading (ogent-context-node-begin (car whole))))
                 (should (equal (ogent-context-node-title (car whole))
                                (save-excursion
                                  (goto-char heading)
                                  (org-element-property
                                   :raw-value (org-element-at-point)))))
                 ;; Narrowing never changes what is sent.
                 (save-restriction
                   (narrow-to-region point (line-end-position))
                   (should (equal (cdr (ogent-context-fuzz--prompt)) (cdr whole)))
                   (should (= (point-min) point))))
               (should (= (point) point)))
             (forward-line 1))
           (should (equal (buffer-string) text))
           (should-not (buffer-modified-p))))))))

(ert-deftest ogent-context-fuzz-task-preserves-next-handle ()
  "Keep the handle after a codemap task and trim the separating space."
  (ogent-fuzz-check
   60
   (lambda ()
     (vector (ogent-fuzz-pick ["review" "find the parser" "日本語"])
             (ogent-fuzz-pick [" " "  " "\t" " \t " "\n"])
             (ogent-fuzz-pick ["parser" "custom-1" "two_words" "日本語"])))
   (pcase-lambda (`[,task ,space ,handle])
     (let ((text (concat "me@example.com @codemap-task:" task space
                         "@" handle ": see @" handle)))
       (should (equal (ogent-context--collect-handles text)
                      (list (concat "codemap-task:" task) handle)))))))

(defun ogent-context-fuzz--names-p (handle headline)
  "Return non-nil when HANDLE names HEADLINE by identifier or title."
  (let ((slug (ogent-context--slug handle)))
    (or (seq-some (lambda (property)
                    (when-let ((id (org-entry-get
                                    (org-element-property :begin headline)
                                    property)))
                      (string-equal-ignore-case id handle)))
                  '("OGENT_ID" "ID"))
        (and (not (string-empty-p slug))
             (equal slug (ogent-context--slug
                          (or (org-element-property :raw-value headline) "")))))))

(ert-deftest ogent-context-fuzz-handles-resolve-to-first-match ()
  "Compare each handle lookup with a direct scan of all headings."
  (ogent-fuzz-check
   80
   #'ogent-context-fuzz--document
   (lambda (lines)
     (with-temp-buffer
       (org-mode)
       (insert (string-join lines "\n"))
       (let* ((elements (org-element-map (org-element-parse-buffer 'headline)
                            'headline #'identity))
              (offered (mapcar (lambda (entry) (plist-get entry :handle))
                               (ogent-context--collect-all-handles))))
         (dolist (handle (append '("parser" "PARSER" "custom-1" "0f5c-abc" "日本語"
                                   "two-words" "missing" "-" "über-größe")
                                 offered))
           (let ((expected (seq-find
                            (lambda (element)
                              (ogent-context-fuzz--names-p handle element))
                            elements))
                 (node (ogent-resolve-handle handle)))
             (should (equal (and node (ogent-context-node-begin node))
                            (and expected
                                 (org-element-property :begin expected))))
             (when (member handle offered)
               (should node)))))))))

(ert-deftest ogent-context-fuzz-limits-hold-at-every-boundary ()
  "Keep items whole up to the limit and mark any truncation."
  (let ((file (make-temp-file "ogent-pin")))
    (unwind-protect
        (ogent-fuzz-check
         120
         (lambda ()
           (list (ogent-fuzz-text ["a" "é" "語" "😀" "\n" "bc"] 60)
                 (1+ (ogent-fuzz-int 40))))
         (pcase-lambda (`(,text ,limit))
           (when limit
             (let ((ogent-context-max-item-chars limit)
                   (coding-system-for-write 'utf-8-unix)
                   (coding-system-for-read 'utf-8-unix))
               (with-temp-file file (insert text))
               (dolist (result
                        (list (ogent-context--file-content file)
                              (with-temp-buffer
                                (insert text)
                                (ogent-pinned-item-content
                                 (make-ogent-pinned-item
                                  :type 'buffer :buffer (current-buffer))))))
                 (if (<= (length text) limit)
                     (should (equal result text))
                   (should (string-prefix-p
                            (concat (substring text 0 limit)
                                    "\n\n[ogent: truncated")
                            result))))))))
      (delete-file file))))

(ert-deftest ogent-context-fuzz-pins-follow-their-text ()
  "Check that pins track edits and stale pins leave prompts usable."
  (ogent-fuzz-check
   80
   (lambda ()
     (ogent-fuzz-list
      15 (lambda ()
           (list (ogent-fuzz-pick
                  [pin insert insert delete narrow widen pin-buffer kill unpin])
                 (ogent-fuzz-int 1000) (ogent-fuzz-int 1000)))))
   (lambda (steps)
     (let ((ogent-pinned-context nil)
           (inhibit-message t)
           (buffer (generate-new-buffer " *ogent-fuzz-pins*")))
       (unwind-protect
           (progn
             (with-current-buffer buffer (insert "<one> <two> <three>"))
             (pcase-dolist (`(,step ,a ,b) steps)
               (when (buffer-live-p buffer)
                 (with-current-buffer buffer
                   (let* ((spot (lambda (n) (+ (point-min)
                                               (% n (1+ (- (point-max) (point-min)))))))
                          (start (min (funcall spot a) (funcall spot b)))
                          (end (max (funcall spot a) (funcall spot b))))
                     (pcase step
                       ('pin (let ((expected (buffer-substring start end)))
                               (with-temp-buffer
                                 (ogent-pin-region start end buffer))
                               (should (equal (ogent-pinned-item-content
                                               (car ogent-pinned-context))
                                              expected))))
                       ('pin-buffer (ogent-pin-buffer buffer))
                       ('insert (goto-char start) (insert "+"))
                       ('delete (delete-region start end))
                       ('narrow (narrow-to-region start end))
                       ('widen (widen))
                       ('kill (kill-buffer buffer))
                       ('unpin (ogent-unpin 0))))))
               (dolist (item ogent-pinned-context)
                 (when (and (buffer-live-p buffer)
                            (eq (ogent-pinned-item-type item) 'region))
                   (should (equal (ogent-pinned-item-content item)
                                  (with-current-buffer buffer
                                    (org-with-wide-buffer
                                     (buffer-substring
                                      (ogent-pinned-item-start-marker item)
                                      (ogent-pinned-item-end-marker item))))))))
               (let ((valid (ogent-pinned-items-valid)))
                 (should (= (length valid)
                            (if (buffer-live-p buffer)
                                (length ogent-pinned-context)
                              0)))
                 ;; Render stale pins too: a pin can die after validation.
                 (dolist (pinned (list valid ogent-pinned-context))
                   (should (json-serialize
                            (ogent-context-render-prompt
                             "ask" (list :pinned pinned))))))))
         (when (buffer-live-p buffer) (kill-buffer buffer)))))))

(ert-deftest ogent-context-fuzz-org-capture-shim-is-transparent ()
  "Verify that repeated installation preserves Org capture calls."
  (let ((symbol (make-symbol "capture")))
    (fset symbol (lambda (&rest args)
                   (cons (boundp 'org-capture-templates-contexts) args)))
    (dotimes (_ 3) (ogent--advise-org-capture-contexts symbol))
    (ogent-fuzz-check
     20
     (lambda () (ogent-fuzz-list 5 (lambda () (ogent-fuzz-int 9))))
     (lambda (args)
       (let ((org-capture-templates-contexts args))
         (should (equal (apply symbol args) (cons t args)))
         (should (equal org-capture-templates-contexts args)))))
    (let ((advised 0))
      (advice-mapc (lambda (&rest _) (cl-incf advised)) symbol)
      (should (= advised 1)))))

(provide 'ogent-context-fuzz-tests)
;;; ogent-context-fuzz-tests.el ends here
