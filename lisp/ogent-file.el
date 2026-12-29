;;; ogent-file.el --- Atomic storage for ogent -*- lexical-binding: t; -*-

;;; Commentary:
;; Stage complete buffer writes beside the destination.

;;; Code:

(defvar epa-inhibit)

(defun ogent-file-call-with-lock (file function)
  "Call FUNCTION while holding a directory lock beside FILE.
Retry brief contention, leaving an existing lock intact on timeout."
  (let ((lock (concat (file-truename file) ".lock"))
        (retries 4)
        acquired)
    (make-directory (file-name-directory lock) t)
    (unwind-protect
        (progn
          (while (not acquired)
            (condition-case nil
                (let ((inhibit-quit t))
                  (make-directory lock)
                  (setq acquired t))
              (file-already-exists
               (when (zerop retries)
                 (user-error "File is locked: %s" lock))
               (setq retries (1- retries))
               (sleep-for 0.025))))
          (funcall function))
      (when acquired (delete-directory lock)))))

(defun ogent-file--checkpoint (file)
  "Return a temporary copy of FILE, or nil for a new file."
  (when (file-exists-p file)
    (let ((backup (make-nearby-temp-file (concat file ".ogent-"))) copied)
      (unwind-protect
          (progn
            (copy-file file backup t t nil t)
            (setq copied backup))
        (unless copied (delete-file backup))))))

(defun ogent-file-call-with-rollback (function &optional commit)
  "Call FUNCTION with a function to checkpoint a file before each write.
Restore the originals on error or quit.  Call COMMIT, if supplied,
as the last step with quitting inhibited.  Return FUNCTION's result."
  (let (backups committed)
    (unwind-protect
        (prog1
            (funcall function
                     (lambda (path)
                       (let ((file (file-truename path)))
                         (unless (assoc file backups)
                           (let ((inhibit-quit t))
                             (push (cons file (ogent-file--checkpoint file)) backups))))))
          (let ((inhibit-quit t))
            (when commit (funcall commit))
            (setq committed t)))
      (let ((inhibit-quit t))
        (dolist (entry backups)
          (let ((file (car entry)) (backup (cdr entry)))
            (condition-case err
                (cond
                 (committed (when backup (delete-file backup)))
                 (backup (rename-file backup file t))
                 ((file-exists-p file) (delete-file file)))
              (file-error
               (display-warning 'ogent
                                (format "Check %s and backup %s: %s"
                                        file backup (error-message-string err)))))))))))

(defun ogent-file-write-atomically (file &optional modes)
  "Replace FILE with the current buffer, using MODES when supplied.
Follow symbolic links.  Preserve existing permissions by default and
use owner-only access for new files."
  (let* ((target (file-truename file))
         (permissions (or modes (file-modes target) #o600))
         (handler (find-file-name-handler file 'write-region)))
    (unless (and (or (not (file-exists-p target)) (file-regular-p target))
                 (file-writable-p target))
      (user-error "Cannot replace file: %s" file))
    (when (and (string-suffix-p ".gpg" file)
               (or (not handler) (bound-and-true-p epa-inhibit)))
      (user-error "Enable encrypted file handling before saving %s" file))
    (let ((temp (make-temp-file
                 (expand-file-name ".ogent-" (file-name-directory target))
                 nil (file-name-extension file t))))
      (unwind-protect
          (progn
            (unless (eq handler (find-file-name-handler temp 'write-region))
              (user-error "Cannot stage a write with the file handler for %s" file))
            (write-region (point-min) (point-max) temp nil 'silent)
            (set-file-modes temp permissions)
            (rename-file temp target t)
            (setq temp nil))
        (when (and temp (file-exists-p temp))
          (delete-file temp))))))

(provide 'ogent-file)
;;; ogent-file.el ends here
