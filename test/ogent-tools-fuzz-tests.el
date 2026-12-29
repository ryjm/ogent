;;; ogent-tools-fuzz-tests.el --- Tool pipeline properties -*- lexical-binding: t; -*-

;;; Commentary:
;; Send pseudo-random calls, files and process output through the tool
;; contract, approval, execution, result and ledger layers.

;;; Code:

(require 'ogent-test-helper)
(require 'ogent-fuzz)
(require 'ogent-models)
(require 'ogent-tools)
(require 'ogent-tool-contract)
(require 'ogent-tool-approval)
(require 'ogent-tool-execution)
(require 'ogent-tool-process)
(require 'ogent-tool-results)
(require 'ogent-ui-toolcalls)

(defconst ogent-tools-fuzz--fragments
  (vector "a" "word" " " "\n" "\n" "\r\n" "\t" "é" "語" "😀" "* h\n" "\\" "\""
          "#+end_src\n" ":END:\n" "<OLD>")
  "Building blocks for text content.")

(defun ogent-tools-fuzz--text (limit)
  "Return text of fewer than LIMIT fragments."
  (ogent-fuzz-text ogent-tools-fuzz--fragments limit))

(defun ogent-tools-fuzz--value (&optional depth)
  "Return a pseudo-random value as parsed from JSON, nested up to DEPTH."
  (let ((nested (lambda () (ogent-tools-fuzz--value (1- (or depth 2))))))
    (pcase (ogent-fuzz-int (if (equal depth 0) 8 10))
      (0 (ogent-tools-fuzz--text 5))
      (1 (- (ogent-fuzz-int 20) 10))
      (2 1.5)
      (3 t)
      (4 :json-false)
      (5 nil)
      (6 :null)
      (7 "")
      (8 (vconcat (ogent-fuzz-list 4 nested)))
      (_ (cl-loop repeat (ogent-fuzz-int 3)
                  append (list (ogent-fuzz-pick [:a :b :c]) (funcall nested)))))))

(defun ogent-tools-fuzz--bytes (file)
  "Return the contents of FILE as a unibyte string."
  (with-temp-buffer
    (set-buffer-multibyte nil)
    (insert-file-contents-literally file)
    (buffer-string)))

(defun ogent-tools-fuzz--write-bytes (file bytes)
  "Write the unibyte string BYTES to FILE."
  (let ((coding-system-for-write 'no-conversion))
    (with-temp-file file
      (set-buffer-multibyte nil)
      (insert bytes))))

;;; Contract

(defun ogent-tools-fuzz--accepts-p (argument value)
  "Return non-nil when VALUE is valid for ARGUMENT, a (NAME TYPE OPTIONAL) list."
  (pcase-let ((`(,_ ,type ,optional) argument))
    (or (and optional (null value))
        (pcase type
          ("string" (stringp value))
          ("integer" (integerp value))
          ("number" (numberp value))
          ("boolean" (memq value '(t nil :json-false)))
          ((or "array" "object")
           (or (listp value) (and (equal type "array") (vectorp value))))))))

(ert-deftest ogent-tools-fuzz-contract-accepts-exactly-valid-calls ()
  "Normalize valid calls and reject invalid ones with a `user-error'."
  (let ((arguments '(("file_path" "string" nil) ("max_count" "integer" t)
                     ("ratio" "number" t) ("replace_all" "boolean" t)
                     ("items" "array" nil) ("options" "object" t))))
    (ogent-fuzz-check
     400
     (lambda ()
       (append
        (cl-loop for argument in arguments
                 unless (= 0 (ogent-fuzz-int 6))
                 collect
                 (cons (car argument)
                       (if (= 0 (ogent-fuzz-int 3))
                           (ogent-tools-fuzz--value)
                         (pcase (cadr argument)
                           ("string" "text") ("integer" 3) ("number" 0.5)
                           ("boolean" :json-false) ("array" [1 "x"])
                           (_ '(:a 1))))))
        (when (= 0 (ogent-fuzz-int 8))
          (list (cons (ogent-fuzz-pick ["file_path" "unknown" ""]) "again")))))
     (lambda (pairs)
       (let* ((spec (list :name 'fuzz
                          :args (mapcar (pcase-lambda (`(,name ,type ,optional))
                                          (list :name name :type type
                                                :optional optional))
                                        arguments)))
              (names (mapcar #'car pairs))
              (valid (and (equal names (seq-uniq names))
                          (seq-every-p (lambda (name) (assoc name arguments)) names)
                          (seq-every-p
                           (lambda (argument)
                             (if-let ((pair (assoc (car argument) pairs)))
                                 (ogent-tools-fuzz--accepts-p argument (cdr pair))
                               (nth 2 argument)))
                           arguments))))
         ;; Every spelling of the names behaves alike.
         (dolist (spell (list (lambda (name) (intern (concat ":" name)))
                              (lambda (name)
                                (intern (concat ":" (string-replace "_" "-" name))))
                              #'identity))
           (let* ((call (cl-loop for (name . value) in pairs
                                 append (list (funcall spell name) value)))
                  (values (condition-case nil
                              (ogent-tool-contract-values spec call)
                            (user-error 'refused))))
             (if (not valid)
                 (should (eq values 'refused))
               (should (= (length values) (length arguments)))
               (cl-loop for (name type) in arguments
                        for value in values
                        for given = (cdr (assoc name pairs))
                        do (should (equal value (if (equal type "boolean")
                                                    (eq given t)
                                                  given))))))))))))

(ert-deftest ogent-tools-fuzz-contract-refuses-malformed-argument-lists ()
  "Reject malformed argument lists with a `user-error'."
  (dolist (args '("text" 42 [1 2] (:a) (:a 1 . 2) (nil nil) (1 2) ("x" 1)
                  ((:a 1) 2)))
    (should-error (ogent-tool-contract-values
                   '(:name fuzz :args ((:name "a" :type "string"))) args)
                  :type 'user-error)))

;;; Approval

(ert-deftest ogent-tools-fuzz-approval-follows-documented-precedence ()
  "Check the precedence of approval rules."
  (let ((ogent-tool-registry
         '((:name read-note :effects ((:kind read :risk low)))
           (:name save-note :effects ((:kind write :risk high)))
           (:name ask-note :confirm t :effects ((:kind read :risk low))))))
    (ogent-fuzz-check
     200
     (lambda ()
       (list (ogent-fuzz-pick ["read-note" "save-note" "ask-note"])
             (/= 0 (ogent-fuzz-int 5))
             (ogent-fuzz-list 3 (lambda () (ogent-fuzz-pick
                                            ["read-note" "save-note" "ask-note"])))
             (ogent-fuzz-list 3 (lambda () (ogent-fuzz-pick
                                            ["read-note" "save-note(*)" "ask_note"
                                             "other" "save-note(title:draft*)"])))))
     (pcase-lambda (`(,name ,ask ,denied ,allowed))
       (when name
         (let ((ogent-tool-require-approval ask)
               (ogent-tool--denied-tools denied)
               (ogent-tool-allow-list allowed)
               (allow-names (mapcar (lambda (pattern)
                                      (string-replace
                                       "_" "-" (car (split-string pattern "("))))
                                    allowed)))
           (should (eq (ogent-tool-approval-check name '(:title "draft 1") t)
                       (cond ((not ask) 'approved)
                             ((member name denied) 'denied)
                             ((member name allow-names) 'approved)
                             ((equal name "read-note") 'approved)
                             (t 'required))))))))))

(ert-deftest ogent-tools-approval-answers-last-as-documented ()
  "Apply only persistent approval decisions to later calls."
  (let ((ogent-tool-registry
         '((:name save-note :effects ((:kind write :risk high))))))
    (dolist (case '((?y approved required) (?n denied required)
                    (?a approved approved) (?e denied denied)))
      (let ((ogent-tool-allow-list nil)
            (ogent-tool--denied-tools nil)
            (ogent-tool-require-approval t)
            (args '(:title "draft")))
        (cl-letf (((symbol-function 'ogent-ui-approval-read)
                   (lambda (&rest _) (car case)))
                  ((symbol-function 'customize-save-variable) #'set))
          (should (eq (ogent-tool-approval-check "save-note" args) (nth 1 case)))
          (should (eq (ogent-tool-approval-check "save-note" args t)
                      (nth 2 case))))))))

;;; Execution

(ert-deftest ogent-tools-fuzz-execution-delivers-one-serializable-result ()
  "Deliver one usable answer even when a tool signals an error."
  (ogent-fuzz-check
   150
   (lambda ()
     (list (ogent-fuzz-pick
            (vector (ogent-tools-fuzz--value) (ogent-tools-fuzz--text 6)
                    (format "raw %c" (unibyte-char-to-multibyte
                                      (+ 128 (ogent-fuzz-int 128))))
                    "caf\351" '((a . 1) (b . "x")) 'symbol [1 nil]
                    (make-hash-table) (current-buffer)))
           (ogent-fuzz-pick [return signal twice])
           (ogent-fuzz-pick [nil t])
           (ogent-fuzz-pick [text json])))
   (pcase-lambda (`(,value ,behavior ,async ,format))
     (let* ((run (lambda (&optional done)
                   (when (eq behavior 'signal) (error "Tool %s" "failed"))
                   (if (not done) value
                     (funcall done value)
                     (when (eq behavior 'twice) (funcall done "again")))))
            (ogent-ledger-enabled nil)
            (inhibit-message t)
            (ogent-tool-registry
             (list (list :name 'fuzz :async async :function run :args nil
                         :effects '((:kind read)))))
            (tool (ogent-tool-execution-wrapper (car ogent-tool-registry) format))
            (results nil))
       (if async
           (funcall tool (lambda (result) (push result results)))
         (push (funcall tool) results))
       (should (= (length results) 1))
       (when (stringp (car results))
         (should (json-serialize (car results))))
       (when (eq format 'json)
         (should (member (plist-get (json-parse-string (car results)
                                                       :object-type 'plist)
                                    :status)
                         '("ok" "error"))))
       (when (and (eq behavior 'signal) (eq format 'text))
         (should (string-prefix-p "Tool error: " (car results))))))))

(ert-deftest ogent-tools-fuzz-copies-are-equal-and-independent ()
  "Copy call data without sharing lists with the source."
  (ogent-fuzz-check
   200
   (lambda () (list (ogent-tools-fuzz--value 3) (ogent-tools-fuzz--value 3)))
   (lambda (values)
     (pcase-let ((`(,left ,right) values))
       (let ((copy (ogent-tool-execution-copy-data left)))
         (should (equal copy left))
         (should-not (and (consp left) (eq copy left)))
         (should (ogent-tool-execution-snapshot-equal-p copy left))
         (should (eq (and (ogent-tool-execution-snapshot-equal-p left right) t)
                     (equal left right))))))))

;;; Ledger

(ert-deftest ogent-tools-fuzz-ledger-events-read-back ()
  "Read each ledger event from its own block."
  (let* ((file (expand-file-name
                "ledger.org" (ogent-test--provision-store-directory 'ledger)))
         (ogent-ledger-enabled t)
         (ogent-ledger-file file))
    (ogent-fuzz-check
     60
     (lambda () (ogent-fuzz-list 5 #'ogent-tools-fuzz--value))
     (lambda (values)
       (when (file-exists-p file) (delete-file file))
       (let ((events (mapcar (lambda (value)
                               (ogent-ledger-record 'fuzz (list :value value)))
                             values)))
         (with-temp-buffer
           (when events (insert-file-contents file))
           (org-mode)
           (should (equal (org-element-map (org-element-parse-buffer) 'src-block
                            (lambda (block)
                              (read (org-element-property :value block))))
                          events))))))))

;;; Files

(ert-deftest ogent-tools-fuzz-edits-touch-only-the-match ()
  "Preserve every byte outside the match across file encodings."
  (let ((file (expand-file-name
               "file" (ogent-test--provision-store-directory 'tools))))
    (ogent-fuzz-check
     250
     (lambda ()
       (append
        (when (= 0 (ogent-fuzz-int 5)) (list "\357\273\277"))
        (let ((pieces (ogent-fuzz-pick
                       [["one" "\r\n" "\303\251"] ["one" "\n" "\303\251" "\r"]
                        ["one" "\n" "\351" "\344\r\n"] ["one" "\n" "\0" "\303\251"]
                        ["\377" "\376" "\n" "\200" "\e$B" "\303"]])))
          (append (ogent-fuzz-list 6 (lambda () (ogent-fuzz-pick pieces)))
                  (list "<OLD>")
                  (ogent-fuzz-list 6 (lambda () (ogent-fuzz-pick pieces)))))))
     (lambda (pieces)
       (when (= 1 (cl-count "<OLD>" pieces :test #'equal))
         (let ((before (apply #'concat pieces)))
           (ogent-tools-fuzz--write-bytes file before)
           (if (string-match-p "\\`\\(?:\376\377\\|\377\376\\)" before)
               ;; Marked as UTF-16, so the ASCII match is not in the text.
               (progn
                 (should-error (ogent-tool--edit-file file "<OLD>" "<new>")
                               :type 'user-error)
                 (should (equal (ogent-tools-fuzz--bytes file) before)))
             (ogent-tool--edit-file file "<OLD>" "<new>")
             (should (equal (ogent-tools-fuzz--bytes file)
                            (apply #'concat
                                   (cl-substitute "<new>" "<OLD>" pieces
                                                  :test #'equal)))))))))))

(ert-deftest ogent-tools-fuzz-structured-pages-rebuild-the-file ()
  "Rebuild the file from pages within the requested budget."
  (let ((file (expand-file-name
               "file" (ogent-test--provision-store-directory 'tools))))
    (ogent-fuzz-check
     150
     (lambda ()
       (list (ogent-tools-fuzz--text 40) (1+ (ogent-fuzz-int 20))
             (1+ (ogent-fuzz-int 5))))
     (pcase-lambda (`(,text ,budget ,limit))
       (when limit
         (let ((coding-system-for-write 'utf-8-unix))
           (with-temp-file file (insert text)))
         (let ((ogent-tools-max-output-chars budget)
               (coding-system-for-read 'utf-8-unix)
               (offset 1) (column 1) (more t) (rebuilt ""))
           (while more
             (let ((page (ogent-tool-results-read file offset limit column)))
               (should (<= (length (plist-get page :content)) budget))
               (should (<= (length (plist-get page :lines)) limit))
               (seq-doseq (line (plist-get page :lines))
                 (setq rebuilt
                       (concat rebuilt (plist-get line :text)
                               (unless (eq (plist-get line :partial) t) "\n"))))
               (setq more (eq (plist-get page :has_more) t))
               (when more
                 ;; Each continuation makes progress.
                 (should (or (> (plist-get page :next_offset) offset)
                             (> (plist-get page :next_column) column)))
                 (setq offset (plist-get page :next_offset)
                       column (plist-get page :next_column)))))
           (should (equal rebuilt
                          (if (or (string-empty-p text)
                                  (string-suffix-p "\n" text))
                              text
                            (concat text "\n"))))))))))

(ert-deftest ogent-tools-fuzz-glob-matches-reference ()
  "Compare glob component matching with a reference regexp."
  (ogent-fuzz-check
   600
   (lambda ()
     (let ((path (lambda (parts)
                   (string-join
                    (cons (ogent-fuzz-pick parts)
                          (ogent-fuzz-list 4 (lambda () (ogent-fuzz-pick parts))))
                    "/"))))
       (list (funcall path ["**" "**" "*" "a" "b" "a*" "?" "*.el" "a?b*"])
             (funcall path ["a" "b" "ab" "axb.el" "x.el" "a.b"]))))
   (pcase-lambda (`(,pattern ,path))
     (when path
       (let* ((parts (split-string pattern "/"))
              (regexp
               (cl-loop
                for (part . more) on parts
                concat (if (equal part "**")
                           (if more "\\(?:[^/]+/\\)*" "\\(?:[^/]+\\(?:/[^/]+\\)*\\)?")
                         (concat (replace-regexp-in-string
                                  "[*?.]" (lambda (char)
                                            (pcase char
                                              ("*" "[^/]*") ("?" "[^/]") (_ "\\.")))
                                  part t t)
                                 (when more "/"))))))
         ;; A final ** also matches the directory itself.
         (should (eq (and (ogent-tools--glob-match-p pattern path) t)
                     (and (string-match-p (concat "\\`" regexp "\\'")
                                          (if (and (equal (car (last parts)) "**")
                                                   (cdr parts)
                                                   (not (string-match-p
                                                         (concat "\\`" regexp "\\'")
                                                         path)))
                                              (concat path "/")
                                            path))
                          t))))))))

(ert-deftest ogent-tools-fuzz-truncation-keeps-a-marked-prefix ()
  "Keep short output intact and mark truncated prefixes."
  (ogent-fuzz-check
   200
   (lambda () (list (ogent-tools-fuzz--text 12) (ogent-fuzz-int 30)))
   (pcase-lambda (`(,text ,limit))
     (when limit
       (let ((result (ogent-tools--truncate-output text limit)))
         (if (<= (length text) limit)
             (should (eq result text))
           (should (string-prefix-p (concat (substring text 0 limit)
                                            "\n\n[Output truncated.")
                                    result))))))))

;;; Processes

(ert-deftest ogent-tools-fuzz-processes-finish-once-within-budget ()
  "Check that each process finishes once within the output budget."
  (ogent-fuzz-check
   5
   (lambda ()
     (cons (list "printf ready" nil)
           (ogent-fuzz-list
            7 (lambda ()
                (list (ogent-fuzz-pick
                       ["printf 'a\\377\\303\\251'" "printf err >&2; exit 3" "true"
                        "yes flood | head -c 5000" "sleep 5" "kill -9 $$"
                        "printf 'split \\303'; sleep 0.02; printf '\\251'"])
                      (ogent-fuzz-pick [nil nil t]))))))
   (lambda (commands)
     (let ((ogent-tools-max-output-chars 200)
           (ogent-tools--active-processes nil)
           (default-directory temporary-file-directory)
           (ogent-tools-project-root temporary-file-directory)
           (finished nil))
       (cl-loop
        for (command cancel) in commands
        for index from 0
        do (let* ((index index)
                  (process (ogent-tool-process-bash-async
                            command nil 0.3
                            (lambda (data failure)
                              (should-not failure)
                              (push (cons index data) finished)))))
             (when cancel (ogent-tool-process-cancel process))))
       (let ((deadline (+ (float-time) 5)))
         (while (and (length< finished (length commands))
                     (< (float-time) deadline))
           (accept-process-output nil 0.01)))
       (accept-process-output nil 0.01)
       (should (equal (sort (mapcar #'car finished) #'<)
                      (number-sequence 0 (1- (length commands)))))
       (should-not ogent-tools--active-processes)
       (pcase-dolist (`(,index . ,data) finished)
         (let ((output (concat (plist-get data :stdout) (plist-get data :stderr))))
           (should (<= (length output) 200))
           (should (json-serialize data :false-object :json-false
                                   :null-object :json-null))
           (unless (cadr (nth index commands))
             (pcase (car (nth index commands))
               ("printf ready" (should (equal output "ready")))
               ("printf 'a\\377\\303\\251'" (should (equal output "a\uFFFDé")))
               ("yes flood | head -c 5000"
                (should (eq (plist-get data :truncated) t)))
               ("sleep 5" (should (eq (plist-get data :timed_out) t)))
               ("printf 'split \\303'; sleep 0.02; printf '\\251'"
                (should (equal output "split é")))))))))))

(provide 'ogent-tools-fuzz-tests)
;;; ogent-tools-fuzz-tests.el ends here
