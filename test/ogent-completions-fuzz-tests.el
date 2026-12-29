;;; ogent-completions-fuzz-tests.el --- Property tests for reviews -*- lexical-binding: t; -*-

;;; Commentary:
;; Review two chats of the same shape in random order and compare them with a
;; plain list model.  The commands delete text, so any response matched to the
;; wrong question, position or buffer loses part of a document.

;;; Code:

(require 'ogent-test-helper)
(require 'ogent-fuzz)
(require 'ogent-completions)

;; A chat is a list of questions; a question is a list of a text and its
;; responses.  Every text is unique.

(defun ogent-completions-fuzz--render (chat)
  "Return CHAT as Org text."
  (concat "* Chat\n"
          (mapconcat (pcase-lambda (`(,question . ,responses))
                       (concat "** Question\n" question "\n"
                               (mapconcat (lambda (response)
                                            (concat "** Response\n" response "\n"))
                                          responses "")))
                     chat "")))

(defun ogent-completions-fuzz--step (chat step)
  "Return CHAT after STEP and perform STEP in the current buffer."
  (pcase-let* ((`(,action ,q ,r ,text) step)
               (question (nth (mod q (length chat)) chat))
               (count (length (cdr question)))
               (response (and (> count 0) (nth (mod r count) (cdr question)))))
    (goto-char (point-min))
    (search-forward (concat (or response (car question)) "\n"))
    (forward-line -1)
    (pcase action
      ('respond
       (org-back-to-heading)
       (search-forward (concat (or (car (last question))) "\n"))
       (insert "** Response\n" text "\n")
       (setcdr (last question) (list text)))
      ('ask
       (org-back-to-heading)
       (search-forward (concat (car (last question)) "\n"))
       (insert "** Question\n" text "\n")
       (setcdr (memq question chat)
               (cons (list text) (cdr (memq question chat)))))
      ((guard (not response))
       (should-error (ogent-completion-next) :type 'user-error))
      ((or 'next 'prev)
       (if (eq action 'next) (ogent-completion-next) (ogent-completion-prev))
       (when (> count 1)
         (let ((shown (nth (mod (+ r (if (eq action 'next) 1 -1)) count)
                           (cdr question))))
           (should (looking-at-p (concat "\\*\\* Response\n" shown "\n")))
           ;; Exactly the other responses to this question are dimmed.
           (dolist (each (cdr question))
             (save-excursion
               (goto-char (point-min))
               (search-forward (concat each "\n"))
               (should (eq (null (get-char-property (match-beginning 0) 'ogent-dim))
                           (equal each shown))))))))
      ('accept
       (ogent-completion-accept)
       (setcdr question (list response)))
      ('reject
       (ogent-completion-reject)
       (setcdr question (remove response (cdr question)))))
    chat))

(ert-deftest ogent-completions-fuzz-reviews-touch-only-their-question ()
  "Verify that reviews affect only responses to the question at point."
  (ogent-fuzz-check
   150
   (lambda ()
     (let ((id 0))
       (ogent-fuzz-list
        25
        (lambda ()
          (list (ogent-fuzz-int 2)
                (ogent-fuzz-pick '(respond respond respond ask next next prev accept reject))
                (ogent-fuzz-int 5) (ogent-fuzz-int 5)
                (format "text-%d" (cl-incf id)))))))
   (lambda (steps)
     (let ((chats (vector (list (list "first")) (list (list "first"))))
           (buffers (vector (generate-new-buffer " *chat*")
                            (generate-new-buffer " *chat*"))))
       (unwind-protect
           (cl-letf (((symbol-function 'y-or-n-p) (lambda (_) t)))
             (dotimes (i 2)
               (with-current-buffer (aref buffers i)
                 (org-mode)
                 (insert (ogent-completions-fuzz--render (aref chats i)))))
             (pcase-dolist (`(,i . ,step) steps)
               (with-current-buffer (aref buffers i)
                 (aset chats i (ogent-completions-fuzz--step
                                (aref chats i) step)))
               (dotimes (j 2)
                 (should (equal (with-current-buffer (aref buffers j)
                                  (buffer-substring-no-properties
                                   (point-min) (point-max)))
                                (ogent-completions-fuzz--render (aref chats j)))))))
         (mapc #'kill-buffer buffers))))))

(provide 'ogent-completions-fuzz-tests)
;;; ogent-completions-fuzz-tests.el ends here
