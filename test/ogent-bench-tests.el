;;; ogent-bench-tests.el --- Keep the benchmarks running -*- lexical-binding: t; -*-

;;; Commentary:
;; Benchmarks run rarely.  Run each workload once, untimed, so that changes
;; which break one are noticed.  Larger variants of the same code are left out.

;;; Code:

(require 'ogent-test-helper)
(require 'ogent-bench)

(ert-deftest ogent-bench-workloads-do-their-work ()
  "Run each small workload and verify its result."
  (let ((small (seq-remove (lambda (workload)
                             (string-match-p "2000\\|5000" (car workload)))
                           ogent-bench--workloads)))
    (should (> (length small) 10))
    (dolist (workload small)
      (ert-info ((car workload) :prefix "Workload: ")
        (ogent-bench--call workload #'funcall)))))

(provide 'ogent-bench-tests)
;;; ogent-bench-tests.el ends here
