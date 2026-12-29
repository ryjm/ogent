;;; ogent-gptel-tests.el --- Tests for ogent-gptel -*- lexical-binding: t; -*-

;;; Commentary:
;; Check what ogent hands to gptel at the request boundary.

;;; Code:

(require 'ogent-test-helper)
(require 'ogent-gptel)
(require 'ogent-models)

(defvar gptel-backend)
(defvar gptel-model)

(ert-deftest ogent-gptel-request-prompts-are-serializable ()
  "Replace undecodable bytes in every conversation turn before serialization."
  (let ((raw (concat "caf\351 " (string (unibyte-char-to-multibyte 255)) " λ"))
        sent)
    (should-error (json-serialize raw))
    (cl-letf (((symbol-function 'gptel-request)
               (lambda (prompt &rest _) (setq sent prompt))))
      (dolist (prompt (list raw (list "question" raw "again")))
        (ogent-gptel-request prompt)
        (should (json-serialize (vconcat (ensure-list sent))))
        (should (string-match-p "\uFFFD λ" (string-join (ensure-list sent))))))))

(ert-deftest ogent-gptel-request-validates-selected-backend-before-sending ()
  "Reject an incompatible wire alias even when PROMPT needs decoding."
  (let* ((gptel-backend (record 'gptel-openai))
         (gptel-model "wire-alias")
         (model (list :id gptel-model :selected-backend gptel-backend
                      :endpoints '(responses))))
    (cl-letf (((symbol-function 'gptel-request) #'ignore))
      (should-error (ogent-gptel-request (string (unibyte-char-to-multibyte 255))
                                         :ogent-model model)
                    :type 'user-error))))

(ert-deftest ogent-gptel-intermediate-responses-are-recognized ()
  "Recognize only payloads that precede the final answer as intermediate."
  (dolist (response '((reasoning . "x") (reasoning . t)
                      (tool-call (1)) (tool-result (1))))
    (should (ogent-gptel-intermediate-response-p response)))
  (dolist (response '("text" nil t abort (other . 1)))
    (should-not (ogent-gptel-intermediate-response-p response))))

(defvar gptel--request-alist)

(ert-deftest ogent-gptel-cancel-retains-live-transport-for-retry ()
  "Keep retrying a live transport until its abort actually stops it."
  (let* ((process (make-pipe-process :name "ogent-cancel-test" :noquery t))
         (handle (list 'request))
         (attempts 0)
         (transitions 0)
         (gptel--request-alist nil)
         (entry (cons process
                      (cons handle
                            (lambda ()
                              (setq gptel--request-alist nil)
                              (pcase (cl-incf attempts)
                                (1 (error "Abort failed"))
                                (3 (delete-process process))))))))
    (unwind-protect
        (cl-letf (((symbol-function 'gptel--fsm-transition)
                   (lambda (&rest _) (cl-incf transitions))))
          (push entry gptel--request-alist)
          (dotimes (_ 2)
            (should-error (ogent-gptel-cancel handle (current-buffer)))
            (should (process-live-p process))
            (should (eq entry (assq process gptel--request-alist)))
            (should (zerop transitions)))
          (ogent-gptel-cancel handle (current-buffer))
          (should-not (process-live-p process))
          (should-not gptel--request-alist)
          (should (= 1 transitions)))
      (when (process-live-p process)
        (delete-process process)))))

(ert-deftest ogent-gptel-cancel-retains-unvisited-transports ()
  "Recheck all live siblings after an abort removes the entire handle."
  (let* ((process (make-pipe-process :name "ogent-sibling" :noquery t))
         (handle (list 'request))
         (gptel--request-alist nil)
         transitioned)
    (unwind-protect
        (cl-letf (((symbol-function 'gptel--fsm-transition)
                   (lambda (&rest _) (setq transitioned t))))
          (push (cons process (cons handle #'ignore)) gptel--request-alist)
          (push (cons 'first (cons handle (lambda ()
                                            (setq gptel--request-alist nil)
                                            (error "Abort failed"))))
                gptel--request-alist)
          (should-error (ogent-gptel-cancel handle (current-buffer)))
          (should-error (ogent-gptel-cancel handle (current-buffer)))
          (should-not transitioned)
          (delete-process process)
          (ogent-gptel-cancel handle (current-buffer))
          (should transitioned))
      (when (process-live-p process)
        (delete-process process)))))

(ert-deftest ogent-gptel-cancel-checks-buffer-abort ()
  "Retain a live process even when buffer cancellation drops its entry."
  (let* ((process (make-pipe-process :name "ogent-abort-test" :noquery t))
         (entry (cons process (cons 'request #'ignore)))
         (gptel--request-alist (list entry)))
    (unwind-protect
        (cl-letf (((symbol-function 'gptel-fsm-info)
                   (lambda (_) (list :buffer (current-buffer))))
                  ((symbol-function 'gptel-abort)
                   (lambda (_)
                     (setq gptel--request-alist nil)
                     (error "Abort failed"))))
          (should-error (ogent-gptel-cancel nil (current-buffer)))
          (should (eq entry (assq process gptel--request-alist))))
      (delete-process process))))

(provide 'ogent-gptel-tests)
;;; ogent-gptel-tests.el ends here
