;;; ogent-fuzz.el --- Seeded property testing for ogent -*- lexical-binding: t; -*-

;;; Commentary:
;; Generate pseudo-random inputs, check a property on each, and report the
;; smallest failing input together with the seed that reproduces it.
;;
;; The generator is self-contained, so a seed produces the same inputs on
;; every platform and leaves the global `random' state alone.  Runs are
;; deterministic by default.  To explore further, set the environment:
;;
;;   OGENT_FUZZ_SEED=7     start from another seed
;;   OGENT_FUZZ_SCALE=50   check fifty times as many inputs per property

;;; Code:

(require 'cl-lib)
(require 'ert)

(defun ogent-fuzz--env-integer (name default)
  "Return the positive integer in environment variable NAME, or DEFAULT."
  (let ((value (string-to-number (or (getenv name) ""))))
    (if (> value 0) (truncate value) default)))

(defvar ogent-fuzz-seed (ogent-fuzz--env-integer "OGENT_FUZZ_SEED" 20261224)
  "Seed from which the inputs of every property are derived.")

(defvar ogent-fuzz-scale (ogent-fuzz--env-integer "OGENT_FUZZ_SCALE" 1)
  "Factor applied to the number of inputs checked per property.")

(defvar ogent-fuzz--state 1
  "State of the pseudo-random generator, within the open range 0..2^31-1.")

;;; Generators

(defun ogent-fuzz-int (limit)
  "Return a pseudo-random integer from 0 below LIMIT."
  ;; Lehmer generator; products stay within the fixnum range.
  (setq ogent-fuzz--state (% (* ogent-fuzz--state 48271) 2147483647))
  (% ogent-fuzz--state limit))

(defun ogent-fuzz-pick (choices)
  "Return a pseudo-random element of the sequence CHOICES."
  (elt choices (ogent-fuzz-int (length choices))))

(defun ogent-fuzz-list (limit function)
  "Return fewer than LIMIT values, each from calling FUNCTION."
  (cl-loop repeat (ogent-fuzz-int limit) collect (funcall function)))

(defun ogent-fuzz-text (fragments limit)
  "Return fewer than LIMIT concatenated picks from the strings FRAGMENTS."
  (apply #'concat (ogent-fuzz-list limit (lambda () (ogent-fuzz-pick fragments)))))

(defun ogent-fuzz-chunks (text)
  "Split TEXT into consecutive non-empty chunks, most of them short."
  (let ((start 0) chunks)
    (while (< start (length text))
      (let ((end (min (length text)
                      (+ start 1 (ogent-fuzz-int (ogent-fuzz-pick [1 3 20]))))))
        (push (substring text start end) chunks)
        (setq start end)))
    (nreverse chunks)))

;;; Checking

(defun ogent-fuzz--failure (property input)
  "Return the error PROPERTY signals for INPUT, or nil when it holds."
  ;; Batch mode is never idle.  Org's idle timers would pile up over many
  ;; inputs and slow every edit down.
  (let ((timer-list nil)
        (timer-idle-list nil))
    (condition-case err
        (progn (funcall property input) nil)
      (error err))))

(defun ogent-fuzz--shrink (property input)
  "Drop elements of the list INPUT while PROPERTY still fails for the rest."
  (let ((size (max 1 (/ (length input) 2))))
    (while (> size 0)
      (let ((start 0))
        (while (< start (length input))
          (let ((smaller (append (seq-take input start)
                                 (seq-drop input (+ start size)))))
            (if (ogent-fuzz--failure property smaller)
                (setq input smaller)
              (setq start (+ start size))))))
      (setq size (/ size 2)))
    input))

(defun ogent-fuzz-check (count generate property)
  "Fail the current test unless PROPERTY holds for COUNT generated inputs.
GENERATE returns one input, drawing all its choices from this library.
PROPERTY receives it and signals an error when violated.  An input that is
a list is shrunk before it is reported."
  (dotimes (index (* count ogent-fuzz-scale))
    (let* ((ogent-fuzz--state (1+ (% (+ (* ogent-fuzz-seed 7919)
                                        (* index 104729))
                                     2147483645)))
           (input (funcall generate)))
      (when (ogent-fuzz--failure property input)
        (let* ((small (if (proper-list-p input)
                          (ogent-fuzz--shrink property input)
                        input))
               (print-escape-newlines t))
          (ert-fail (format "Seed %d, input %d (OGENT_FUZZ_SEED=%d): %S fails with %S"
                            ogent-fuzz-seed index ogent-fuzz-seed small
                            (ogent-fuzz--failure property small))))))))

(provide 'ogent-fuzz)
;;; ogent-fuzz.el ends here
