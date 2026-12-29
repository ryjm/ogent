;;; ogent-bench.el --- Headless benchmarks for ogent hot paths -*- lexical-binding: t; -*-

;;; Commentary:
;; Time context assembly, streaming, tool results, sessions and Armory scans
;; on generated fixtures.  Nothing contacts a provider or reads user files.
;;
;;   make bench                                  all workloads
;;   OGENT_BENCH_FILTER=stream make bench        workloads matching a regexp
;;   OGENT_BENCH_RUNS=15 make bench              timed runs per workload
;;   OGENT_BENCH_PROFILE=1 OGENT_BENCH_FILTER=NAME make bench
;;                                               hottest functions instead
;;
;; Each workload is set up afresh, run once to warm caches, then timed after a
;; garbage collection.  It returns a value that is checked, so a workload that
;; stops doing its work fails instead of looking fast.  Compare numbers only
;; between runs on the same idle machine.

;;; Code:

(require 'benchmark)
(require 'cl-lib)
(require 'org)
(require 'profiler)
(require 'ogent)
(require 'ogent-ui)
(require 'ogent-session)
(require 'ogent-tool-process)
(require 'ogent-armory-conversations)

(defvar ogent-bench--workloads nil
  "List of (NAME SETUP RUN) workloads, most recently defined first.
SETUP is called without arguments inside a fresh Org buffer.  RUN receives
its value and returns non-nil when it did the expected work.")

(defmacro ogent-bench-define (name setup lambda-list &rest body)
  "Define workload NAME, timing BODY with LAMBDA-LIST bound to SETUP's value."
  (declare (indent 3))
  `(push (list ,name (lambda () ,setup) (lambda ,lambda-list ,@body))
         ogent-bench--workloads))

(defvar ogent-bench--root nil
  "Directory for the files of the running workload.")

;;; Fixtures

(defun ogent-bench--insert-document (headings)
  "Insert a project with HEADINGS nested headings and go to its last one.
Every heading has a drawer, prose and a source block.  The last one refers
to eight others spread over the document."
  (insert "* Project\n")
  (dotimes (i headings)
    (insert (format "%s Topic %d\n:PROPERTIES:\n:OGENT_ID: topic-%d\n:CREATED: [2026-12-24 Thu]\n:END:\n"
                    (make-string (+ 2 (% i 4)) ?*) i i)
            "Some prose about the topic, long enough to wrap in a window.\n"
            "#+begin_src emacs-lisp\n(defun example (x)\n  (message \"%s\" x))\n#+end_src\n"
            "- first point\n- second point\n"))
  (insert "See " (mapconcat (lambda (i) (format "@topic-%d" (/ (* i headings) 8)))
                            (number-sequence 0 7) " ")
          "\n")
  (org-back-to-heading t))

(defun ogent-bench--request ()
  "Return a live request at point."
  (ogent-ui-prepare-response-block "question" nil '(:id "m" :backend b)))

(defun ogent-bench--chunks (count)
  "Return COUNT short chunks of Org text, split like model tokens."
  (let ((tokens ["The " "quick" " brown" " *" "bold" "*" " fox" ".\n" "- " "item"
                 "\n" "* " "Heading" "\n" "=code" "= " "and " "more" "\n\n"]))
    (cl-loop for i below count collect (aref tokens (% i (length tokens))))))

(declare-function org-element--cache-sync "org-element")

(defun ogent-bench--each-chunk (function chunks)
  "Call FUNCTION with each of CHUNKS, pausing between some of them.
Org updates its cache of the document when Emacs is idle, as it is while
waiting for more output.  Batch mode is never idle, so do that here."
  (let ((count 0))
    (dolist (chunk chunks)
      (funcall function chunk)
      (when (= 0 (% (cl-incf count) 100))
        (org-element--cache-sync (current-buffer))))))

(defun ogent-bench--stream (request chunks)
  "Send CHUNKS to REQUEST as gptel would, then finish it."
  (let ((callback (ogent-ui--make-callback (ogent-ui-request-id request)))
        (info (list :stream t :status "HTTP/2 200")))
    (ogent-bench--each-chunk (lambda (chunk) (funcall callback chunk info)) chunks)
    (funcall callback t info)
    (and (ogent-ui-request-closed request)
         (> (length (ogent-ui--response-body-text request))
            (* 2 (length chunks))))))

(defun ogent-bench--file (name text)
  "Write TEXT to NAME below the workload's directory and return its path."
  (let ((file (expand-file-name name ogent-bench--root)))
    (make-directory (file-name-directory file) t)
    (with-temp-file file (insert text))
    file))

;;; Context

;; Typing a prompt edits the buffer, so requests and completions never find
;; caches of the parsed document fresh.  Edit before each of them here, too.
(dolist (headings '(50 500 2000))
  (ogent-bench-define (format "context/build-after-edit-%d" headings)
                      (ogent-bench--insert-document headings) (_)
                      (save-excursion
                        (goto-char (point-max))
                        (insert "."))
                      (let ((dependencies (plist-get (ogent-context-build) :dependencies)))
                        (and (= (length dependencies) 8)
                             (cl-notany (lambda (dep) (plist-get dep :missing-p)) dependencies))))
  (ogent-bench-define (format "context/render-%d" headings)
                      (progn (ogent-bench--insert-document headings)
                             (goto-char (point-min))
                             (ogent-context-build))
                      (context)
                      (> (length (ogent-context-render-prompt "question" context))
                         (min (* headings 100) ogent-context-max-item-chars)))
  (ogent-bench-define (format "context/complete-after-edit-%d" headings)
                      (ogent-bench--insert-document headings) (_)
                      (goto-char (point-max))
                      (insert " @to")
                      (>= (length (nth 2 (ogent-context-completion-at-point))) headings)))

;;; Streaming

(dolist (count '(1000 5000))
  (ogent-bench-define (format "stream/chunks-%d" count)
                      (progn (insert "* Topic\n") (ogent-bench--chunks count)) (chunks)
                      (goto-char (point-min))
                      (ogent-bench--stream (ogent-bench--request) chunks)))

(ogent-bench-define "stream/chunks-1000-in-2000-headings"
                    (progn (ogent-bench--insert-document 2000) (ogent-bench--chunks 1000)) (chunks)
                    (goto-char (point-min))
                    (ogent-bench--stream (ogent-bench--request) chunks))

(ogent-bench-define "stream/close-with-300-row-table"
                    (mapconcat (lambda (i) (format "| %d | cell %d | x |\n" i (* i i)))
                               (number-sequence 0 299) "")
                    (table)
                    (erase-buffer)
                    (insert "* Topic\n")
                    (goto-char (point-min))
                    (let ((request (ogent-bench--request)))
                      (ogent-ui--append-response request table)
                      (ogent-ui--close-response request)
                      (string-search "|   0 | cell 0     | x |"
                                     (ogent-ui--response-body-text request))))

(ogent-bench-define "stream/history-200-exchanges"
                    (progn
                      (insert "* Topic\n")
                      (dotimes (i 200)
                        (insert (format "** Request: q%d\n:PROPERTIES:\n:OGENT_PROMPT: q%d\n:END:\n#+begin_src text :model m :status done\n%s#+end_src\n\n*** Response (m)\n%s\n"
                                        i i (string-join (make-list 40 "context line\n"))
                                        (string-join (make-list 20 "answer line\n"))))))
                    (_)
                    (= 400 (length (ogent-ui--conversation-history
                                    (current-buffer) (point-max) "m"))))

;;; Tools

(defvar ogent-bench--read-spec
  '(:name bench-read :function ignore :effects ((:kind read :risk low))
          :args ((:name "file_path" :type "string")
                 (:name "offset" :type "integer" :optional t)
                 (:name "content" :type "string" :optional t)))
  "Read-only tool that returns nothing.")

(ogent-bench-define "tools/call-1000" (make-string 1000 ?x) (text)
                    (let* ((ogent-tool-registry (cons ogent-bench--read-spec ogent-tool-registry))
                           (tool (ogent-tool-execution-wrapper ogent-bench--read-spec 'text)))
                      (dotimes (_ 1000 t) (funcall tool "file" 1 text))))

(ogent-bench-define "tools/call-100-with-ledger" (make-string 1000 ?x) (text)
                    (let* ((ogent-ledger-enabled t)
                           (ogent-ledger-file (expand-file-name "ledger.org" ogent-bench--root))
                           (ogent-tool-registry (cons ogent-bench--read-spec ogent-tool-registry))
                           (tool (ogent-tool-execution-wrapper ogent-bench--read-spec 'text)))
                      (dotimes (_ 100) (funcall tool "file" 1 text))
                      (> (file-attribute-size (file-attributes ogent-ledger-file)) 100000)))

(ogent-bench-define "tools/approve-call-1mb"
                    (string-join
                     (make-list 20000 "* a line of file content with fifty characters...\n"))
                    (text)
                    (let* ((written nil)
                           (spec (list :name 'bench-write :confirm t
                                       :function (lambda (_path content) (setq written content) "ok")
                                       :effects '((:kind write :risk high))
                                       :args '((:name "path" :type "string")
                                               (:name "content" :type "string"))))
                           (ogent-tool-registry (cons spec ogent-tool-registry)))
                      (cl-letf (((symbol-function 'read-char-choice) (lambda (&rest _) ?y)))
                        (funcall (ogent-tool-execution-wrapper spec 'text) "file" text))
                      (equal written text)))

(ogent-bench-define "tools/call-json-1mb" (make-string 1000000 ?é) (text)
                    (let* ((spec (append '(:name bench-big :args nil :effects ((:kind read)))
                                         (list :function (lambda () text))))
                           (ogent-tool-registry (cons spec ogent-tool-registry)))
                      (> (length (funcall (ogent-tool-execution-wrapper spec 'json))) 1000000)))

(ogent-bench-define "tools/truncate-10mb" (make-string 10000000 ?x) (text)
                    (< (length (ogent-tools--truncate-output text 30000)) 31000))

(ogent-bench-define "tools/read-pages-20000-lines"
                    (ogent-bench--file "big.txt"
                                       (mapconcat (lambda (i) (format "line %d of a long file\n" i))
                                                  (number-sequence 0 19999) ""))
                    (file)
                    (let ((offset 1) (lines 0))
                      (dotimes (_ 5)
                        (let ((page (ogent-tool-results-read file offset 1000)))
                          (cl-incf lines (length (plist-get page :lines)))
                          (setq offset (plist-get page :next_offset))))
                      (= lines 5000)))

(ogent-bench-define "tools/drawer-30kb"
                    (string-join (make-list 600 "* a line of tool output with forty chars\n"))
                    (text)
                    (erase-buffer)
                    (insert "* Topic\n")
                    (ogent-ui--insert-tool-drawer "write-file" (list :file_path "f" :content text) text)
                    (> (buffer-size) 45000))

(ogent-bench-define "tools/stream-output-5000-chunks"
                    (cl-loop for i below 5000 collect (format "line %d of the output\n" i)) (chunks)
                    (erase-buffer)
                    (let ((drawer (ogent-ui--insert-streaming-drawer "bash" '(:command "x"))))
                      (ogent-bench--each-chunk
                       (lambda (chunk) (ogent-ui--streaming-drawer-append drawer chunk)) chunks)
                      (ogent-ui--streaming-drawer-finalize drawer 'success 0)
                      (> (buffer-size) 100000)))

(ogent-bench-define "tools/structured-grep-500-files"
                    (progn
                      (dotimes (i 500)
                        (ogent-bench--file (format "d%d/f%d.txt" (% i 20) i) "needle\nother line\n"))
                      ogent-bench--root)
                    (root)
                    (= 500 (plist-get (ogent-tool-process-grep "needle" root) :total_matches)))

;;; Sessions and Armory

(ogent-bench-define "session/save-load-1mb"
                    (progn (insert "#+title: Bench\n\n")
                           (dotimes (i 10000) (insert (format "* Heading %d\nSome prose for the session.\n" i)))
                           (expand-file-name "session.org" ogent-bench--root))
                    (file)
                    (let ((ogent-session-directory ogent-bench--root))
                      (ogent-session-save file))
                    (let ((buffer (save-window-excursion (ogent-session-load file))))
                      (prog1 (= (with-current-buffer buffer (count-matches "^\\* Heading" (point-min)))
                                10000)
                        (kill-buffer buffer))))

(ogent-bench-define "session/history-300-files"
                    (progn
                      (dotimes (i 300)
                        (ogent-bench--file (format "s%d.org" i)
                                           (format "#+title: Session %d\n#+OGENT-SESSION-ID: s%d\n#+OGENT-SESSION-START: 2026-12-24 10:00:00\n\n* Chat\n%s"
                                                   i i (make-string 20000 ?x))))
                      ogent-bench--root)
                    (root)
                    (let ((ogent-session-directory root))
                      (save-window-excursion (ogent-history))
                      (= 300 (with-current-buffer "*ogent-history*"
                               (count-matches "^2026-12-24" (point-min) (point-max))))))

(ogent-bench-define "armory/list-200-conversations"
                    (progn
                      (dotimes (i 200)
                        (ogent-armory-conversation-create
                         ogent-bench--root
                         (list :id (format "c%d" i) :title (format "Conversation %d" i)
                               :agent "editor" :status "done" :started "2026-12-24T10:00:00-0800"
                               :body (make-string 2000 ?x))))
                      ogent-bench--root)
                    (root)
                    (= 200 (length (ogent-armory-conversation-list root))))

;;; Runner

(defun ogent-bench--call (workload function)
  "Set up WORKLOAD in private state and call FUNCTION with a runner thunk."
  (pcase-let ((`(,name ,setup ,run) workload))
    (let ((ogent-bench--root (make-temp-file "ogent-bench-" t))
          (ogent-ui--request-table (make-hash-table :test #'equal))
          (ogent-ui--request-history nil)
          (ogent-pinned-context nil)
          (ogent-ledger-enabled nil)
          (ogent-analytics-enabled nil)
          (ogent-auto-scroll nil)
          (timer-list nil)
          (inhibit-message t))
      (unwind-protect
          (with-temp-buffer
            (org-mode)
            (let ((value (funcall setup)))
              (funcall function
                       (lambda ()
                         (unless (funcall run value)
                           (error "Workload %s did not do its work" name))))))
        (delete-directory ogent-bench--root t)))))

(defun ogent-bench--median (numbers)
  "Return the median of NUMBERS."
  (nth (/ (length numbers) 2) (sort (copy-sequence numbers) #'<)))

(defun ogent-bench--measure (workload runs)
  "Return RUNS measurements of WORKLOAD as (SECONDS GCS GC-SECONDS) lists."
  (ogent-bench--call
   workload
   (lambda (thunk)
     (funcall thunk)
     (cl-loop repeat runs
              do (garbage-collect)
              collect (benchmark-call thunk 1)))))

(defun ogent-bench--profile (workload)
  "Print the functions in which WORKLOAD spends the most CPU time."
  (let ((self (make-hash-table :test #'equal))
        (total (make-hash-table :test #'equal))
        (samples 0))
    (ogent-bench--call
     workload
     (lambda (thunk)
       (funcall thunk)
       (profiler-cpu-start profiler-sampling-interval)
       (let ((end (+ (float-time) 3)))
         (while (< (float-time) end) (funcall thunk)))
       (profiler-cpu-stop)
       (maphash
        (lambda (backtrace count)
          (let ((names (cl-loop for frame across backtrace
                                when frame collect
                                (if (symbolp frame) (symbol-name frame) "(lambda)"))))
            (cl-incf samples count)
            (when names (cl-incf (gethash (car names) self 0) count))
            (dolist (name (delete-dups names))
              (cl-incf (gethash name total 0) count))))
        (profiler-cpu-log))))
    (princ (format "\n%s: %d samples\n" (car workload) samples))
    (dolist (column (list (cons "self" self) (cons "total" total)))
      (princ (format "  %s:\n" (car column)))
      (let (entries)
        (maphash (lambda (name count) (push (cons count name) entries)) (cdr column))
        (pcase-dolist (`(,count . ,name)
                       (seq-take (sort entries (lambda (a b) (> (car a) (car b)))) 25))
          (princ (format "    %5.1f%%  %s\n" (/ (* 100.0 count) (max 1 samples)) name)))))))

(defun ogent-bench--report (workload runs)
  "Print one table row for RUNS measurements of WORKLOAD."
  (let ((results (ogent-bench--measure workload runs)))
    (cl-flet ((ms (function column)
                (* 1000 (funcall function (mapcar column results)))))
      (princ (format "| %s | %.2f | %.2f | %.2f | %d | %.2f |\n"
                     (car workload)
                     (ms #'ogent-bench--median #'car)
                     (ms #'seq-min #'car)
                     (ms #'seq-max #'car)
                     (ogent-bench--median (mapcar #'cadr results))
                     (ms #'ogent-bench--median #'caddr))))))

(defun ogent-run-benchmarks ()
  "Run the selected benchmarks and print a table, times in milliseconds.
Exit with status 1 when a workload signals or does not do its work."
  (let* ((filter (or (getenv "OGENT_BENCH_FILTER") ""))
         (runs (max 1 (string-to-number (or (getenv "OGENT_BENCH_RUNS") "7"))))
         (workloads (seq-filter (lambda (workload)
                                  (string-match-p filter (car workload)))
                                (reverse ogent-bench--workloads)))
         (backtrace-on-error-noninteractive nil)
         (failed nil))
    (unless (byte-code-function-p (symbol-function 'ogent-context-build))
      (error "Benchmarks need compiled code; run `make bench'"))
    (unless workloads
      (error "No workload matches the regexp %S" filter))
    (if (getenv "OGENT_BENCH_PROFILE")
        (mapc #'ogent-bench--profile workloads)
      (princ (format "Emacs %s, Org %s, %d runs per workload\n\n"
                     emacs-version (org-version) runs))
      (princ "| workload | median ms | min | max | GCs | GC ms |\n|-\n")
      (dolist (workload workloads)
        (condition-case err
            (ogent-bench--report workload runs)
          (error
           (setq failed t)
           (princ (format "| %s | failed: %s |\n"
                          (car workload) (error-message-string err))))))
      (when failed (kill-emacs 1)))))

(provide 'ogent-bench)

;;; ogent-bench.el ends here
