;;; ogent-ui-engine-fuzz-tests.el --- Streaming properties -*- lexical-binding: t; -*-

;;; Commentary:
;; Compare transcripts produced by pseudo-random streams and request
;; lifecycles with a simple model of what each request should contain.

;;; Code:

(require 'ogent-test-helper)
(require 'ogent-fuzz)
(require 'ogent-ui)
(require 'ogent-zen-tools)

(defconst ogent-ui-engine-fuzz--fragments
  ["*" "**" "* " "*bold*" "\n" "\n" "\n* Heading\n" "\n** Request: fake\n"
   "\n*** Response (m)\n" "word" " " "\t" "3 * 4" "é語😀" "- item\n" ","
   "\n#+begin_src c\n" "\n#+end_src\n" "\n#+BEGIN_example\n" "\n  #+end_example\n"
   "* #+begin_src\n" ":END:\n" "\n:PROPERTIES:\n" "\\n" "\r"
   "#+title: x\n" "@handle" "⏸ "]
  "Building blocks for model text.  Tables are covered separately.")

(defmacro ogent-ui-engine-fuzz--with-engine (&rest body)
  "Run BODY with private request state and without output."
  (declare (indent 0) (debug t))
  `(let ((ogent-ui--request-table (make-hash-table :test #'equal))
         (ogent-ui--request-history nil)
         (ogent-ui-request-timeout 1000)
         (ogent-auto-scroll nil)
         (ogent-ledger-enabled nil)
         (ogent-provider-max-retries 0)
         (ogent-prompt-provider-login-on-access-error nil)
         (ogent-model-registry '((:id "m" :backend b)))
         (ogent-default-model "m")
         (inhibit-message t)
         (message-log-max nil))
     (cl-letf (((symbol-function 'ogent-ui--surface-error) #'ignore)
               ((symbol-function 'ogent-gptel-cancel) #'ignore))
       (with-temp-buffer
         (org-mode)
         ,@body))))

(defun ogent-ui-engine-fuzz--shift (text level &optional block)
  "Return TEXT with LEVEL stars added to each of its Org headings.
Within a block, add a comma instead.  A last line made only of stars is
not a heading yet.  BLOCK is the type of the block open before TEXT.  The
value is a cons of the new text and the type of the block open after it."
  (let* ((extra (make-string level ?*))
         (lines
          (cl-loop
           for (line . more) on (split-string text "\n")
           for word = (car (split-string (string-trim-left line "[ \t]+")
                                         "[ \t\r]"))
           if (string-match-p
               (if more "\\`\\*+\\(?:[ \t]\\|\\'\\)" "\\`\\*+[ \t]") line)
           collect (concat (if block "," extra) line)
           else
           do (cond (block
                     (when (string-equal-ignore-case word
                                                     (concat "#+end_" block))
                       (setq block nil)))
                    ((string-prefix-p "#+begin_" word t)
                     (setq block (substring word (length "#+begin_")))))
           and collect line)))
    (cons (string-join lines "\n") block)))

(defun ogent-ui-engine-fuzz--body (request)
  "Return the untrimmed response text of REQUEST."
  (org-with-wide-buffer
   (goto-char (ogent-ui-request-response-pos request))
   (forward-line 1)
   (buffer-substring-no-properties (point) (ogent-ui-request-marker request))))

;;; Chunking

(ert-deftest ogent-ui-engine-fuzz-chunking-is-invisible ()
  "However a response is split, the transcript is the shifted whole."
  (ogent-fuzz-check
   150
   (lambda ()
     (ogent-fuzz-chunks (ogent-fuzz-text ogent-ui-engine-fuzz--fragments 25)))
   (lambda (chunks)
     (ogent-ui-engine-fuzz--with-engine
       (insert "* Topic\n")
       (goto-char (point-min))
       (let ((request (ogent-ui-prepare-response-block "p" nil '(:id "m"))))
         (dolist (chunk chunks)
           (ogent-ui--append-response request chunk))
         (should (equal (ogent-ui-engine-fuzz--body request)
                        (car (ogent-ui-engine-fuzz--shift
                              (string-join chunks) 3)))))))))

;;; Lifecycle

(cl-defstruct ogent-ui-engine-fuzz-model
  "Expected state of one request.
DONE is its settled transcript, and BLOCK the type of the Org block open
at the end of it.  RAW is the model text since then."
  request callback level (done "") block (raw "") status)

(defun ogent-ui-engine-fuzz--transcript (model)
  "Return MODEL's transcript and the type of the block open at its end."
  (pcase-let ((`(,text . ,block)
               (ogent-ui-engine-fuzz--shift
                (ogent-ui-engine-fuzz-model-raw model)
                (ogent-ui-engine-fuzz-model-level model)
                (ogent-ui-engine-fuzz-model-block model))))
    (cons (concat (ogent-ui-engine-fuzz-model-done model) text) block)))

(defun ogent-ui-engine-fuzz--settle (model suffix)
  "Move MODEL's raw text into its settled transcript, followed by SUFFIX."
  (pcase-let ((`(,text . ,block) (ogent-ui-engine-fuzz--transcript model)))
    (setf (ogent-ui-engine-fuzz-model-done model) (concat text suffix)
          (ogent-ui-engine-fuzz-model-block model) block
          (ogent-ui-engine-fuzz-model-raw model) "")))

(defun ogent-ui-engine-fuzz--outside-requests ()
  "Return the buffer text that belongs to no Request subtree."
  (let ((text (org-with-wide-buffer
               (buffer-substring-no-properties (point-min) (point-max)))))
    (with-temp-buffer
      (insert text)
      (goto-char (point-min))
      (while (re-search-forward "^\\(\\*+\\) Request: " nil t)
        (let ((start (match-beginning 0))
              (level (length (match-string 1))))
          (delete-region start (or (ogent-ui--next-heading-at-or-above level nil)
                                   (point-max)))))
      (buffer-string))))

(defun ogent-ui-engine-fuzz--lifecycle-step ()
  "Return one pseudo-random step of a request lifecycle."
  (let ((index (ogent-fuzz-int 3)))
    (pcase (ogent-fuzz-int 14)
      ((or 0 1) (list 'open (ogent-fuzz-pick ["Topic" "Child"])))
      ((or 2 3 4 5) (list 'text index
                          (ogent-fuzz-text ogent-ui-engine-fuzz--fragments 5)))
      (6 (list 'reasoning index))
      (7 (list 'tool index (ogent-fuzz-text ogent-ui-engine-fuzz--fragments 5)))
      (8 (list 'narrow (ogent-fuzz-pick ["alpha" "omega"])))
      (9 (list 'widen))
      (10 (list 'edit (ogent-fuzz-pick ["alpha" "omega"])))
      (11 (list 'logbook index))
      (_ (list 'finish index
               (ogent-fuzz-pick [done error abort timeout pause]))))))

(defun ogent-ui-engine-fuzz--run-lifecycle (steps)
  "Run STEPS against the engine and check it against the model throughout."
  (ogent-ui-engine-fuzz--with-engine
    (insert "* Topic\nalpha\n** Child\nchild\n* Other\nomega\n")
    (let* ((outside (buffer-string))
           (models nil)
           (finished nil)
           (resumed nil)
           (ogent-after-request-hook
            (list (lambda (context) (push (plist-get context :n) finished)))))
      (cl-letf (((symbol-function 'ogent-ui--send-snapshot)
                 (lambda (_request prompt &rest _) (push prompt resumed))))
        (cl-labels
            ((model (index) (nth index (reverse models)))
             (send (index payload &optional info)
               (when (model index)
                 (funcall (ogent-ui-engine-fuzz-model-callback (model index))
                          payload (or info '(:stream t)))))
             (live (index)
               (and (model index)
                    (not (ogent-ui-engine-fuzz-model-status (model index)))
                    (model index)))
             (finish (index status suffix)
               (ogent-ui-engine-fuzz--settle (model index) suffix)
               (setf (ogent-ui-engine-fuzz-model-status (model index)) status)))
          (dolist (step steps)
            (pcase step
              (`(open ,parent)
               (when (length< models 3)
                 (widen)
                 (goto-char (point-min))
                 (re-search-forward (format "^\\*+ %s$" parent))
                 (let* ((n (length models))
                        (request (ogent-ui-prepare-response-block
                                  (format "prompt-%d" n) (list :n n)
                                  '(:id "m" :backend b))))
                   (push (make-ogent-ui-engine-fuzz-model
                          :request request
                          :callback (ogent-ui--make-callback
                                     (ogent-ui-request-id request))
                          :level (ogent-ui-request-response-heading-level request))
                         models))))
              (`(text ,index ,text)
               (when-let ((model (live index)))
                 (cl-callf concat (ogent-ui-engine-fuzz-model-raw model) text))
               (send index text))
              (`(reasoning ,index)
               (send index '(reasoning . "thought"))
               (send index '(reasoning . t)))
              (`(tool ,index ,result)
               (when-let ((model (live index)))
                 (ogent-ui-engine-fuzz--settle model "")
                 (let ((text (ogent-ui-engine-fuzz-model-done model)))
                   ;; The source blocks in the drawer end an open one.  So does
                   ;; an untitled heading, made of the stars before the drawer.
                   (when (or (string-equal-ignore-case (or (ogent-ui-engine-fuzz-model-block model) "") "src")
                             (string-match-p "\\(?:\\`\\|\n\\)\\*+\\'" text))
                     (setf (ogent-ui-engine-fuzz-model-block model) nil))
                   (setf (ogent-ui-engine-fuzz-model-done model)
                         (concat text
                                 (unless (string-match-p "\\(?:\\`\\|\n\\)\\'" text)
                                   "\n")
                                 "<tool>\n"))))
               (send index `(tool-result (:name "read-file" :args (:path ,result)
                                                :result ,result))))
              (`(narrow ,anchor)
               (widen)
               (goto-char (point-min))
               (re-search-forward (concat "^" anchor))
               (narrow-to-region (line-beginning-position) (line-end-position)))
              ('(widen) (widen))
              (`(edit ,anchor)
               (widen)
               (goto-char (point-min))
               (re-search-forward (concat "^" anchor))
               (insert "+note\n* Aside\ntext")
               (setq outside (replace-regexp-in-string
                              (concat "^" anchor) (concat anchor "+note\n* Aside\ntext")
                              outside t t)))
              (`(logbook ,index)
               (when (model index)
                 (org-with-wide-buffer
                  (goto-char (ogent-ui-request-block-start
                              (ogent-ui-engine-fuzz-model-request (model index))))
                  (insert ":LOGBOOK:\n:END:\n"))))
              (`(finish ,index ,how)
               (when-let* ((model (live index))
                           (request (ogent-ui-engine-fuzz-model-request model)))
                 (pcase how
                   ('done (finish index 'done "") (send index t))
                   ('error
                    (finish index 'error "\n#+begin_quote ogent-error\nE\n,* x\n#+end_quote\n")
                    (send index nil '(:error "E\n* x")))
                   ('abort
                    (finish index 'aborted "\n#+begin_quote ogent-cancelled\nRequest aborted by user\n#+end_quote\n")
                    (ogent-ui--abort-request request))
                   ('timeout
                    (finish index 'error "\n#+begin_quote ogent-error\nRequest timed out after 1000s of inactivity\n#+end_quote\n")
                    (ogent-ui--watchdog-timeout (ogent-ui-request-id request)))
                   ('pause
                    (finish index 'paused "\n")
                    (ogent-ui--pause-request request)
                    (ogent-ui--resume-request request)
                    (let ((partial (ogent-ui-request-paused-response request)))
                      (should (string-search (or partial "[No partial")
                                             (car resumed)))))))
               ;; Payloads that arrive after the end are ignored.
               (send index "late")
               (send index t)))
            ;; Invariants after every step.
            (should (equal (ogent-ui-engine-fuzz--outside-requests) outside))
            (should (= (hash-table-count ogent-ui--request-table)
                       (cl-count nil models
                                 :key #'ogent-ui-engine-fuzz-model-status)))
            (cl-loop
             for model in (reverse models)
             for n from 0
             for request = (ogent-ui-engine-fuzz-model-request model)
             for status = (ogent-ui-engine-fuzz-model-status model)
             do
             (should (equal (replace-regexp-in-string
                             "^:TOOL:\n\\(?:.*\n\\)*?:END:\n" "<tool>\n"
                             (ogent-ui-engine-fuzz--body request))
                            (car (ogent-ui-engine-fuzz--transcript model))))
             (org-with-wide-buffer
              (goto-char (ogent-ui-request-request-heading-pos request))
              (should (looking-at-p (format "\\*+ Request: prompt-%d$" n)))
              (goto-char (ogent-ui-request-response-pos request))
              (should (looking-at-p "\\*+ Response (m)$"))
              (goto-char (ogent-ui-request-block-start request))
              (should (looking-at-p "#\\+begin_src text :model m"))
              (when status
                (should (looking-at-p
                         (format ".*:status %s\\b"
                                 (if (eq status 'paused) 'done status))))))
             (should (eq (and status t) (ogent-ui-request-closed request)))
             (should (eq (not status)
                         (timerp (ogent-ui-request-watchdog request))))
             (should (= (cl-count n finished)
                        (if (memq status '(nil paused)) 0 1))))))))))

(ert-deftest ogent-ui-engine-fuzz-lifecycles-match-model ()
  "Interleaved requests keep their own text, markers, timers and hooks."
  (ogent-fuzz-check
   60
   (lambda ()
     (cons '(open "Topic")
           (ogent-fuzz-list 30 #'ogent-ui-engine-fuzz--lifecycle-step)))
   #'ogent-ui-engine-fuzz--run-lifecycle))

;;; Finished responses

(ert-deftest ogent-ui-engine-fuzz-closing-only-pads-tables ()
  "Closing pads table cells and changes nothing else."
  (ogent-fuzz-check
   60
   (lambda ()
     (ogent-fuzz-list
      8 (lambda ()
          (ogent-fuzz-pick
           ["|a|b|\n|longer cell|x|\n" "|---+---|\n" "| 語 | é |\n" "|\n"
            "#+begin_src sh\nx \\\n  | y\n#+end_src\n"
            "#+begin_example\n|a|bc|\n#+end_example\n" "text | more\n" "\n"
            "  |indented|t|\n" "- item\n  |a|b|\n"]))))
   (lambda (blocks)
     (ogent-ui-engine-fuzz--with-engine
       (insert "* Topic\n* Other\n|keep|this|\n")
       (goto-char (point-min))
       (let* ((request (ogent-ui-prepare-response-block "p" nil '(:id "m")))
              (closed 0)
              (ogent-after-request-hook (list (lambda (_) (cl-incf closed))))
              ;; Alignment may add spaces, rules and missing empty cells.
              (squeeze (lambda (text)
                         (replace-regexp-in-string "[ |+-]+" "" text))))
         (ogent-ui--append-response request (string-join blocks))
         (ogent-ui--close-response request)
         (should (= closed 1))
         (should (string-suffix-p "* Other\n|keep|this|\n" (buffer-string)))
         (let ((body (ogent-ui-engine-fuzz--body request)))
           (should (equal (funcall squeeze body)
                          (funcall squeeze (string-join blocks))))
           (should (= (cl-count "#+begin_src sh\nx \\\n  | y\n#+end_src\n" blocks
                                :test #'equal)
                      (cl-count "x \\\n  | y" (split-string body "#\\+\\(?:begin_src sh\\|end_src\\)" t "\n")
                                :test #'equal)))))))))

(ert-deftest ogent-ui-engine-fuzz-history-replays-finished-exchanges ()
  "History holds exactly the finished exchanges, as they were written."
  (ogent-fuzz-check
   50
   (lambda ()
     (ogent-fuzz-list
      6 (lambda ()
          (list (ogent-fuzz-text ogent-ui-engine-fuzz--fragments 12)
                (ogent-fuzz-text ogent-ui-engine-fuzz--fragments 12)
                (ogent-fuzz-pick [nil nil "HTTP 500"])))))
   (lambda (exchanges)
     (ogent-ui-engine-fuzz--with-engine
       (insert "* Topic\n")
       (let (expected)
         (pcase-dolist (`(,prompt ,response ,failure) exchanges)
           ;; The send path trims prompts before storing them.
           (let ((prompt (concat "ask " (string-trim prompt))))
             (goto-char (point-min))
             (let ((request (ogent-ui-prepare-response-block prompt nil '(:id "m"))))
               (ogent-ui--append-response request response)
               (ogent-ui--close-response request failure)
               (let ((body (string-trim
                            (car (ogent-ui-engine-fuzz--shift response 3)))))
                 (unless (or failure (string-empty-p body))
                   (setq expected (append expected
                                          (list (string-trim prompt) body))))))))
         (should (equal (ogent-ui--conversation-history
                         (current-buffer) (point-max) "m")
                        expected)))))))

;;; Tool drawers

(ert-deftest ogent-ui-engine-fuzz-drawers-return-what-they-store ()
  "Tool output reads back unchanged, inserted whole or streamed."
  (ogent-fuzz-check
   80
   (lambda ()
     (ogent-fuzz-chunks (ogent-fuzz-text ogent-ui-engine-fuzz--fragments 15)))
   (lambda (chunks)
     (let* ((text (string-join chunks))
            (args (list :command text)))
       (dolist (streamed '(nil t))
         (ogent-ui-engine-fuzz--with-engine
           (insert "* Topic\n")
           (if (not streamed)
               (ogent-ui--insert-tool-drawer "bash" args text)
             (let ((drawer (ogent-ui--insert-streaming-drawer "bash" args)))
               (dolist (chunk chunks)
                 (ogent-ui--streaming-drawer-append drawer chunk))
               (ogent-ui--streaming-drawer-finalize drawer 'success)
               (ogent-ui--streaming-drawer-cleanup drawer)
               (goto-char (point-max))))
           (insert "after\n")
           (let ((records (ogent-zen--parse-inline-tool-drawers
                           (point-min) (point-max)))
                 (headings (org-element-map (org-element-parse-buffer 'headline)
                               'headline #'identity)))
             (should (= (length records) 1))
             (should (= (length headings) 1))
             (should (equal (plist-get (car records) :result)
                            (string-trim-right text)))
             (should (equal (read (plist-get (car records) :args)) args))
             (should (string-suffix-p "\n:END:\nafter\n" (buffer-string))))))))))

(provide 'ogent-ui-engine-fuzz-tests)
;;; ogent-ui-engine-fuzz-tests.el ends here
