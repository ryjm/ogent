;;; ogent-ui-engine-tests.el --- Streaming engine regressions -*- lexical-binding: t; -*-

;;; Commentary:
;; Drive real request structs and gptel-shaped callback payloads through the
;; streaming engine and assert on the resulting transcript.

;;; Code:

(require 'ogent-test-helper)
(require 'ogent-ui)

(defun ogent-ui-engine-tests--call (text function)
  "Call FUNCTION with a live request in an Org buffer containing TEXT.
Point starts on the first heading, which becomes the request's parent."
  (let ((ogent-ui--request-table (make-hash-table :test #'equal))
        (ogent-ui--request-history nil)
        (ogent-ui--error-history nil)
        (ogent-ui-request-timeout nil)
        (ogent-auto-scroll nil)
        (ogent-ledger-enabled nil)
        (ogent-provider-max-retries 0)
        (ogent-model-registry '((:id "m" :backend b)))
        (ogent-default-model "m"))
    ;; Temporary buffers can suppress kill hooks.  Exercise real teardown.
    (let ((buffer (generate-new-buffer " *ogent-engine-test*")))
      (unwind-protect
          (with-current-buffer buffer
            (org-mode)
            (insert text)
            (goto-char (point-min))
            (funcall function
                     (ogent-ui-prepare-response-block
                      "question" nil '(:id "m" :backend b))))
        (when (buffer-live-p buffer) (kill-buffer buffer))))))

(ert-deftest ogent-ui-engine-callback-outcomes ()
  "Accept curl's Continue status and defer truncation until the answer."
  (should (eq (ogent-ui--callback-outcome "ok" '(:http-status 100)) 'done))
  (should (eq (ogent-ui--callback-outcome "ok" '(:http-status "100 Continue" :stream t))
              'intermediate))
  (let ((info '(:stop-reason "MAX_TOKENS")))
    (should (eq (ogent-ui--callback-outcome '(reasoning . t) info) 'intermediate))
    (should (eq (ogent-ui--callback-outcome t info) 'truncated))))

(ert-deftest ogent-ui-engine-reasoning-payload-keeps-request-open ()
  "Keep the request open until the answer follows the reasoning."
  (ogent-ui-engine-tests--call
   "* Topic\n"
   (lambda (request)
     (let ((callback (ogent-ui--make-callback (ogent-ui-request-id request))))
       (funcall callback '(reasoning . "thinking") '(:stream t))
       (funcall callback '(reasoning . t) '(:stream t))
       (should-not (ogent-ui-request-closed request))
       (funcall callback "The answer." '(:stream t))
       (funcall callback t '(:stream t))
       (should (eq (ogent-ui-request-status request) 'done))
       (should (equal (ogent-ui--response-body-text request) "The answer."))))))

(ert-deftest ogent-ui-engine-reasoning-preserves-result-batches ()
  "Render each blank-ID slot once per batch and retain replay warnings."
  (ogent-ui-engine-tests--call
   "* Topic\n"
   (lambda (request)
     (let* ((id (ogent-ui-request-id request))
            (callback (ogent-ui--make-callback id request))
            (entry '(:name "bash" :id " " :args (:command "x") :result "ok")))
       (dotimes (_ 2)
         ;; Each fresh list is an unannounced round with two equal calls.
         (let ((batch (list 'tool-result entry (copy-tree entry))))
           (funcall callback batch nil)
           (funcall callback '(reasoning . "thinking") '(:stream t))
           (funcall callback batch nil)))
       (should (= 4 (how-many "^:TOOL:$" (point-min) (point-max))))
       (should (ogent-ui--replay-warning request))
       (should-not (ogent-ui-request-closed request))
       (funcall callback t '(:stream t))
       (should (eq (ogent-ui-request-status request) 'done))))))

(ert-deftest ogent-ui-engine-gptel-abort-is-not-completion ()
  "Preserve partial text when `gptel-abort' stops a request."
  (ogent-ui-engine-tests--call
   "* Topic\n"
   (lambda (request)
     (let ((callback (ogent-ui--make-callback (ogent-ui-request-id request))))
       (funcall callback "partial" '(:stream t))
       (funcall callback 'abort '(:stream t))
       (should (eq (ogent-ui-request-status request) 'aborted))
       (should (string-prefix-p "partial"
                                (ogent-ui--response-body-text request)))))))

(ert-deftest ogent-ui-engine-deleted-response-rejects-late-chunks ()
  "Keep late chunks out of the next heading after subtree deletion."
  (ogent-ui-engine-tests--call
   "* Topic\n* Neighbor\nkeep me\n"
   (lambda (request)
     (ogent-ui--append-response request "partial")
     (should (equal (ogent-ui--response-body-text request) "partial"))
     (goto-char (ogent-ui-request-response-pos request))
     (org-end-of-subtree t t)
     (delete-region (ogent-ui-request-response-pos request) (point))
     (should (looking-at-p "\\* Neighbor"))
     (let* ((before (buffer-string))
            (cancelled 0)
            (closed 0)
            (ogent-after-request-hook (list (lambda (_) (cl-incf closed))))
            (callback (ogent-ui--make-callback (ogent-ui-request-id request))))
       (cl-letf (((symbol-function 'ogent-gptel-cancel)
                  (lambda (&rest _)
                    (cl-incf cancelled)
                    (funcall callback 'abort '(:stream t)))))
         (ogent-ui--append-response request "late")
         (funcall callback t nil))
       (should (= cancelled 1))
       (should (= closed 1))
       (should (ogent-ui-request-closed request))
       (should (eq (ogent-ui-request-status request) 'aborted))
       (should (equal before (buffer-string)))))))

(ert-deftest ogent-ui-engine-demoted-response-keeps-unshifted-headings ()
  "Keep streaming through changes to the outline level."
  (ogent-ui-engine-tests--call
   "* Topic\n"
   (lambda (request)
     (let ((ogent-shift-response-headings nil))
       (goto-char (ogent-ui-request-response-pos request))
       (org-demote)
       (ogent-ui--append-response request "* Heading\n")
       (ogent-ui--append-response request "body")
       (should (equal (ogent-ui--response-body-text request) "* Heading\nbody"))))))

(ert-deftest ogent-ui-engine-terminal-callback-rejects-crossed-marker ()
  "Abort when the response marker reaches another member's heading."
  (ogent-ui-engine-tests--call
   "* Topic\n"
   (lambda (request)
     (let ((sibling (ogent-ui--append-response-headline
                     (ogent-ui--request-block request) '(:id "other"))))
       (set-marker (ogent-ui-request-marker request) (plist-get sibling :response-pos))
       (cl-letf (((symbol-function 'ogent-gptel-cancel) #'ignore))
         (funcall (ogent-ui--make-callback (ogent-ui-request-id request)) t nil))
       (should (eq (ogent-ui-request-status request) 'aborted))))))

(ert-deftest ogent-ui-engine-kill-settles-active-request ()
  "Cancel the watchdog and settle the request without a final callback."
  (ogent-ui-engine-tests--call
   "* Topic\n"
   (lambda (request)
     (let ((ogent-ui-request-timeout 60))
       (ogent-ui--start-watchdog request))
     (let ((timer (ogent-ui-request-watchdog request)))
       (should (memq timer timer-list))
       (fundamental-mode)
       (cl-letf (((symbol-function 'ogent-gptel-cancel) #'ignore))
         (kill-buffer (current-buffer)))
       (should-not (memq timer timer-list))
       (should-not (ogent-ui-request-watchdog request))
       (should-not (gethash (ogent-ui-request-id request) ogent-ui--request-table))
       (should (ogent-ui-request-closed request))
       (should (eq (ogent-ui-request-status request) 'aborted))))))

(ert-deftest ogent-ui-engine-unsuccessful-streams-never-report-success ()
  "Reject failed, aborted and truncated streams even with a final sentinel."
  (pcase-dolist (`(,final ,info ,status)
                 '((nil (:stream t) error)
                   (t (:stream t :status failed) error)
                   (t (:stream t :aborted t) aborted)
                   (t (:stream t :finish-reason "length") error)))
    (ogent-ui-engine-tests--call
     "* Topic\n"
     (lambda (request)
       (let ((callback (ogent-ui--make-callback (ogent-ui-request-id request)))
             flashes)
         (cl-letf (((symbol-function 'ogent-ui--surface-error) #'ignore)
                   ((symbol-function 'ogent-theme-flash)
                    (lambda (kind &rest _) (push kind flashes))))
           (funcall callback "partial" '(:stream t))
           (funcall callback final info))
         (should (ogent-ui-request-closed request))
         (should (eq (ogent-ui-request-status request) status))
         (should-not (memq 'success flashes)))))))

(ert-deftest ogent-ui-engine-heading-shift-ignores-chunk-boundaries ()
  "Shift stars split across chunks only when they start a heading."
  (dolist (case '((("*" "bold" "*" " text") . "*bold* text")
                  (("**" "x" "**" "\n") . "**x**")
                  (("3 " "* 4 = 12") . "3 * 4 = 12")
                  (("*" "*" " Heading\n" "body") . "***** Heading\nbody")
                  (("one\n*" " Two") . "one\n**** Two")))
    (ogent-ui-engine-tests--call
     "* Topic\n"
     (lambda (request)
       (dolist (chunk (car case))
         (ogent-ui--append-response request chunk))
       (should (equal (ogent-ui--response-body-text request) (cdr case)))))))

(ert-deftest ogent-ui-engine-streams-outside-a-narrowed-region ()
  "Update the transcript even when narrowed to another subtree."
  (ogent-ui-engine-tests--call
   "* Topic\nalpha\n* Other\nbeta\n"
   (lambda (request)
     (ogent-ui--append-response request "one ")
     (goto-char (point-min))
     (search-forward "beta")
     (narrow-to-region (line-beginning-position) (line-end-position))
     (let ((callback (ogent-ui--make-callback (ogent-ui-request-id request))))
       (funcall callback "two" '(:stream t))
       (funcall callback '(tool-result (:name "read-file" :args nil :result "R"))
                '(:stream t))
       (funcall callback t '(:stream t)))
     (should (equal (buffer-string) "beta"))
     (should (string-prefix-p "one two\n:TOOL:"
                              (ogent-ui--response-body-text request)))
     (widen)
     (goto-char (ogent-ui-request-block-start request))
     (should (looking-at-p "#\\+begin_src text .*:status done")))))

(ert-deftest ogent-ui-engine-finalizes-outside-narrowed-subtree ()
  "Keep streamed text and Zen metadata under the original heading."
  (ogent-ui-engine-tests--call
   "* Topic\nalpha\n* Other\nbeta\n"
   (lambda (request)
     (setf (ogent-ui-request-context request) '(:zen-run t))
     (goto-char (point-min))
     (search-forward "* Other")
     (org-narrow-to-subtree)
     (let ((other (buffer-string)))
       (cl-letf (((symbol-function 'ogent-zen-store-result-title)
                  (lambda (pos)
                    (goto-char pos)
                    (org-entry-put (point) "OGENT_RESULT" "finished"))))
         (ogent-ui--append-response request "new answer")
         (ogent-ui--close-response request))
       (should (buffer-narrowed-p))
       (should (equal other (buffer-string))))
     (widen)
     (should (equal (ogent-ui--response-body-text request) "new answer"))
     (goto-char (ogent-ui-request-request-heading-pos request))
     (should (equal (org-entry-get (point) "OGENT_RESULT") "finished")))))

(ert-deftest ogent-ui-engine-close-survives-ledger-error ()
  "Finish bookkeeping and run hooks once even when the ledger fails."
  (ogent-ui-engine-tests--call
   "* Topic\n"
   (lambda (request)
     (let* ((attempts 0)
            (closed 0)
            (ogent-after-request-hook (list (lambda (_) (cl-incf closed)))))
       (cl-letf (((symbol-function 'ogent-ledger-record-request-finish)
                  (lambda (&rest _)
                    (cl-incf attempts)
                    (error "Ledger unavailable"))))
         (ogent-ui--close-response request)
         (ogent-ui--close-response request))
       (should (= attempts 1))
       (should (= closed 1))
       (should (ogent-ui-request-closed request))
       (should (eq (ogent-ui-request-status request) 'done))
       (should (equal ogent-ui--request-history (list request)))
       (should-not (gethash (ogent-ui-request-id request)
                            ogent-ui--request-table))))))

(ert-deftest ogent-ui-engine-heading-markers-survive-adjacent-insertion ()
  "Keep markers with their request when a sibling precedes it."
  (ogent-ui-engine-tests--call
   "* Topic\n** Child\nbody\n"
   (lambda (request)
     (goto-char (point-min))
     (search-forward "Child")
     (ogent-ui-prepare-response-block "sibling" nil '(:id "m" :backend b))
     (goto-char (ogent-ui-request-request-heading-pos request))
     (should (looking-at-p "\\*\\* Request: question$"))
     (goto-char (ogent-ui-request-block-start request))
     (insert ":LOGBOOK:\n:END:\n")
     (ogent-ui--close-response request)
     (goto-char (ogent-ui-request-block-start request))
     (should (looking-at-p "#\\+begin_src text .*:status done")))))

(ert-deftest ogent-ui-engine-close-aligns-only-tables ()
  "Align trailing tables without modifying source code."
  (ogent-ui-engine-tests--call
   "* Topic\n"
   (lambda (request)
     (let* ((code "#+begin_src sh\ncat x \\\n  | grep y \\\n  | sort\n#+end_src\n")
            (closed 0)
            (ogent-after-request-hook (list (lambda (_) (cl-incf closed)))))
       (ogent-ui--append-response
        request (concat code "|a|b|\n|longer cell|x|\n"))
       (ogent-ui--close-response request)
       (should (= closed 1))
       (should (equal (ogent-ui--response-body-text request)
                      (concat code "| a           | b |\n| longer cell | x |")))))))

(ert-deftest ogent-ui-engine-close-survives-a-killed-transcript ()
  "Run completion hooks even after the transcript buffer is killed."
  (ogent-ui-engine-tests--call
   "* Topic\n"
   (lambda (request)
     (let* ((closed 0)
            (ogent-after-request-hook (list (lambda (_) (cl-incf closed))))
            (callback (ogent-ui--make-callback (ogent-ui-request-id request))))
       (kill-buffer (current-buffer))
       (with-temp-buffer
         (funcall callback "late" '(:stream t))
         (funcall callback t '(:stream t)))
       (should (= closed 1))
       (should (ogent-ui-request-closed request))))))

(ert-deftest ogent-ui-engine-history-skips-failed-exchanges ()
  "Exclude failed and cancelled exchanges from conversation history."
  (dolist (status '(error aborted))
    (ogent-ui-engine-tests--call
     "* Topic\n"
     (lambda (request)
       (ogent-ui--append-response request "partial")
       (ogent-ui--close-response request "HTTP 500" status)
       (should-not (ogent-ui--conversation-history
                    (current-buffer) (point-max) "m"))))))

(ert-deftest ogent-ui-engine-pause-keeps-only-the-response-text ()
  "Quote the partial answer without its heading when resuming."
  (ogent-ui-engine-tests--call
   "* Topic\n"
   (lambda (request)
     (ogent-ui--append-response request "partial answer")
     (cl-letf (((symbol-function 'ogent-gptel-cancel) #'ignore))
       (ogent-ui--pause-request request))
     (should (equal (ogent-ui-request-paused-response request)
                    "partial answer")))))

(ert-deftest ogent-ui-engine-resume-retains-original-task-and-options ()
  "Resume with the original scope, history, system options and partial answer."
  (dolist (wire '("question with frozen scope"
                  ("earlier" "reply" "question with frozen scope")))
    (ogent-ui-engine-tests--call
     "* Topic\nScoped text\n* Unrelated\n"
     (lambda (request)
       (let ((context '(:zen-scope-instruction "question" :scope "Scoped text"))
             (args (list :system "Use examples" :stream t :buffer (current-buffer)))
             sent)
         (setf (ogent-ui-request-context request) context
               (ogent-ui-request-source-buffer request) (current-buffer)
               (ogent-ui-request-preset request) 'precise
               (ogent-ui-request-tool-settings request) '((ogent-tools-enabled . nil))
               (ogent-ui-request-wire-prompt request) wire
               (ogent-ui-request-send-args request) args)
         (ogent-ui--append-response request "partial answer")
         (cl-letf (((symbol-function 'ogent-gptel-cancel) #'ignore)
                   ((symbol-function 'ogent-ui--send-request)
                    (lambda (next) (setq sent next))))
           (ogent-ui--pause-request request)
           (goto-char (point-max))
           (ogent-ui--resume-request request))
         (should (equal (ogent-ui-request-context sent) context))
         (should (equal (ogent-ui-request-model sent) (ogent-ui-request-model request)))
         (should (eq (ogent-ui-request-source-buffer sent) (current-buffer)))
         (should (eq (ogent-ui-request-preset sent) 'precise))
         (should (equal (ogent-ui-request-tool-settings sent)
                        (ogent-ui-request-tool-settings request)))
         (should (equal (ogent-ui-request-send-args sent) args))
         (should (string-match-p "question" (ogent-ui-request-prompt sent)))
         (let ((messages (ogent-ui-request-wire-prompt sent)))
           (should (equal (butlast messages) (append (ensure-list wire) '("partial answer"))))
           (should (string-match-p "Continue" (car (last messages))))))))))

(ert-deftest ogent-ui-engine-resume-without-heading-clears-retry-status ()
  "Resume at buffer end without copying a stale retry label."
  (dolist (heading (list nil (make-marker)))
    (ogent-ui-engine-tests--call
     "* Topic\n* Other\n"
     (lambda (request)
       (cl-letf (((symbol-function 'ogent-gptel-cancel) #'ignore))
         (ogent-ui--pause-request request))
       (setf (ogent-ui-request-request-heading-pos request) heading
             (ogent-ui-request-context request) (list :fallback-status "retrying" :scope "text"))
       (goto-char (point-min))
       (cl-letf (((symbol-function 'ogent-ui--send-snapshot)
                  (lambda (_request _prompt context _model _wire)
                    (should (= (point) (point-max)))
                    (should (equal (plist-get context :scope) "text"))
                    (should-not (plist-get context :fallback-status))
                    'sent)))
         (should (eq (ogent-ui--resume-request request) 'sent)))
       (should (equal (plist-get (ogent-ui-request-context request) :fallback-status)
                      "retrying"))))))

(ert-deftest ogent-ui-engine-prompt-block-stores-payload-verbatim ()
  "Recover the original prompt even when it contains block endings."
  (with-temp-buffer
    (org-mode)
    (insert "* Topic\n")
    (goto-char (point-min))
    (let ((prompt "list\n  #+end_src\n* star\n,* comma\nend")
          (ogent-ledger-enabled nil)
          (ogent-ui-request-timeout nil))
      (goto-char (plist-get (ogent-ui--create-response-block
                             prompt nil '(:id "m"))
                            :block-start))
      (let ((element (org-element-at-point)))
        (should (eq (org-element-type element) 'src-block))
        (should (equal (org-element-property :value element)
                       (concat (ogent-ui--render-prompt prompt nil) "\n")))))))

(ert-deftest ogent-ui-requests-run-the-completion-hook ()
  "Notify listeners once with the documented completion plist."
  (pcase-dolist (`(,final . ,status) '((t . done) (abort . aborted)))
    (with-temp-buffer
      (org-mode)
      (insert "* Topic\n")
      (let* ((seen nil)
             (ogent-after-completion-hook (list (lambda (request) (push request seen))))
             (request (ogent-ui-prepare-response-block "q" nil '(:id "m")))
             (callback (ogent-ui--make-callback (ogent-ui-request-id request))))
        (funcall callback "text" '(:stream t))
        (should-not seen)
        (funcall callback final '(:stream t))
        (should (= (length seen) 1))
        (should (equal (plist-get (car seen) :model) "m"))
        (should (eq (plist-get (car seen) :status) status))
        (should (time-less-p 0 (time-subtract (plist-get (car seen) :end-time)
                                              (plist-get (car seen) :start-time))))))))

(provide 'ogent-ui-engine-tests)
;;; ogent-ui-engine-tests.el ends here
