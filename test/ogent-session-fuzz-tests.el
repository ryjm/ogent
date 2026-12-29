;;; ogent-session-fuzz-tests.el --- Session and request properties -*- lexical-binding: t; -*-

;;; Commentary:
;; Save and reload pseudo-random conversations, and send pseudo-random text
;; and parameters through the helpers that prepare gptel requests.

;;; Code:

(require 'ogent-test-helper)
(require 'ogent-fuzz)
(require 'ogent-session)
(require 'ogent-gptel)
(require 'ogent-models)

(defconst ogent-session-fuzz--lines
  ["#+title: Old title" "#+TITLE:" "#+author: me" "#+OGENT-SESSION-ID: stale"
   "#+OGENT-SESSION-MODELS: a, b" "" "" "  " "* Heading" "text é 語 😀"
   "#+begin_src org" "#+end_src" "#+begin_quote" "Note: x" "nul \0" "cr \r"
   "- item" "#+results:" ":PROPERTIES:" ":END:"]
  "Lines from which conversations are built.")

(defun ogent-session-fuzz--body (text)
  "Return TEXT from its first line that is neither keyword nor blank."
  (let ((lines (split-string text "\n")))
    (while (and lines
                (string-match-p "\\`\\(?:#\\+[^: \t]+:.*\\|[ \t]*\\)\\'" (car lines)))
      (pop lines))
    (string-join lines "\n")))

(ert-deftest ogent-session-fuzz-conversations-survive-reloading ()
  "Preserve the conversation across repeated saves and reloads."
  (let* ((ogent-session-directory (ogent-test--provision-store-directory 'session))
         (file (expand-file-name "fuzz.org" ogent-session-directory))
         (inhibit-message t)
         (saved (lambda ()
                  (with-temp-buffer
                    (let ((coding-system-for-read 'utf-8-unix))
                      (insert-file-contents file))
                    (buffer-string)))))
    (save-window-excursion
      (ogent-fuzz-check
       80
       (lambda ()
         (append (ogent-fuzz-list
                  10 (lambda () (ogent-fuzz-pick ogent-session-fuzz--lines)))
                 (when (= 0 (ogent-fuzz-int 4))
                   (list (format "raw %c" (unibyte-char-to-multibyte
                                           (+ 128 (ogent-fuzz-int 128))))))))
       (lambda (lines)
         (let ((text (string-join lines "\n")))
           (with-temp-buffer
             (rename-buffer "ogent-fuzz-session" t) ; the default title
             (org-mode)
             (insert text)
             (when (> (buffer-size) 2)
               (narrow-to-region 2 (point-max)))
             (ogent-session-save file))
           (let ((first (funcall saved)))
             (should (string-suffix-p (ogent-session-fuzz--body text) first))
             (dotimes (_ 2)
               (let ((buffer (ogent-session-load file)))
                 (unwind-protect
                     (with-current-buffer buffer
                       (should (equal (buffer-string) first))
                       (insert "x")
                       (delete-char -1)
                       (ogent-session-save))
                   (kill-buffer buffer))))
             (should (equal (funcall saved) first)))))))))

(ert-deftest ogent-session-fuzz-metadata-round-trips ()
  "Verify that titles, models and projects survive a round trip."
  (let ((text (lambda ()
                (string-trim
                 (ogent-fuzz-text ["a" " " ":" "#+" "é語" "%s" "\\1" "*" "[x]"] 8)))))
    (ogent-fuzz-check
     150
     (lambda ()
       (list (concat "t" (funcall text))
             (ogent-fuzz-list 4 (lambda () (concat "m" (funcall text))))
             (concat "/p" (funcall text))
             ;; Noon UTC is never a local hour that daylight saving repeats.
             (+ 43200 (* 86400 (ogent-fuzz-int 20000)))))
     (pcase-lambda (`(,title ,models ,project ,time))
       (when time
         (with-temp-buffer
           (org-mode)
           (insert (ogent-persist--format-metadata-header
                    (list :id "id" :title title :models models
                          :project project :start-time time)))
           (let ((read (ogent-persist--parse-metadata-from-buffer)))
             (should (equal (plist-get read :title) title))
             (should (equal (plist-get read :models) models))
             (should (equal (plist-get read :project) project))
             (should (time-equal-p (plist-get read :start-time) time)))))))))

;;; Request preparation

(ert-deftest ogent-session-fuzz-prompt-text-is-serializable ()
  "Check that prompt text serializes and valid text stays intact."
  (ogent-fuzz-check
   300
   (lambda ()
     (ogent-fuzz-list
      6 (lambda ()
          (pcase (ogent-fuzz-int 4)
            (0 (string (unibyte-char-to-multibyte (+ 128 (ogent-fuzz-int 128)))))
            (1 (unibyte-string (ogent-fuzz-int 256)))
            (_ (ogent-fuzz-pick ["a" "é" "語" "😀" "\0" "\n" "\uFFFF"]))))))
   (lambda (pieces)
     (let* ((text (apply #'concat pieces))
            (safe (ogent-gptel-safe-text text)))
       (should (equal (json-parse-string (json-serialize safe)) safe))
       (should (= (length safe) (length text)))
       (should (equal (ogent-gptel-safe-text safe) safe))
       (when (ignore-errors (json-serialize text))
         (should (equal safe text)))))))

(ert-deftest ogent-session-fuzz-merged-parameters-prefer-overrides ()
  "Check that overrides win without mutating request parameters."
  (let ((plist (lambda ()
                 (cl-loop for key in '(:a :b :c)
                          when (= 0 (ogent-fuzz-int 2))
                          append (list key (list (ogent-fuzz-int 9)))))))
    (ogent-fuzz-check
     100
     (lambda () (list (funcall plist) (funcall plist)))
     (pcase-lambda (`(,params ,overrides))
       (let* ((before (copy-tree params))
              (merged (ogent-gptel--merge-params params overrides)))
         (dolist (key '(:a :b :c))
           (should (equal (plist-get merged key)
                          (plist-get (if (plist-member overrides key)
                                         overrides params)
                                     key))))
         (when merged (setcar (cadr merged) 'changed))
         (should (equal params before)))))))

(provide 'ogent-session-fuzz-tests)
;;; ogent-session-fuzz-tests.el ends here
