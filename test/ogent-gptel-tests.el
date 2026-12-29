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

(provide 'ogent-gptel-tests)
;;; ogent-gptel-tests.el ends here
