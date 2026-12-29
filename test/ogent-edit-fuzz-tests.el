;;; ogent-edit-fuzz-tests.el --- Property tests for inline edits -*- lexical-binding: t; -*-

;;; Commentary:
;; Send pseudo-random SEARCH/REPLACE responses through parsing, validation
;; and review, and compare the source with plain string replacement.

;;; Code:

(require 'ogent-test-helper)
(require 'ogent-fuzz)
(require 'ogent-edit)

(defconst ogent-edit-fuzz--lines
  ["total = 1;" "Total = 1;" "TOTAL = 1;" "  foo(bar)" "foo(bar) + foo(baz)"
   "" "λ → x" "* star" "#+end_src" "return" "\tif (a) {" "}"]
  "Lines whose parts occur more than once and differ only in case.")

(defun ogent-edit-fuzz--source ()
  "Return a list of texts of one to three whole lines, most of them unique."
  (let ((number 0))
    (cl-loop repeat (1+ (ogent-fuzz-int 5)) collect
             (cl-loop repeat (1+ (ogent-fuzz-int 3)) concat
                      (concat (ogent-fuzz-pick ogent-edit-fuzz--lines)
                              (if (= 0 (ogent-fuzz-int 3)) ""
                                (format " %d" (cl-incf number)))
                              "\n")))))

(defun ogent-edit-fuzz--edit (part)
  "Return a (SEARCH . REPLACE) pair whose text usually occurs in PART."
  (let* ((start (ogent-fuzz-int (length part)))
         (end (+ start (ogent-fuzz-int (- (length part) start))))
         (search (substring part start end)))
    (pcase (ogent-fuzz-int 8)
      (0 (setq search (upcase search)))
      ;; Whole lines are the usual case.
      ((or 1 2 3 4) (setq search (substring part 0 -1))))
    (cons search (string-join (ogent-fuzz-list
                               4 (lambda () (ogent-fuzz-pick ogent-edit-fuzz--lines)))
                              "\n"))))

(defun ogent-edit-fuzz--count (text source)
  "Return at how many positions TEXT occurs in the string SOURCE."
  (if (string-empty-p text) 0
    (cl-loop for start from 0 to (- (length source) (length text))
             count (string-prefix-p text (substring source start)))))

(defun ogent-edit-fuzz--response (edits)
  "Return a model response that proposes EDITS."
  (mapconcat (pcase-lambda (`(,search . ,replace))
               (format "Change this:\n<<<<<<< SEARCH\n%s\n=======\n%s\n>>>>>>> REPLACE\n"
                       search replace))
             edits "\n"))

(ert-deftest ogent-edit-fuzz-review-equals-string-replacement ()
  "Check that only accepted edits change the source text."
  (ogent-fuzz-check
   300
   (lambda ()
     (mapcar (lambda (part)
               (list part (and (< 0 (ogent-fuzz-int 3)) (ogent-edit-fuzz--edit part))
                     (ogent-fuzz-pick '(accept reject))))
             (ogent-edit-fuzz--source)))
   (lambda (parts)
     (let* ((case-fold-search t)        ; the default
            (source (mapconcat #'car parts ""))
            ;; Text found only in another part might overlap the edit there.
            (parts (mapcar (pcase-lambda (`(,text ,edit ,action))
                             (list text
                                   (and edit
                                        (or (string-search (car edit) text)
                                            (not (string-search (car edit) source)))
                                        edit)
                                   action))
                           parts))
            (proposed (seq-filter #'cadr parts))
            (valid (seq-filter (lambda (part)
                                 (= 1 (ogent-edit-fuzz--count (car (cadr part)) source)))
                               proposed))
            (resolved nil)
            (ogent-edit-resolved-hook
             (list (lambda (edit)
                     (push (cons (ogent-edit-old-text edit) (ogent-edit-status edit))
                           resolved)))))
       (with-temp-buffer
         (insert source)
         (let ((edits (ogent-edit-validate-all
                       (ogent-edit-parse-response
                        (ogent-edit-fuzz--response (mapcar #'cadr proposed))
                        (current-buffer)))))
           (should (= (length edits) (length proposed)))
           (should (equal (mapcar #'ogent-edit-old-text (ogent-edit-filter-valid edits))
                          (mapcar #'caadr valid)))
           ;; Unique text lies in its own part, so edits never overlap.
           (ogent-edit--track-edits
            (ogent-edit-apply-all-as-smerge edits)))
         ;; Resolve from the top, which moves the conflicts below.
         (pcase-dolist (`(,_ (,search . ,_) ,action) valid)
           (goto-char (point-min))
           (re-search-forward "^<<<<<<< original\n")
           (if (eq action 'accept) (ogent-edit-accept-current)
             (ogent-edit-reject-current))
           (should (equal (pop resolved)
                          (cons search (if (eq action 'accept) 'accepted 'rejected)))))
         (should-not ogent-edit--pending-edits)
         (should (equal (buffer-string)
                        (mapconcat
                         (pcase-lambda (`(,text ,edit ,action))
                           (if (and edit (eq action 'accept)
                                    (= 1 (ogent-edit-fuzz--count (car edit) source)))
                               (string-replace (car edit) (cdr edit) text)
                             text))
                         parts ""))))))))

(provide 'ogent-edit-fuzz-tests)
;;; ogent-edit-fuzz-tests.el ends here
