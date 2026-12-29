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
                   (abort nil aborted)
                   (abort (:tool-pending t :done t) aborted)
                   (t (:stream t :aborted t) aborted)
                   (t (:status abort) aborted)
                   (nil (:status "cancelled" :done t) aborted)
                   (t (:stream t :finish-reason "length") error)))
    (ogent-ui-engine-tests--call
     "* Topic\n"
     (lambda (request)
       (let ((callback (ogent-ui--make-callback (ogent-ui-request-id request)))
             flashes seen)
         (setq-local ogent-notify-on-completion 'modeline-flash
                     ogent-after-completion-hook
                     (list (lambda (info) (push info seen))))
         (cl-letf (((symbol-function 'ogent-ui--surface-error) #'ignore)
                   ((symbol-function 'ogent--flash-modeline)
                    (lambda () (push 'configured flashes)))
                   ((symbol-function 'ogent-theme-flash)
                    (lambda (kind &rest _) (push kind flashes))))
           (funcall callback "partial" '(:stream t))
           (with-temp-buffer
             (funcall callback final info)
             (funcall callback t nil)))
         (should (ogent-ui-request-closed request))
         (should (eq (ogent-ui-request-status request) status))
         (should (equal flashes '(configured)))
         (should (= (length seen) 1))
         (should (eq (plist-get (car seen) :request) request))
         (should (eq (plist-get (car seen) :status) status)))))))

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

(ert-deftest ogent-ui-engine-register-survives-ledger-error ()
  "Finish registration and install cleanup when the ledger fails."
  (let (warnings)
    (cl-letf (((symbol-function 'ogent-ledger-record-request-start)
               (lambda (_) (signal 'file-error '("Ledger unavailable"))))
              ((symbol-function 'display-warning)
               (lambda (_type message &rest _) (push message warnings))))
      (ogent-ui-engine-tests--call
       "* Topic\n"
       (lambda (request)
         (should (seq-some (lambda (text) (string-match-p "Ledger unavailable" text))
                           warnings))
         (should (eq request (gethash (ogent-ui-request-id request)
                                      ogent-ui--request-table)))
         (should (memq #'ogent-ui--on-buffer-kill kill-buffer-hook))
         (ogent-ui--close-response request)
         (should-not (ogent-ui-active-requests)))))))

(ert-deftest ogent-ui-engine-close-resists-reentrant-edits ()
  "Close once when a transcript change synchronously triggers another close."
  (ogent-ui-engine-tests--call
   "* Topic\n"
   (lambda (request)
     (let* ((reentered nil)
            (closed 0)
            (ogent-after-request-hook (list (lambda (_) (cl-incf closed))))
            (after-change-functions
             (cons (lambda (&rest _)
                     (unless reentered
                       (setq reentered t)
                       (ogent-ui--close-response request)))
                   after-change-functions)))
       (ogent-ui--close-response request)
       (should reentered)
       (should (= closed 1))
       (should (equal ogent-ui--request-history (list request)))
       (should-not (ogent-ui-active-requests))))))

(ert-deftest ogent-ui-engine-close-survives-fold-error ()
  "Finish the request once even when folding the prompt fails."
  (ogent-ui-engine-tests--call
   "* Topic\n"
   (lambda (request)
     (let* ((closed 0)
            (warnings nil)
            (ogent-ui-request-timeout 60)
            (ogent-after-request-hook (list (lambda (_) (cl-incf closed)))))
       (ogent-ui--start-watchdog request)
       (should (ogent-ui-request-watchdog request))
       (cl-letf (((symbol-function 'ogent-ui--fold-prompt-block)
                  (lambda (_) (error "Cannot fold prompt")))
                 ((symbol-function 'display-warning)
                  (lambda (_type message &rest _) (push message warnings))))
         (ogent-ui--close-response request)
         (should (zerop (hash-table-count ogent-ui--request-table)))
         (should-not (ogent-ui-request-watchdog request))
         (should (= closed 1))
         (puthash (ogent-ui-request-id request) request ogent-ui--request-table)
         (ogent-ui--close-response request))
       (should (zerop (hash-table-count ogent-ui--request-table)))
       (should (equal warnings '("Response close rendering failed: Cannot fold prompt")))
       (should (equal ogent-ui--request-history (list request)))
       (should (= closed 1))))))

(ert-deftest ogent-ui-engine-observer-errors-preserve-fanout ()
  "Finish fan-out and notify later observers after individual errors."
  (ogent-ui-engine-tests--call
   "* Topic\n"
   (lambda (request)
     (let* ((ogent-ui--fanout-groups (make-hash-table :test #'equal))
            (events nil)
            (warnings nil)
            (fail (lambda (_) (error "Observer failed")))
            (ogent-after-request-hook
             (list fail (lambda (_) (push 'request events))))
            (ogent-fanout-group-done-hook
             (list (lambda (group _results) (push group events))))
            (ogent-after-completion-hook
             (list fail (lambda (info) (push (plist-get info :status) events)))))
       (ogent-ui-fanout-begin-group "group" '("m"))
       (setf (ogent-ui-request-context request) '(:fanout-group "group"))
       (ogent-ui--fanout-attach request)
       (cl-letf (((symbol-function 'display-warning)
                  (lambda (_type message &rest _) (push message warnings))))
         (ogent-ui--close-response request))
       (should (equal (reverse events) '(request "group" done)))
       (should (= (length warnings) 2))
       (should-not (gethash "group" ogent-ui--fanout-groups))))))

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

(ert-deftest ogent-ui-engine-watchdog-settles-dead-transcript ()
  "Finish an orphaned fan-out member once without rendering or retrying."
  (ogent-ui-engine-tests--call
   "* Topic\n"
   (lambda (request)
     (let* ((id (ogent-ui-request-id request))
            (ogent-ui--fanout-groups (make-hash-table :test #'equal))
            (groups nil)
            (finished nil)
            (ogent-fanout-group-done-hook
             (list (lambda (_group results) (push (mapcar #'cadr results) groups))))
            (ogent-after-completion-hook
             (list (lambda (info) (push (plist-get info :status) finished)))))
       (ogent-ui-fanout-begin-group "group" '("m"))
       (setf (ogent-ui-request-context request) '(:fanout-group "group"))
       (ogent-ui--fanout-attach request)
       ;; Leave the watchdog as the only owner of teardown.
       (ogent-status-clear-request request)
       (remove-hook 'kill-buffer-hook #'ogent-ui--on-buffer-kill t)
       (kill-buffer (current-buffer))
       (cl-letf (((symbol-function 'ogent-gptel-cancel) #'ignore))
         (ogent-ui--watchdog-timeout id)
         (ogent-ui--watchdog-timeout id))
       (should (ogent-ui-request-closed request))
       (should (ogent-ui-request-end-time request))
       (should (equal finished '(aborted)))
       (should (equal groups '((aborted))))
       (should (equal ogent-ui--request-history (list request)))
       (should-not (gethash "group" ogent-ui--fanout-groups))
       (should-not (gethash id ogent-ui--request-table))
       (should-not ogent-ui--error-history)))))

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

(ert-deftest ogent-ui-engine-history-skips-archived-and-unfinished-answers ()
  "Replay only successful answers outside archived subtrees."
  (with-temp-buffer
    (org-mode)
    (insert "* Old :ARCHIVE:\n** Request: old\n*** Response (m)\nhidden\n"
            "* Topic\n** Request: discarded\n*** Response (m) :ARCHIVE:\nold\n")
    (dolist (status '("error" "failed" "aborted" "truncated" "typing" "paused"))
      (insert "** Request: interrupted\n#+begin_src text :model m :status "
              status "\nquestion\n#+end_src\n*** Response (m)\npartial\n"))
    (insert "** Request: mixed\n"
            "#+begin_src text :model m :status error :members m=failed,b=done,c=done\n"
            "question\n#+end_src\n*** Response (m)\npartial\n"
            "*** Response (b) :ARCHIVE:\nrejected\n*** Response (c)\nkept\n")
    (should (equal (ogent-ui--conversation-history (current-buffer) (point-max) "m")
                   '("mixed" "kept")))))

(ert-deftest ogent-ui-engine-delayed-retry-clears-recovery-status ()
  "Keep the retry label on the failed attempt and finish the retry as done."
  (ogent-ui-engine-tests--call
   "* Topic\n"
   (lambda (request)
     (let ((ogent-provider-max-retries 1)
           scheduled retry)
       (cl-letf (((symbol-function 'ogent-ui--surface-error) #'ignore)
                 ((symbol-function 'run-at-time)
                  (lambda (_delay _repeat function &rest args)
                    (when (eq function 'ogent-provider--dispatch)
                      (setq scheduled (cons function args)))
                    (timer-create))))
         (ogent-ui--close-response request "HTTP 503" 'error))
       (should scheduled)
       (let ((label (plist-get (ogent-ui-request-context request) :fallback-status)))
         (should (string-prefix-p "retrying" label))
         (cl-letf (((symbol-function 'ogent-ui--send-request) #'ignore))
           (setq retry (apply (car scheduled) (cdr scheduled))))
         (let ((context (ogent-ui-request-context retry)))
           (should-not (plist-get context :fallback-status))
           (should (= 1 (plist-get (plist-get context :provider-fallback) :attempt))))
         ;; Even a late display update must yield to terminal success.
         (ogent-ui--set-fallback-status retry label)
         (ogent-ui--close-response retry)
         (should-not (plist-get (ogent-ui-request-context retry) :fallback-status))
         (should (equal label (plist-get (ogent-ui-request-context request)
                                         :fallback-status)))
         (goto-char (ogent-ui-request-block-start retry))
         (should (looking-at-p "#\\+begin_src text .*:status done")))))))

(ert-deftest ogent-ui-engine-manual-retry-consumes-backoff ()
  "Cancel scheduled recovery before sending a manual retry."
  (ogent-ui-engine-tests--call
   "* Topic\n"
   (lambda (request)
     (let ((ogent-provider-max-retries 1)
           (ogent-provider-retry-base-delay 60)
           (sends 0))
       (ogent-ui--close-response request "HTTP 503" 'error)
       (let ((timer (cdr (assq request ogent-ui--pending-retries))))
         (unwind-protect
             (progn
               (should (memq timer timer-list))
               (cl-letf (((symbol-function 'ogent-ui--send-request)
                          (lambda (next)
                            (should-not (memq timer timer-list))
                            (cl-incf sends)
                            (ogent-ui--close-response next))))
                 (with-temp-buffer
                   (ogent-retry-request (ogent-ui-request-id request))))
               (should (= sends 1))
               (should-not (assq request ogent-ui--pending-retries)))
           (when (timerp timer) (cancel-timer timer))))))))

(ert-deftest ogent-ui-engine-fallback-uses-target-stream-option ()
  "Derive streaming from the new model without mutating the snapshot."
  (ogent-ui-engine-tests--call
   "* Topic\n"
   (lambda (request)
     (let ((args (list :system "Frozen" :stream t))
           (wire '("first" "answer" "question"))
           (ogent-model-registry '((:id "target" :backend b :stream? nil)))
           sent)
       (setf (ogent-ui-request-send-args request) args
             (ogent-ui-request-wire-prompt request) wire
             (ogent-ui-request-context request) '(:scope "original"))
       (ogent-ui--close-response request)
       (cl-letf (((symbol-function 'ogent-ui--send-request)
                  (lambda (next) (setq sent next))))
         (funcall (ogent-ui--fallback-dispatch request) "target" nil))
       (should (equal (ogent-ui-request-send-args sent) '(:system "Frozen" :stream nil)))
       (should (plist-get args :stream))
       (should (equal (ogent-ui-request-wire-prompt sent) wire))
       (should (equal (plist-get (ogent-ui-request-context sent) :scope) "original"))
       (ogent-ui--close-response sent)))))

(ert-deftest ogent-ui-engine-fallback-preserves-nil-send-args ()
  "Keep absent send arguments nil when switching models."
  (ogent-ui-engine-tests--call
   "* Topic\n"
   (lambda (request)
     (let ((ogent-model-registry '((:id "target" :backend b :stream? t)))
           sent)
       (setf (ogent-ui-request-send-args request) nil)
       (ogent-ui--close-response request)
       (cl-letf (((symbol-function 'ogent-ui--send-request)
                  (lambda (next) (setq sent next))))
         (funcall (ogent-ui--fallback-dispatch request) "target" nil))
       (should sent)
       (should-not (ogent-ui-request-send-args sent))
       (ogent-ui--close-response sent)))))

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

(ert-deftest ogent-ui-engine-pause-survives-synchronous-abort-callback ()
  "Keep the request resumable when cancellation reports an abort immediately."
  (ogent-ui-engine-tests--call
   "* Topic\n"
   (lambda (request)
     (let ((callback (ogent-ui--make-callback (ogent-ui-request-id request) request))
           status-at-cancel)
       (funcall callback "partial answer" '(:stream t))
       (cl-letf (((symbol-function 'ogent-gptel-cancel)
                  (lambda (&rest _)
                    (setq status-at-cancel (ogent-ui-request-status request))
                    (funcall callback 'abort nil))))
         (ogent-ui--pause-request request))
       (should (eq status-at-cancel 'paused))
       ;; Also exercise the paused guard once callback lookup is restored.
       (funcall callback 'abort nil)
       (should (eq (ogent-ui-request-status request) 'paused))
       (should-not (ogent-ui-request-closed request))
       (should (memq request (ogent-ui-paused-requests)))
       (should (equal (ogent-ui-request-paused-response request) "partial answer"))))))

(ert-deftest ogent-ui-engine-failed-pause-keeps-stream-active ()
  "Restore the transcript and watchdog when transport cancellation fails."
  (ogent-ui-engine-tests--call
   "* Topic\n"
   (lambda (request)
     (let ((ogent-ui-request-timeout 60)
           (callback (ogent-ui--make-callback (ogent-ui-request-id request) request)))
       (funcall callback "partial" '(:stream t))
       (let ((before (buffer-string)))
         (cl-letf (((symbol-function 'ogent-gptel-cancel)
                    (lambda (&rest _) (error "Cancellation failed"))))
           (should-error (ogent-ui--pause-request request)))
         (should (equal before (buffer-string))))
       (should (eq (ogent-ui-request-status request) 'type))
       (should-not (ogent-ui-request-paused-response request))
       (should (memq (ogent-ui-request-watchdog request) timer-list))
       (funcall callback " answer" '(:stream t))
       (funcall callback t nil)
       (should (eq (ogent-ui-request-status request) 'done))
       (should (equal (ogent-ui--response-body-text request) "partial answer"))))))

(ert-deftest ogent-ui-engine-resume-settles-last-fanout-member ()
  "Finish the original group once when its last paused member resumes."
  (ogent-ui-engine-tests--call
   "* Topic\n"
   (lambda (request)
     (let* ((ogent-ui--fanout-groups (make-hash-table :test #'equal))
            (context '(:fanout-group "group"))
            (groups nil)
            (ogent-fanout-group-done-hook
             (list (lambda (_group results) (push results groups))))
            next)
       (ogent-ui-fanout-begin-group "group" '("m" "other"))
       (setf (ogent-ui-request-context request) context)
       (ogent-ui--fanout-attach request)
       (let ((other (ogent-ui-prepare-response-block
                     "question" context '(:id "other")
                     (ogent-ui--request-block request))))
         (ogent-ui--append-response request "partial")
         (cl-letf (((symbol-function 'ogent-gptel-cancel) #'ignore))
           (ogent-ui--pause-request request))
         (ogent-ui--close-response other))
       (should-not groups)
       (cl-letf (((symbol-function 'ogent-ui--send-request)
                  (lambda (next) (ogent-ui--close-response next "Cancelled" 'aborted))))
         (should-not (ogent-ui--resume-request request)))
       (should-not groups)
       (cl-letf (((symbol-function 'ogent-ui--send-request)
                  (lambda (replacement)
                    (should (equal (ogent-ui-paused-requests) (list request)))
                    (should (memq replacement (ogent-ui-active-requests))))))
         (setq next (ogent-ui--resume-request request)))
       (should (equal (ogent-ui-active-requests) (list next)))
       (should (ogent-ui-request-closed request))
       (should (ogent-ui-request-end-time request))
       (should (equal (ogent-ui--response-body-text request) "partial"))
       (should (equal (mapcar #'cadr (car groups)) '(done done)))
       (should (eq (cddr (caar groups)) (ogent-ui-request-marker request)))
       (should-not (gethash "group" ogent-ui--fanout-groups))
       (goto-char (ogent-ui-request-block-start request))
       (should (looking-at-p ".*:status done :members m=done,other=done"))
       (ogent-ui--close-response next)
       (ogent-ui--close-response request)
       (should (= 1 (cl-count request ogent-ui--request-history)))
       (should (= 1 (length groups)))))))

(ert-deftest ogent-ui-engine-failed-resume-preserves-paused-owner ()
  "Keep the paused response resumable through failed or cancelled dispatch."
  (ogent-ui-engine-tests--call
   "* Topic\n"
   (lambda (request)
     (ogent-ui--append-response request "partial")
     (setf (ogent-ui-request-gptel-handle request) (ogent-ui-request-marker request))
     (cl-letf (((symbol-function 'ogent-gptel-cancel) #'ignore))
       (ogent-ui--pause-request request))
     (let ((paused (ogent-ui--response-body-text request)))
       (should (string-search "[Paused" paused))
       (ogent-ui--gptel-post-response-handler (ogent-ui-request-marker request) nil)
       (dolist (prepare (list #'ignore
                              (lambda (&rest _) (make-ogent-ui-request :id "lost"))))
         (let ((ogent-response-function prepare))
           (should-not (ogent-ui--resume-request request))))
       (dolist (failure '(error quit failed))
         (cl-letf (((symbol-function 'ogent-ui--surface-error) #'ignore)
                   ((symbol-function 'ogent-ui--send-request)
                    (lambda (next)
                      (if (eq failure 'failed)
                          (ogent-ui--close-response next "Invalid model" 'error t)
                        (signal failure '("Dispatch failed"))))))
           (should (eq (condition-case err
                           (ogent-ui--resume-request request)
                         ((error quit) (car err)))
                       (when (memq failure '(error quit)) failure))))
         (should (equal (ogent-ui-active-requests) (list request)))
         (should (equal (ogent-ui-paused-requests) (list request)))
         (should (equal (ogent-ui-request-paused-response request) "partial"))
         (should (equal (ogent-ui--response-body-text request) paused)))
       ;; A successful synchronous dispatch has already left the registry.
       (cl-letf (((symbol-function 'ogent-ui--send-request) #'ogent-ui--close-response))
         (should (ogent-ui-request-closed (ogent-ui--resume-request request))))
       (should (ogent-ui-request-closed request))
       (should-not (ogent-ui-active-requests))))))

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
       (let ((ogent-response-function
              (lambda (prompt context model)
                (should (= (point) (point-max)))
                (should (equal (plist-get context :scope) "text"))
                (should-not (plist-get context :fallback-status))
                (should (equal (plist-get (ogent-ui-request-context request)
                                          :fallback-status)
                               "retrying"))
                (ogent-ui-prepare-response-block prompt context model))))
         (cl-letf (((symbol-function 'ogent-ui--send-request) #'ignore))
           (ogent-ui--close-response (ogent-ui--resume-request request))))
       (should-not (plist-get (ogent-ui-request-context request) :fallback-status))))))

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
        (funcall callback final '(:stream t))
        (should (= (length seen) 1))
        (should (eq (plist-get (car seen) :request) request))
        (should (equal (plist-get (car seen) :model) "m"))
        (should (eq (plist-get (car seen) :status) status))
        (should (time-less-p 0 (time-subtract (plist-get (car seen) :end-time)
                                              (plist-get (car seen) :start-time))))))))

(provide 'ogent-ui-engine-tests)
;;; ogent-ui-engine-tests.el ends here
