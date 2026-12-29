;;; ogent-armory-data-tests.el --- Tests for Armory data pages -*- lexical-binding: t; -*-

;;; Commentary:
;; Tests for page file operations, metadata preservation, export, and viewer
;; dispatch.

;;; Code:

(require 'cl-lib)
(require 'ogent-test-helper)
(require 'ogent-armory)
(require 'ogent-armory-data)
(require 'org)
(require 'seq)

(defmacro ogent-armory-data-test-with-temp-dir (var &rest body)
  "Bind VAR to a temporary Armory directory while running BODY."
  (declare (indent 1) (debug t))
  `(let ((,var (ogent-test--provision-store-directory 'armory-data)))
     ,@body))

(defun ogent-armory-data-test--slurp (file)
  "Return FILE contents as a string."
  (with-temp-buffer
    (insert-file-contents file)
    (buffer-string)))

(ert-deftest ogent-armory-data-page-operations-preserve-metadata-and-links ()
  "Create, rename, move, delete, and export keep Org metadata usable."
  (ogent-armory-data-test-with-temp-dir root
    (ogent-armory-scaffold root "Company" :kind "root" :create-editor nil)
    (let* ((alpha (ogent-armory-page-create
                   root
                   "Alpha Page"
                   :path "notes/alpha.org"
                   :tags '("research")
                   :body "Alpha body."))
           (linker (ogent-armory-page-create
                    root
                    "Linker"
                    :path "linker.org"
                    :body "See [[file:notes/alpha.org][Alpha]]."))
           (renamed (ogent-armory-page-rename root alpha "Beta Page")))
      (should (string-suffix-p "beta-page.org" renamed))
      (should-not (file-exists-p alpha))
      (let ((page (ogent-armory-page-read renamed)))
        (should (equal (plist-get page :title) "Beta Page"))
        (should (member "research" (plist-get page :tags))))
      (should (string-match-p "notes/beta-page.org"
                              (ogent-armory-data-test--slurp linker)))
      (let* ((moved (ogent-armory-page-move root renamed "archive"))
             (page (ogent-armory-page-read moved))
             (exported (ogent-armory-page-export moved 'html))
             (trashed (ogent-armory-page-delete root moved)))
        (should (string-match-p "archive" (plist-get page :dir)))
        (should (file-exists-p exported))
        (should (string-match-p ".armory-state/trash" trashed))
        (should (file-exists-p trashed))
        (should-not (file-exists-p moved))))))

(ert-deftest ogent-armory-data-move-preserves-drafts-and-relative-links ()
  "Refuse dirty references and leave unrelated drafts unsaved."
  (ogent-armory-data-test-with-temp-dir root
    (let* ((page (ogent-armory-page-create root "Page" :body "[[file:other.org]]"))
           (other (ogent-armory-page-create root "Other"))
           (links (ogent-armory-page-create
                   root "Links" :path "notes/links.org"
                   :body "[[file:../page.org][A]] [[file:../page.org::1][B]]"))
           (original (ogent-armory-data-test--slurp other))
           (draft (find-file-noselect other))
           (visitor (find-file-noselect links)))
      (unwind-protect
          (progn
            (with-current-buffer draft (insert "[[file:page.org]]\n"))
            (should-error (ogent-armory-page-move root page "archive")
                          :type 'user-error)
            (with-current-buffer draft
              (revert-buffer t t t)
              (insert "Unsaved"))
            (with-current-buffer visitor (insert "Draft"))
            (should-error (ogent-armory-page-move root page "archive")
                          :type 'user-error)
            (should (file-exists-p page))
            (should (buffer-modified-p visitor))
            (with-current-buffer visitor (revert-buffer t t t))
            (let ((moved (ogent-armory-page-move root page "archive")))
              (should (string-search "[[file:../other.org]]"
                                     (ogent-armory-data-test--slurp moved))))
            (with-current-buffer visitor
              (should (string-search "[[file:../archive/page.org][A]]"
                                     (buffer-string)))
              (should (string-search "[[file:../archive/page.org::1][B]]"
                                     (buffer-string))))
            (should (buffer-modified-p draft))
            (should (equal original (ogent-armory-data-test--slurp other))))
        (dolist (buffer (list draft visitor))
          (with-current-buffer buffer (set-buffer-modified-p nil))
          (kill-buffer buffer))))))

(ert-deftest ogent-armory-data-rename-rolls-back-interrupted-rewrites ()
  "Restore all originals when a later link update fails."
  (ogent-armory-data-test-with-temp-dir root
    (let* ((page (ogent-armory-page-create root "Page"))
           (a (ogent-armory-page-create root "A" :body "[[file:page.org]]"))
           (b (ogent-armory-page-create root "B" :body "[[file:page.org]]"))
           (files (list page a b))
           (before (mapcar #'ogent-armory-data-test--slurp files))
           (write (symbol-function 'ogent-file-write-atomically))
           (count 0))
      (cl-letf (((symbol-function 'ogent-file-write-atomically)
                 (lambda (file)
                   (if (= 2 (cl-incf count))
                       (error "Interrupted write")
                     (funcall write file)))))
        (should-error (ogent-armory-page-rename root page "Longer name")))
      (should (= count 2))
      (should-not (file-exists-p (expand-file-name "longer-name.org" root)))
      (should (equal before (mapcar #'ogent-armory-data-test--slurp files))))))

(ert-deftest ogent-armory-data-records-classify-files ()
  "Data records classify pages and common viewer file types."
  (ogent-armory-data-test-with-temp-dir root
    (ogent-armory-scaffold root "Company" :kind "root" :create-editor nil)
    (ogent-armory-page-create root "Notes" :path "notes.org")
    (with-temp-file (expand-file-name "table.csv" root)
      (insert "a,b\n1,2\n"))
    (with-temp-file (expand-file-name "site.html" root)
      (insert "<!doctype html><title>Site</title>"))
    (let ((records (ogent-armory-data-records root)))
      (should (seq-find (lambda (record)
                          (and (equal (plist-get record :relative) "notes.org")
                               (eq (plist-get record :kind) 'page)))
                        records))
      (should (seq-find (lambda (record)
                          (and (equal (plist-get record :relative) "table.csv")
                               (eq (plist-get record :kind) 'csv)))
                        records))
      (should (seq-find (lambda (record)
                          (and (equal (plist-get record :relative) "site.html")
                               (eq (plist-get record :kind) 'html)))
                        records)))))

(ert-deftest ogent-armory-data-open-file-dispatches-by-kind ()
  "Viewer dispatch uses browser, Dired, or file buffers by file kind."
  (ogent-armory-data-test-with-temp-dir root
    (let ((html (expand-file-name "index.html" root))
          (csv (expand-file-name "table.csv" root))
          (opened nil))
      (with-temp-file html
        (insert "<!doctype html>"))
      (with-temp-file csv
        (insert "a,b\n"))
      (cl-letf (((symbol-function 'browse-url-of-file)
                 (lambda (path)
                   (setq opened (list :browser path))))
                ((symbol-function 'find-file)
                 (lambda (path)
                   (setq opened (list :file path))))
                ((symbol-function 'dired)
                 (lambda (path)
                   (setq opened (list :directory path)))))
        (should (eq (ogent-armory-open-file html) 'html))
        (should (equal opened (list :browser html)))
        (should (eq (ogent-armory-open-file csv) 'file))
        (should (equal opened (list :file csv)))
        (should (eq (ogent-armory-open-file root) 'directory))
        (should (equal opened (list :directory root)))))))


(ert-deftest ogent-armory-data-rewrite-preserves-dot-links-and-empty-paths ()
  "Preserve ./ file links across rename/move and leave empty file paths intact."
  (ogent-armory-data-test-with-temp-dir root
    (let* ((page (ogent-armory-page-create root "Page" :body "[[file:::find me]]"))
           (ref (ogent-armory-page-create root "Ref" :body "[[./page.org]]"))
           (renamed (ogent-armory-page-rename root page "Longer name")))
      (should (string-search "[[./longer-name.org]]"
                             (ogent-armory-data-test--slurp ref)))
      (let ((moved (ogent-armory-page-move root renamed "archive")))
        (should (string-search "[[./archive/longer-name.org]]"
                               (ogent-armory-data-test--slurp ref)))
        (should (string-search "[[file:::find me]]"
                               (ogent-armory-data-test--slurp moved)))))))

(provide 'ogent-armory-data-tests)

;;; ogent-armory-data-tests.el ends here
