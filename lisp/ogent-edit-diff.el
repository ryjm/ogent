;;; ogent-edit-diff.el --- Magit-style diff UX for edit proposals -*- lexical-binding: t; -*-

;;; Commentary:
;; Provides a magit-section based buffer for reviewing and applying
;; multiple edit proposals with:
;; - Collapsible file and hunk sections
;; - Stage/unstage semantics for partial acceptance
;; - n/p navigation between hunks
;; - Batch accept/reject operations
;;
;; Soft dependency on magit-section - falls back to basic display if unavailable.

;;; Code:

(require 'cl-lib)
(require 'ogent-edit-parse)
(require 'ogent-edit-display)
(autoload 'ogent-workbench-comment "ogent-workbench" nil t)
(autoload 'ogent-workbench-revise "ogent-workbench" nil t)

;; Soft dependency on magit-section
(eval-and-compile
  (defvar ogent-edit-diff--magit-available
    (require 'magit-section nil t)
    "Non-nil if magit-section is available.")
  (when ogent-edit-diff--magit-available
    (require 'magit-section)))

;; Forward declarations for magit-section functions.
;; `magit-insert-section' is a macro: when magit-section is installed,
;; the `eval-and-compile' require above makes it expandable at compile
;; time and this declaration is inert.  Without magit-section (e.g. the
;; CI lint sandbox, which installs only Package-Requires) the
;; declaration keeps the byte-compiler from flagging the call sites as
;; undefined; the render path is unreachable then anyway
;; (`ogent-edit-diff--magit-available' is nil).  FILEONLY t stops
;; check-declare from trying to resolve it as a defun, which it is not.
(declare-function magit-insert-section "ext:magit-section" (&rest args) t)
(declare-function magit-insert-heading "ext:magit-section")
(declare-function magit-section-forward "ext:magit-section")
(declare-function magit-section-backward "ext:magit-section")
(declare-function magit-section-forward-sibling "ext:magit-section")
(declare-function magit-section-backward-sibling "ext:magit-section")
(declare-function magit-section-toggle "ext:magit-section")
(declare-function magit-current-section "ext:magit-section")
(defvar magit-section-visibility-indicator)
(defvar magit-section-visibility-indicators)
(put 'magit-insert-section 'lisp-indent-function 2)
(put 'magit-insert-heading 'lisp-indent-function 0)

;; Forward declarations for eieio
(declare-function eieio-object-p "eieio-core")
(declare-function slot-exists-p "eieio")
(declare-function eieio-oref "eieio-core")
;; Section classes are defclass'd at runtime only when magit-section is
;; available, so their constructors are unknown at compile time.
(declare-function ogent-edit-diff-root-section "ogent-edit-diff" t t)
(declare-function ogent-edit-diff-file-section "ogent-edit-diff" t t)
(declare-function ogent-edit-diff-hunk-section "ogent-edit-diff" t t)

;;; Customization

(defgroup ogent-edit-diff nil
  "Magit-style diff UX for ogent edit proposals."
  :group 'ogent-edit)

(defcustom ogent-edit-diff-buffer-name "*ogent-edits*"
  "Name of the edit review buffer."
  :type 'string
  :group 'ogent-edit-diff)

(defcustom ogent-edit-diff-window-height 0.4
  "Height of diff window as fraction of frame height."
  :type 'float
  :group 'ogent-edit-diff)

;;; Faces

(defface ogent-edit-diff-file-heading
  '((t :inherit magit-section-heading :weight bold))
  "Face for file headings in diff buffer."
  :group 'ogent-edit-diff)

(defface ogent-edit-diff-hunk-heading
  '((t :inherit magit-diff-hunk-heading))
  "Face for hunk headings in diff buffer."
  :group 'ogent-edit-diff)

(defface ogent-edit-diff-staged
  '((t :inherit success))
  "Face for staged (to be accepted) edits."
  :group 'ogent-edit-diff)

(defface ogent-edit-diff-unstaged
  '((t :inherit warning))
  "Face for unstaged (pending) edits."
  :group 'ogent-edit-diff)

(defface ogent-edit-diff-added
  '((((class color) (background dark)) :foreground "#7ccd7c")
    (((class color) (background light)) :foreground "#228b22"))
  "Face for added lines."
  :group 'ogent-edit-diff)

(defface ogent-edit-diff-removed
  '((((class color) (background dark)) :foreground "#cd5c5c")
    (((class color) (background light)) :foreground "#b22222"))
  "Face for removed lines."
  :group 'ogent-edit-diff)

;;; Section Classes (when magit-section available)
;;
;; These are defined at load time when magit-section is available.
;; We use eval-when-compile to avoid warnings about undefined classes.


(when (bound-and-true-p ogent-edit-diff--magit-available)
  (require 'eieio)
  (eval '(progn
           (defclass ogent-edit-diff-root-section (magit-section) ()
	     "Root section for edit diff buffer.")

           (defclass ogent-edit-diff-file-section (magit-section)
	     ((file :initarg :file)
	      (edits :initarg :edits))
	     "Section representing a file with edits.")

           (defclass ogent-edit-diff-hunk-section (magit-section)
	     ((edit :initarg :edit)
	      (staged :initarg :staged :initform nil))
	     "Section representing a single edit hunk."))))

;;; Buffer-local State

(defvar-local ogent-edit-diff--edits nil
  "List of edit structs displayed in this buffer.")

(defvar-local ogent-edit-diff--staged nil
  "Hash table of staged edit IDs.")

(defvar-local ogent-edit-diff--source-buffers nil
  "Hash table mapping file paths to source buffers.")

;;; Keymap

(defvar ogent-edit-diff-mode-map
  (let ((map (make-sparse-keymap)))
    ;; Navigation
    (define-key map (kbd "n") #'ogent-edit-diff-next-hunk)
    (define-key map (kbd "p") #'ogent-edit-diff-prev-hunk)
    (define-key map (kbd "TAB") #'ogent-edit-diff-toggle-section)
    (define-key map (kbd "M-n") #'ogent-edit-diff-next-file)
    (define-key map (kbd "M-p") #'ogent-edit-diff-prev-file)
    ;; Stage/unstage
    (define-key map (kbd "s") #'ogent-edit-diff-stage)
    (define-key map (kbd "u") #'ogent-edit-diff-unstage)
    (define-key map (kbd "S") #'ogent-edit-diff-stage-all)
    (define-key map (kbd "U") #'ogent-edit-diff-unstage-all)
    ;; Apply
    (define-key map (kbd "a") #'ogent-edit-diff-accept-at-point)
    (define-key map (kbd "r") #'ogent-edit-diff-reject-at-point)
    (define-key map (kbd "c") #'ogent-workbench-comment)
    (define-key map (kbd "C-c C-r") #'ogent-workbench-revise)
    (define-key map (kbd "A") #'ogent-edit-diff-accept-staged)
    (define-key map (kbd "R") #'ogent-edit-diff-reject-all)
    (define-key map (kbd "RET") #'ogent-edit-diff-goto-source)
    ;; Other
    (define-key map (kbd "g") #'ogent-edit-diff-refresh)
    (define-key map (kbd "q") #'quit-window)
    (define-key map (kbd "?") #'ogent-edit-diff-help)
    map)
  "Keymap for `ogent-edit-diff-mode'.")

;;; Major Mode

(define-derived-mode ogent-edit-diff-mode special-mode "OgentDiff"
  "Major mode for reviewing ogent edit proposals.

\\{ogent-edit-diff-mode-map}"
  :group 'ogent-edit-diff
  (setq-local truncate-lines nil)
  (setq-local buffer-read-only t)
  (setq ogent-edit-diff--staged (make-hash-table :test 'equal))
  (setq ogent-edit-diff--source-buffers (make-hash-table :test 'equal))
  (setq-local header-line-format
              " Revisions   n/p: passage   a/r: accept/reject   c: comment   C-c C-r: revise")
  ;; Enable magit-section features if available
  (when (bound-and-true-p ogent-edit-diff--magit-available)
    (if (boundp 'magit-section-visibility-indicators)
        (setq-local magit-section-visibility-indicators nil)
      (with-suppressed-warnings ((obsolete magit-section-visibility-indicator))
        (setq-local magit-section-visibility-indicator nil)))))

;;; Buffer Construction

(defun ogent-edit-diff-show (edits)
  "Display EDITS in a magit-style diff buffer.
EDITS is a list of `ogent-edit' structs."
  (dolist (edit edits)
    (when (buffer-live-p (ogent-edit-source-buffer edit))
      (with-current-buffer (ogent-edit-source-buffer edit)
        (unless (memq edit ogent-edit--pending-edits)
          (ogent-edit--track-edits (list edit))))))
  (let ((buf (get-buffer-create ogent-edit-diff-buffer-name)))
    (with-current-buffer buf
      (let ((inhibit-read-only t))
        (erase-buffer)
        (ogent-edit-diff-mode)
        (setq ogent-edit-diff--edits edits)
        ;; Group edits by file
        (ogent-edit-diff--render edits)
        (goto-char (point-min))))
    ;; Display buffer
    (display-buffer buf
                    `((display-buffer-at-bottom)
                      (window-height . ,ogent-edit-diff-window-height)))
    buf))

(defun ogent-edit-diff--render (edits)
  "Render EDITS into current buffer."
  ;; Group by file
  (let ((by-file (ogent-edit-diff--group-by-file edits)))
    (if (bound-and-true-p ogent-edit-diff--magit-available)
        (ogent-edit-diff--render-magit by-file)
      (ogent-edit-diff--render-basic by-file))))

(defun ogent-edit-diff--group-by-file (edits)
  "Group EDITS by source file, returning alist of (file . edits)."
  (let ((groups (make-hash-table :test 'equal)))
    (dolist (edit edits)
      (let ((file (or (ogent-edit-source-file edit) "(buffer)")))
        (puthash file
                 (cons edit (gethash file groups))
                 groups)))
    ;; Convert to alist and reverse edit order within each group
    (let ((result nil))
      (maphash (lambda (file file-edits)
                 (push (cons file (nreverse file-edits)) result))
               groups)
      (nreverse result))))

;;; Magit-section Rendering

(defun ogent-edit-diff--render-magit (by-file)
  "Render BY-FILE alist using magit-section."
  (magit-insert-section (ogent-edit-diff-root-section)
      ;; Header
      (insert (propertize "Edit Proposals" 'face 'bold) "\n")
    (insert (format "  %d edit(s) in %d file(s)\n\n"
		    (length ogent-edit-diff--edits)
		    (length by-file)))
    ;; Staged/unstaged counts
    (ogent-edit-diff--insert-status-line)
    (insert "\n")
    ;; File sections
    (dolist (file-group by-file)
      (ogent-edit-diff--insert-file-section
       (car file-group) (cdr file-group)))))

(defun ogent-edit-diff--insert-status-line ()
  "Insert staged/unstaged status line."
  (let ((staged-count (hash-table-count ogent-edit-diff--staged))
        (total (length ogent-edit-diff--edits)))
    (insert (propertize "Staged: " 'face 'bold)
            (propertize (number-to-string staged-count)
                        'face 'ogent-edit-diff-staged)
            "  "
            (propertize "Unstaged: " 'face 'bold)
            (propertize (number-to-string (- total staged-count))
                        'face 'ogent-edit-diff-unstaged)
            "\n")))

(defun ogent-edit-diff--insert-file-section (file edits)
  "Insert a file section for FILE with its EDITS."
  (magit-insert-section (ogent-edit-diff-file-section
                         :file file :edits edits)
      ;; File heading
      (magit-insert-heading
	(propertize (format "  %s " (if (ogent-edit-diff--file-all-staged file edits)
					"+" "-"))
		    'face 'ogent-edit-diff-staged)
	(propertize file 'face 'ogent-edit-diff-file-heading)
	(propertize (format " (%d hunks)" (length edits))
		    'face 'shadow))
    ;; Edit hunks
    (dolist (edit edits)
      (ogent-edit-diff--insert-hunk-section edit))))

(defun ogent-edit-diff--file-all-staged (_file edits)
  "Return non-nil if all EDITS are staged.
_FILE is unused but kept for future per-file staging state."
  (cl-every (lambda (edit)
              (gethash (ogent-edit-id edit) ogent-edit-diff--staged))
            edits))

(defun ogent-edit-diff--insert-hunk-section (edit)
  "Insert a hunk section for EDIT."
  (let* ((id (ogent-edit-id edit))
         (staged (gethash id ogent-edit-diff--staged))
         (old-text (ogent-edit-old-text edit))
         (new-text (ogent-edit-new-text edit)))
    (magit-insert-section (ogent-edit-diff-hunk-section
                           :edit edit :staged staged)
	;; Hunk heading with line info
	(magit-insert-heading
	  (propertize (if staged "[staged] " "[      ] ")
		      'face (if staged 'ogent-edit-diff-staged
			      'ogent-edit-diff-unstaged))
	  (propertize (format "@@ -%d,%d +%d,%d @@"
			      1 (length (split-string old-text "\n"))
			      1 (length (split-string new-text "\n")))
		      'face 'ogent-edit-diff-hunk-heading))
      ;; Diff content
      (ogent-edit-diff--insert-hunk-content old-text new-text))))

(defun ogent-edit-diff--insert-hunk-content (old-text new-text)
  "Insert diff content showing OLD-TEXT vs NEW-TEXT."
  ;; Removed lines
  (dolist (line (split-string old-text "\n"))
    (insert (propertize (concat "-" line "\n")
                        'face 'ogent-edit-diff-removed)))
  ;; Added lines
  (dolist (line (split-string new-text "\n"))
    (insert (propertize (concat "+" line "\n")
                        'face 'ogent-edit-diff-added))))

;;; Basic Rendering (fallback without magit-section)

(defun ogent-edit-diff--render-basic (by-file)
  "Render BY-FILE alist without magit-section."
  ;; Header
  (insert (propertize "Edit Proposals" 'face 'bold) "\n")
  (insert (format "  %d edit(s) in %d file(s)\n\n"
                  (length ogent-edit-diff--edits)
                  (length by-file)))
  ;; Each file
  (dolist (file-group by-file)
    (let ((file (car file-group))
          (edits (cdr file-group)))
      (insert (propertize file 'face 'ogent-edit-diff-file-heading) "\n")
      (dolist (edit edits)
        (let ((start (point)))
          (ogent-edit-diff--insert-hunk-content
           (ogent-edit-old-text edit)
           (ogent-edit-new-text edit))
          (insert "\n")
          (add-text-properties start (point) (list 'ogent-edit edit)))))))

;;; Navigation

(defun ogent-edit-diff-next-hunk ()
  "Move to next hunk section."
  (interactive)
  (if (bound-and-true-p ogent-edit-diff--magit-available)
      (magit-section-forward)
    (if (null ogent-edit-diff--edits)
        (forward-line)
      (goto-char (next-single-property-change (point) 'ogent-edit nil (point-max)))
      (unless (get-text-property (point) 'ogent-edit)
        (goto-char (next-single-property-change (point) 'ogent-edit nil (point-max)))))))

(defun ogent-edit-diff-prev-hunk ()
  "Move to previous hunk section."
  (interactive)
  (if (bound-and-true-p ogent-edit-diff--magit-available)
      (magit-section-backward)
    (if (null ogent-edit-diff--edits)
        (forward-line -1)
      (goto-char (or (previous-single-property-change (point) 'ogent-edit) (point-min)))
      (unless (get-text-property (point) 'ogent-edit)
        (goto-char (or (previous-single-property-change (point) 'ogent-edit) (point-min)))))))

(defun ogent-edit-diff-next-file ()
  "Move to next file section."
  (interactive)
  (when (bound-and-true-p ogent-edit-diff--magit-available)
    (magit-section-forward-sibling)))

(defun ogent-edit-diff-prev-file ()
  "Move to previous file section."
  (interactive)
  (when (bound-and-true-p ogent-edit-diff--magit-available)
    (magit-section-backward-sibling)))

(defun ogent-edit-diff-toggle-section ()
  "Toggle visibility of section at point."
  (interactive)
  (when (bound-and-true-p ogent-edit-diff--magit-available)
    (magit-section-toggle (magit-current-section))))

;;; Stage/Unstage

(defun ogent-edit-diff--current-edit ()
  "Get the edit at point."
  (or (get-text-property (point) 'ogent-edit)
      (when (bound-and-true-p ogent-edit-diff--magit-available)
	(when-let ((section (magit-current-section)))
	  ;; The hunk section class is defclass'd at runtime only (see above),
	  ;; so EIEIO's compile-time slot validation cannot know its `edit'
	  ;; slot.  Bind the slot name to keep `eieio-oref' from
	  ;; constant-folding into that check.
	  (let ((slot 'edit))
            (when (and (eieio-object-p section)
                       (slot-exists-p section slot))
              (eieio-oref section slot)))))))

(defun ogent-edit-diff-stage ()
  "Stage the edit at point for acceptance."
  (interactive)
  (if-let ((edit (ogent-edit-diff--current-edit)))
      (progn
        (puthash (ogent-edit-id edit) t ogent-edit-diff--staged)
        (ogent-edit-diff-refresh)
        (message "Staged edit"))
    (user-error "No edit at point")))

(defun ogent-edit-diff-unstage ()
  "Unstage the edit at point."
  (interactive)
  (if-let ((edit (ogent-edit-diff--current-edit)))
      (progn
        (remhash (ogent-edit-id edit) ogent-edit-diff--staged)
        (ogent-edit-diff-refresh)
        (message "Unstaged edit"))
    (user-error "No edit at point")))

(defun ogent-edit-diff-stage-all ()
  "Stage all edits."
  (interactive)
  (dolist (edit ogent-edit-diff--edits)
    (puthash (ogent-edit-id edit) t ogent-edit-diff--staged))
  (ogent-edit-diff-refresh)
  (message "Staged all %d edits" (length ogent-edit-diff--edits)))

(defun ogent-edit-diff-unstage-all ()
  "Unstage all edits."
  (interactive)
  (clrhash ogent-edit-diff--staged)
  (ogent-edit-diff-refresh)
  (message "Unstaged all edits"))

;;; Accept/Reject

(defun ogent-edit-diff-accept-at-point ()
  "Accept the edit at point."
  (interactive)
  (if-let ((edit (ogent-edit-diff--current-edit)))
      (progn
        (ogent-edit-diff--apply-edit edit)
        (setq ogent-edit-diff--edits
              (delq edit ogent-edit-diff--edits))
        (ogent-edit-diff-refresh)
        (message "Accepted edit"))
    (user-error "No edit at point")))

(defun ogent-edit-diff-reject-at-point ()
  "Reject the edit at point."
  (interactive)
  (if-let ((edit (ogent-edit-diff--current-edit)))
      (progn
        (ogent-edit-diff--resolve edit 'rejected)
        (remhash (ogent-edit-id edit) ogent-edit-diff--staged)
        (setq ogent-edit-diff--edits
              (delq edit ogent-edit-diff--edits))
        (ogent-edit-diff-refresh)
        (message "Rejected edit"))
    (user-error "No edit at point")))

(defun ogent-edit-diff-accept-staged ()
  "Accept all staged edits."
  (interactive)
  (let ((staged-edits
         (cl-remove-if-not
          (lambda (edit)
            (gethash (ogent-edit-id edit) ogent-edit-diff--staged))
          ogent-edit-diff--edits))
        (count 0))
    (unless staged-edits
      (user-error "No staged edits"))
    ;; Validate all proposals first, then apply each buffer atomically.
    (dolist (group (ogent-edit-diff--preflight staged-edits))
      (with-current-buffer (car group)
        (save-restriction
          (widen)
          (atomic-change-group
            (dolist (edit (cdr group)) (ogent-edit-diff--replace edit)))))
      (dolist (edit (cdr group))
        (ogent-edit-diff--resolve edit 'accepted)
        (setq ogent-edit-diff--edits (delq edit ogent-edit-diff--edits))
        (remhash (ogent-edit-id edit) ogent-edit-diff--staged)
        (cl-incf count)))
    (clrhash ogent-edit-diff--staged)
    (ogent-edit-diff-refresh)
    (message "Accepted %d staged edits" count)))

(defun ogent-edit-diff-reject-all ()
  "Reject all remaining edits."
  (interactive)
  (when (yes-or-no-p (format "Reject all %d edits? "
                             (length ogent-edit-diff--edits)))
    (dolist (edit ogent-edit-diff--edits)
      (ogent-edit-diff--resolve edit 'rejected))
    (setq ogent-edit-diff--edits nil)
    (clrhash ogent-edit-diff--staged)
    (ogent-edit-diff-refresh)
    (message "Rejected all edits")))

(defun ogent-edit-diff--apply-edit (edit)
  "Apply EDIT to its source buffer."
  (ogent-edit-diff--preflight (list edit))
  (with-current-buffer (ogent-edit-source-buffer edit)
    (save-restriction
      (widen)
      (atomic-change-group (ogent-edit-diff--replace edit))))
  (ogent-edit-diff--resolve edit 'accepted)
  (when (hash-table-p ogent-edit-diff--staged)
    (remhash (ogent-edit-id edit) ogent-edit-diff--staged)))

(defun ogent-edit-diff--replace (edit)
  "Replace the preflighted source region for EDIT in the current buffer."
  (save-excursion
    (goto-char (ogent-edit-start-pos edit))
    (delete-region (point) (ogent-edit-end-pos edit))
    (insert (ogent-edit-new-text edit))))

(defun ogent-edit-diff--resolve (edit status)
  "Resolve EDIT with STATUS, untrack it and notify listeners once."
  (unless (memq (ogent-edit-status edit) '(accepted rejected resolved))
    (setf (ogent-edit-status edit) status)
    (when (buffer-live-p (ogent-edit-source-buffer edit))
      (with-current-buffer (ogent-edit-source-buffer edit)
        (setq ogent-edit--pending-edits (delq edit ogent-edit--pending-edits))))
    (run-hook-with-args 'ogent-edit-resolved-hook edit)))

(defun ogent-edit-diff--preflight (edits)
  "Validate EDITS without changing proposals or source on failure.
Return edits grouped by live buffer, sorted in descending source order.
Reject overlapping ranges before committing newly anchored positions."
  (let (groups anchors)
    (dolist (edit edits)
      (when (memq (ogent-edit-status edit) '(accepted rejected resolved superseded))
        (user-error "Edit %s is already resolved" (ogent-edit-id edit)))
      ;; Workbench insertions have a live anchor.  A SEARCH block cannot
      ;; establish an insertion point from empty text.
      (when (and (string-empty-p (ogent-edit-old-text edit))
                 (not (and (markerp (ogent-edit-source-marker edit))
                           (eq (marker-buffer (ogent-edit-source-marker edit))
                               (ogent-edit-source-buffer edit)))))
        (user-error "SEARCH text must not be empty"))
      (let ((buffer (ogent-edit-source-buffer edit))
            (copy (copy-ogent-edit edit)))
        (unless (buffer-live-p buffer) (user-error "Source buffer no longer exists"))
        (with-current-buffer buffer
          (save-restriction
            (widen)
            (barf-if-buffer-read-only)
            (ogent-edit--re-anchor copy)))
        (push (cons edit copy) anchors)
        (push edit (alist-get buffer groups))))
    (dolist (group groups)
      (setcdr group (sort (cdr group)
                          (lambda (a b)
                            (> (ogent-edit-start-pos (cdr (assq a anchors)))
                               (ogent-edit-start-pos (cdr (assq b anchors)))))))
      (let (previous)
        (dolist (edit (cdr group))
          (let ((copy (cdr (assq edit anchors))))
            (when (and previous
                       (or (> (ogent-edit-end-pos copy)
                              (ogent-edit-start-pos previous))
                           (= (ogent-edit-start-pos copy)
                              (ogent-edit-start-pos previous))))
              (user-error "Staged edits overlap in %s" (buffer-name (car group))))
            (setq previous copy)))))
    (dolist (anchor anchors)
      (setf (ogent-edit-start-pos (car anchor)) (ogent-edit-start-pos (cdr anchor))
            (ogent-edit-end-pos (car anchor)) (ogent-edit-end-pos (cdr anchor))))
    groups))

;;; Other Commands

(defun ogent-edit-diff-goto-source ()
  "Go to source location for edit at point."
  (interactive)
  (if-let ((edit (ogent-edit-diff--current-edit)))
      (let ((buf (ogent-edit-source-buffer edit))
            (pos (ogent-edit-start-pos edit)))
        (if (and buf (buffer-live-p buf) pos)
            (progn
              (pop-to-buffer buf)
              (goto-char pos))
          (user-error "Source location not available")))
    (user-error "No edit at point")))

(defun ogent-edit-diff-refresh ()
  "Refresh the diff buffer."
  (interactive)
  (when (eq major-mode 'ogent-edit-diff-mode)
    (let ((inhibit-read-only t)
          (pos (point)))
      (erase-buffer)
      (ogent-edit-diff--render ogent-edit-diff--edits)
      (goto-char (min pos (point-max))))))

(defun ogent-edit-diff-help ()
  "Show help for edit diff mode."
  (interactive)
  (message "n/p: next/prev hunk, s/u: stage/unstage, S/U: all, \
a/r: accept/reject, A: accept staged, R: reject all, RET: goto source"))

;; Canonical Evil integration so the buffer's single-key affordances
;; (n/p hunks, s/u/a/r stage/accept, g refresh, ? help, q quit) fire
;; under Doom/Evil.
(with-eval-after-load 'evil
  (when (fboundp 'ogent-evil-display-mode-setup)
    (ogent-evil-display-mode-setup
     'ogent-edit-diff-mode ogent-edit-diff-mode-map
     'ogent-edit-diff-mode-hook #'ogent-edit-diff-refresh)))

(provide 'ogent-edit-diff)

;;; ogent-edit-diff.el ends here
