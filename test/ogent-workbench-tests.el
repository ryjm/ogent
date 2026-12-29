;;; ogent-workbench-tests.el --- Passage feedback regressions -*- lexical-binding: t; -*-

;;; Commentary:
;; Exercise persistent anchors, bounded revisions and acceptance without inference.

;;; Code:

(require 'ogent-test-helper)
(require 'ogent-workbench)
(require 'ogent-ui-workbench)

(defmacro ogent-workbench-tests--with-source (text &rest body)
  "Run BODY with a source containing TEXT and an isolated review store."
  (declare (indent 1) (debug t))
  `(let* ((dir (ogent-test--provision-store-directory 'workbench))
          (ogent-workbench-file (expand-file-name "review.org" dir))
          (ogent-workbench--runs (make-hash-table :test #'equal))
          (ogent-workbench--edits (make-hash-table :test #'equal))
          (source (generate-new-buffer " *workbench-source*")))
     (unwind-protect
         (with-current-buffer source
           (insert ,text)
           ,@body)
       (kill-buffer source)
       (when-let* ((store (find-buffer-visiting ogent-workbench-file)))
         (kill-buffer store)))))

(ert-deftest ogent-workbench-retry-produces-reviewable-revision ()
  "Keep the original feedback until a scheduled retry succeeds."
  (ogent-workbench-tests--with-source "Old"
    (let* ((record (ogent-workbench--add 1 4 "Improve." 'comment))
           (context '(:workbench-run "retry" :fallback-status "retrying (1/2)"))
           (ogent-ui--request-history
            (list (make-ogent-ui-request :status 'error :context context)))
           (response (json-serialize (vector (list :id (plist-get record :id) :text "New"))))
           (shown nil))
      (puthash "retry" (list :id "retry" :buffer source :records (list record))
               ogent-workbench--runs)
      (ogent-workbench--finished context)
      (should (gethash "retry" ogent-workbench--runs))
      (let ((next '(:workbench-run "retry")))
        (push (make-ogent-ui-request :status 'done :context next) ogent-ui--request-history)
        (cl-letf (((symbol-function 'ogent-ui--response-body-text) (lambda (_) response))
                  ((symbol-function 'ogent-edit-diff-show) (lambda (edits) (setq shown edits))))
          (ogent-workbench--finished next)))
      (should-not (gethash "retry" ogent-workbench--runs))
      (should (equal "proposed" (plist-get record :status)))
      (should (eq (car shown) (plist-get record :proposal)))
      (should (eq 'pending (ogent-edit-status (car shown))))
      (should (equal "New" (ogent-edit-new-text (car shown))))
      (should (equal "Old" (buffer-string))))))

(ert-deftest ogent-workbench-releases-abandoned-recovery ()
  "Release the run if a scheduled retry loses its transcript."
  (ogent-workbench-tests--with-source "Old"
    (let* ((context '(:workbench-run "lost" :fallback-status "retrying (1/2)"))
           (request (make-ogent-ui-request :id "lost" :context context :status 'error))
           (ogent-ui--request-history (list request)))
      (puthash "lost" (list :buffer source) ogent-workbench--runs)
      (ogent-workbench--finished context)
      (should (gethash "lost" ogent-workbench--runs))
      (funcall (ogent-ui--fallback-dispatch request) "model" nil)
      (should-not (gethash "lost" ogent-workbench--runs)))))

(ert-deftest ogent-workbench-refuses-stale-decisions ()
  "Preserve a newer keep decision after reopening the store."
  (ogent-workbench-tests--with-source "Old"
    (let* ((record (ogent-workbench--add 1 4 "Improve." 'comment))
           (stale (copy-sequence record)))
      (plist-put record :kind 'keep)
      (plist-put record :status "kept")
      (ogent-workbench--write record)
      (kill-buffer (ogent-workbench--store))
      (plist-put stale :status "dismissed")
      (should-error (ogent-workbench--write stale) :type 'user-error)
      (setq-local ogent-workbench--records nil)
      (ogent-workbench--load)
      (should (equal "kept" (plist-get (car ogent-workbench--records) :status))))))

(ert-deftest ogent-workbench-preserves-external-edits ()
  "Refuse a write when the disk changes behind the visiting buffer."
  (ogent-workbench-tests--with-source "Old"
    (let ((record (ogent-workbench--add 1 4 "Improve." 'comment)))
      (write-region "** External feedback\n" nil ogent-workbench-file t 'silent)
      (should-error (ogent-workbench--write record) :type 'user-error)
      (with-temp-buffer
        (insert-file-contents ogent-workbench-file)
        (should (search-forward "External feedback" nil t))))))

(ert-deftest ogent-workbench-reloads-after-refused-write ()
  "Reload external feedback and allow a subsequent decision."
  (ogent-workbench-tests--with-source "Old"
    (let ((record (ogent-workbench--add 1 4 "Improve." 'comment)))
      (with-temp-buffer
        (insert-file-contents ogent-workbench-file)
        (search-forward "Improve.")
        (replace-match "External feedback." t t)
        (write-region (point-min) (point-max) ogent-workbench-file nil 'silent))
      (set-file-times ogent-workbench-file (time-subtract (current-time) 60))
      (should-error (ogent-workbench--write record) :type 'user-error)
      (ogent-workbench--load)
      (let ((fresh (car ogent-workbench--records)))
        (should (equal "External feedback." (plist-get fresh :note)))
        (plist-put fresh :status "dismissed")
        (ogent-workbench--write fresh))
      (with-temp-buffer
        (insert-file-contents ogent-workbench-file)
        (should (search-forward "* DISMISSED" nil t))
        (should (search-forward "External feedback." nil t))))))

(ert-deftest ogent-workbench-reloads-saved-store-buffer ()
  "Refresh a comment saved directly in the store before writing a decision."
  (ogent-workbench-tests--with-source "Old"
    (let* ((record (ogent-workbench--add 1 4 "Improve." 'comment))
           (revision (plist-get record :revision)))
      (with-current-buffer (ogent-workbench--store)
        (goto-char (point-min))
        (search-forward "Improve.")
        (replace-match "Shorten." t t)
        (save-buffer))
      (ogent-workbench--load)
      (let ((fresh (car ogent-workbench--records)))
        (should-not (equal revision (plist-get fresh :revision)))
        (should (equal "Shorten." (plist-get fresh :note)))
        (plist-put fresh :status "dismissed")
        (ogent-workbench--write fresh))
      (with-temp-buffer
        (insert-file-contents ogent-workbench-file)
        (should (search-forward "* DISMISSED" nil t))
        (should (search-forward "Shorten." nil t))))))

(ert-deftest ogent-workbench-reloads-exact-text-and-comments ()
  "Org comments preserve escaped content, whitespace and source identity."
  (ogent-workbench-tests--with-source "First\n#+end_src\nLast\n"
    (let ((record (ogent-workbench--add 1 (point-max) "Make this clearer.\nWhy?" 'comment)))
      (setq ogent-workbench--records nil)
      (ogent-workbench--load)
      (should (= 1 (length ogent-workbench--records)))
      (should (equal (plist-get record :text)
		     (plist-get (car ogent-workbench--records) :text)))
      (should (equal "Make this clearer.\nWhy?"
		     (plist-get (car ogent-workbench--records) :note))))))

(ert-deftest ogent-workbench-round-trips-unicode-anchor-context ()
  "Recover non-ASCII surroundings from disk after dropping the cache."
  (ogent-workbench-tests--with-source "Café — target — déjà vu\n"
    (ogent-workbench--add 8 14 "Improve." 'comment)
    (kill-buffer (ogent-workbench--store))
    (setq-local ogent-workbench--records nil)
    (let ((record (car (ogent-workbench--load))))
      (should (equal (plist-get record :before) "Café — "))
      (should (equal (plist-get record :after) " — déjà vu\n"))
      (should (equal (ogent-workbench--anchor record) '(8 . 14))))))

(ert-deftest ogent-workbench-reloads-identical-passages-at-stored-position ()
  "Keep the second of two passages with identical surrounding text."
  (let ((passage (concat (make-string 32 ?a) "same" (make-string 32 ?b))))
    (ogent-workbench-tests--with-source (concat passage passage)
      (ogent-workbench--add 101 105 "Improve." 'comment)
      (setq-local ogent-workbench--records nil)
      (let ((record (car (ogent-workbench--load))))
        (should (equal (ogent-workbench--anchor record) '(101 . 105)))))))

(ert-deftest ogent-workbench-stale-insertion-never-searches-empty-text ()
  "Reject an unlocatable insertion without searching for an empty string."
  (ogent-workbench-tests--with-source "changed"
    (let ((record '(:begin 2 :end 2 :text "" :before "x" :after "y")))
      (cl-letf (((symbol-function 'ogent-edit--search-matches)
                 (lambda (text) (should-not (string-empty-p text)) nil)))
        (should-error (ogent-workbench--anchor record) :type 'user-error)))))

(ert-deftest ogent-workbench-anchors-follow-insertions-but-reject-changes ()
  "Inserting elsewhere retains anchors; changing the target blocks revision."
  (ogent-workbench-tests--with-source "First.\nSecond.\n"
    (let ((record (ogent-workbench--add 8 15 "Improve." 'comment)))
      (goto-char 1) (insert "Intro.\n")
      (should (equal (ogent-workbench--anchor record) '(15 . 22)))
      (goto-char 15) (delete-char 1) (insert "X")
      (should-error (ogent-workbench--anchor record) :type 'user-error)
      (should (equal "open" (plist-get record :status))))))

(ert-deftest ogent-workbench-reopens-pending-feedback-after-restart ()
  "Durable feedback can be revised when its in-memory proposal is gone."
  (ogent-workbench-tests--with-source "Original."
    (let ((record (ogent-workbench--add 1 10 "Try again." 'comment)))
      (plist-put record :status "proposed")
      (plist-put record :draft "Proposed.")
      (ogent-workbench--write record)
      (setq ogent-workbench--records nil)
      (ogent-workbench--load)
      (should (equal "open" (plist-get (car ogent-workbench--records) :status)))
      (should (equal "Proposed." (plist-get (car ogent-workbench--records) :draft))))))

(ert-deftest ogent-workbench-kept-and-overlapping-passages-stay-protected ()
  "A keep marker blocks overlapping comments and invalid empty selections."
  (ogent-workbench-tests--with-source "Keep me. Change me."
    (ogent-workbench-keep 1 9)
    (should-error (ogent-workbench--add 5 14 "Change." 'comment) :type 'user-error)
    (should-error (ogent-workbench--add 10 10 "Empty." 'comment) :type 'user-error)
    (should (= 1 (length ogent-workbench--records)))))

(ert-deftest ogent-workbench-batch-review-applies-only-marked-passages ()
  "One coherent batch proposes two replacements and preserves other text."
  (ogent-workbench-tests--with-source "Old intro.\nKeep this.\nOld ending.\n"
    (let* ((first (ogent-workbench--add 1 11 "Shorten." 'comment))
	   (second (ogent-workbench--add 23 34 "Be concrete." 'comment))
	   (run (list :id "batch" :buffer source :records (list first second)))
	   (response (json-serialize
		      (vector (list :id (plist-get second :id) :text "New ending.")
			      (list :id (plist-get first :id) :text "New intro."))))
	   (edits (ogent-workbench--proposals response run)))
      (should (= 2 (length edits)))
      (should (string-match-p "Old intro" (buffer-string)))
      (dolist (edit edits)
	(puthash (ogent-edit-id edit)
		 (if (= (ogent-edit-start-pos edit) 1) first second)
		 ogent-workbench--edits))
      ;; The real proposal application invokes the actual resolution hook.
      (dolist (edit (sort edits (lambda (a b) (> (ogent-edit-start-pos a)
						 (ogent-edit-start-pos b)))))
	(ogent-edit-diff--apply-edit edit))
      (should (equal "New intro.\nKeep this.\nNew ending.\n" (buffer-string)))
      (should (equal "kept" (plist-get first :status)))
      (should (equal "kept" (plist-get second :status)))
      (should-error (ogent-workbench--add 1 5 "Change again." 'comment)
		    :type 'user-error))))

(ert-deftest ogent-workbench-keep-requires-source-save ()
  "Reopen discarded feedback and promote only a saved acceptance."
  (dolist (save '(nil t))
    (ogent-workbench-tests--with-source "Original.\n"
      (set-visited-file-name (expand-file-name "draft.txt" dir))
      (save-buffer)
      (let* ((record (ogent-workbench--add 1 10 "Improve." 'comment))
             (edit (make-ogent-edit :id "review" :source-buffer source
                                    :start-pos 1 :end-pos 10 :old-text "Original."
                                    :new-text "Improved." :status 'pending)))
        (plist-put record :status "proposed")
        (ogent-workbench--write record)
        (puthash "review" record ogent-workbench--edits)
        (ogent-edit-diff--apply-edit edit)
        (should (equal (buffer-string) "Improved.\n"))
        (fundamental-mode)
        (should (memq record ogent-workbench--records))
        (if save (save-buffer) (revert-buffer t t t))
        (kill-buffer (find-buffer-visiting ogent-workbench-file))
        (setq-local ogent-workbench--records nil)
        (ogent-workbench--load)
        (let ((fresh (car ogent-workbench--records)))
          (should (equal (plist-get fresh :status) (if save "kept" "open")))
          (should (equal (plist-get fresh :text) (if save "Improved." "Original.")))
          (should (equal (buffer-string) (concat (plist-get fresh :text) "\n"))))))))

(ert-deftest ogent-workbench-deletion-survives-nearby-edits-unless-restored ()
  "Preserve a deletion across nearby changes and reopen restored text."
  (dolist (restore '(nil t))
    (ogent-workbench-tests--with-source "left OLD right\n"
      (set-visited-file-name (expand-file-name "draft.txt" dir))
      (save-buffer)
      (let* ((record (ogent-workbench--add 6 9 "Remove." 'comment))
             (edit (make-ogent-edit :id "delete" :source-buffer source
                                    :start-pos 6 :end-pos 9 :old-text "OLD"
                                    :new-text "" :status 'pending)))
        (puthash "delete" record ogent-workbench--edits)
        (ogent-edit-diff--apply-edit edit)
        (goto-char 6)
        (when restore (insert "OLD"))
        (goto-char (point-min))
        (insert "new ")
        (save-buffer)
        (setq-local ogent-workbench--records nil)
        (let ((fresh (car (ogent-workbench--load))))
          (should (equal (plist-get fresh :status) (if restore "open" "kept")))
          (should (equal (plist-get fresh :text) (if restore "OLD" "")))
          (unless restore
            (should (equal (plist-get fresh :before) "new left "))
            (should (equal (ogent-workbench--anchor fresh) '(10 . 10)))))))))

(ert-deftest ogent-workbench-invalid-resolution-retains-original-feedback ()
  "Skip capture when markers are detached and the replacement is out of bounds."
  (ogent-workbench-tests--with-source "Old"
    (let* ((record (ogent-workbench--add 1 4 "Improve." 'comment))
           (edit (make-ogent-edit :id "lost" :source-buffer source
                                  :source-marker (make-marker) :start-pos 99
                                  :new-text "New" :status 'accepted)))
      (set-marker (plist-get record :marker) nil)
      (puthash "lost" record ogent-workbench--edits)
      (ogent-workbench--resolved edit)
      (should (equal (plist-get record :status) "open"))
      (should (equal (plist-get record :text) "Old")))))

(ert-deftest ogent-workbench-reloads-shifted-insertion-and-kept-anchor ()
  "Locate a shifted insertion and persist its final bounds after batch edits."
  (ogent-workbench-tests--with-source "same\nleft right\n"
    (ogent-workbench--add 11 11 "Insert here." 'comment t)
    (goto-char (point-min))
    (insert "prefix\n")
    (setq-local ogent-workbench--records nil)
    (ogent-workbench--load)
    (let* ((record (car ogent-workbench--records))
           (bounds (ogent-workbench--anchor record))
           (edit (make-ogent-edit :id "insert" :source-buffer source
                                  :source-marker (copy-marker (car bounds))
                                  :start-pos (car bounds) :end-pos (cdr bounds)
                                  :old-text "" :new-text "same" :status 'pending)))
      (should (equal bounds '(18 . 18)))
      (puthash "insert" record ogent-workbench--edits)
      (ogent-edit-diff--replace edit)
      ;; An earlier replacement shifts this passage before resolution hooks run.
      (goto-char (point-min))
      (insert "more\n")
      (ogent-edit--resolve (list edit) 'accepted)
      (setq-local ogent-workbench--records nil)
      (ogent-workbench--load)
      (let ((fresh (car ogent-workbench--records)))
        (should (equal "kept" (plist-get fresh :status)))
        (should (= 23 (plist-get fresh :begin)))
        (should (= 27 (plist-get fresh :end)))
        (goto-char (point-min))
        (insert "new\n")
        (should (equal (ogent-workbench--anchor fresh) '(27 . 31)))))))

(ert-deftest ogent-workbench-malformed-batches-preserve-all-source ()
  "Unknown IDs, repeated IDs, missing entries and stale anchors mutate nothing."
  (ogent-workbench-tests--with-source "Old intro."
    (let* ((record (ogent-workbench--add 1 11 "Improve." 'comment))
	   (run (list :id "batch" :buffer source :records (list record))))
      (dolist (response (list "not JSON" "[]" "[{\"id\":\"other\",\"text\":\"x\"}]"
			      (json-serialize (vector (list :id (plist-get record :id)
							    :text 42)))))
	(should-error (ogent-workbench--proposals response run)))
      (should (equal "Old intro." (buffer-string)))
      (goto-char 1) (insert "New ")
      (delete-region 5 (point-max))
      (should-error
       (ogent-workbench--proposals
	(json-serialize (vector (list :id (plist-get record :id) :text "Replacement"))) run)))))

(ert-deftest ogent-workbench-rejecting-a-proposal-reopens-comment ()
  "Rejecting a revision leaves original text available for the next attempt."
  (ogent-workbench-tests--with-source "Original."
    (let* ((record (ogent-workbench--add 1 10 "Improve." 'comment))
	   (edit (make-ogent-edit :id "proposal" :source-buffer source
				  :start-pos 1 :end-pos 10 :old-text "Original."
				  :new-text "New." :status 'pending)))
      (plist-put record :status "proposed")
      (puthash "proposal" record ogent-workbench--edits)
      (ogent-edit-diff--resolve edit 'rejected)
      (should (equal "open" (plist-get record :status)))
      (should (equal "Original." (buffer-string))))))

(ert-deftest ogent-workbench-plain-emacs-review-needs-no-magit ()
  "Actual n/a keys select and accept proposals in the built-in diff fallback."
  (save-window-excursion
    (ogent-workbench-tests--with-source "Original."
      (let* ((ogent-edit-diff--magit-available nil)
	     (record (ogent-workbench--add 1 10 "Improve." 'comment))
	     (edit (make-ogent-edit :id "plain" :source-buffer source
				    :source-file "draft.org" :start-pos 1 :end-pos 10
				    :old-text "Original." :new-text "Improved." :status 'pending)))
	(puthash "plain" record ogent-workbench--edits)
	(pop-to-buffer (ogent-edit-diff-show (list edit)))
        (let ((overriding-terminal-local-map nil) (overriding-local-map nil))
          (call-interactively (key-binding (kbd "n")))
          (call-interactively (key-binding (kbd "a"))))
	(should (equal "Improved." (with-current-buffer source (buffer-string))))
	(should (equal "kept" (plist-get record :status)))
	(kill-buffer (current-buffer))))))

(ert-deftest ogent-workbench-comments-on-proposals-retain-proposed-draft ()
  "Feedback on a pending hunk addresses the proposed text without applying it."
  (save-window-excursion
    (ogent-workbench-tests--with-source "Original."
      (let* ((ogent-edit-diff--magit-available nil)
             (edit (make-ogent-edit :id "draft" :source-buffer source
                                    :source-file "draft.org" :start-pos 1 :end-pos 10
                                    :old-text "Original." :new-text "Proposed." :status 'pending)))
        (pop-to-buffer (ogent-edit-diff-show (list edit)))
        (let ((overriding-terminal-local-map nil) (overriding-local-map nil))
          (call-interactively (key-binding (kbd "n"))))
        (ogent-workbench-comment "Make the proposal clearer.")
        (with-current-buffer source
          (should (equal "Original." (buffer-string)))
          (should (equal "Proposed." (plist-get (car ogent-workbench--records) :draft))))
        (kill-buffer (current-buffer))))))

(ert-deftest ogent-workbench-refines-feedback-on-its-own-pending-proposal ()
  "A second comment refines the existing passage instead of overlapping it."
  (save-window-excursion
    (ogent-workbench-tests--with-source "Original."
      (let* ((ogent-edit-diff--magit-available nil)
             (record (ogent-workbench--add 1 10 "Improve." 'comment))
             (edit (make-ogent-edit :id "follow-up" :source-buffer source
                                    :start-pos 1 :end-pos 10 :old-text "Original."
                                    :new-text "Draft." :status 'pending)))
        (plist-put record :status "proposed")
        (puthash "follow-up" record ogent-workbench--edits)
        (pop-to-buffer (ogent-edit-diff-show (list edit)))
        (let ((overriding-terminal-local-map nil) (overriding-local-map nil))
          (call-interactively (key-binding (kbd "n"))))
        (ogent-workbench-comment "Be more concrete.")
        (with-current-buffer source
          (should (= 1 (length ogent-workbench--records)))
          (should (equal "Original." (buffer-string)))
          (should (equal "open" (plist-get record :status)))
          (should (string-match-p "Be more concrete" (plist-get record :note)))
          (should (equal "Draft." (plist-get record :draft))))
        (kill-buffer (current-buffer))))))

(ert-deftest ogent-workbench-inflight-revision-preserves-newly-accepted-text ()
  "Late responses cannot revise feedback changed or accepted after dispatch."
  (ogent-workbench-tests--with-source "Original."
    (let* ((record (ogent-workbench--add 1 10 "Improve." 'comment))
           (id (plist-get record :id))
           (run (list :id "inflight" :buffer source :records (list record)
                      :snapshot (list (cons id (list "Original." "Improve." nil)))))
           (response (json-serialize (vector (list :id id :text "Late draft."))))
           (edit (make-ogent-edit :id "accepted" :source-buffer source
                                  :start-pos 1 :end-pos 10 :old-text "Original."
                                  :new-text "Original." :status 'accepted)))
      (plist-put record :note "A newer direction.")
      (should-error (ogent-workbench--proposals response run) :type 'user-error)
      (plist-put record :note "Improve.")
      (puthash "accepted" record ogent-workbench--edits)
      (ogent-workbench--resolved edit)
      (should-error (ogent-workbench--proposals response run) :type 'user-error)
      (should (equal "kept" (plist-get record :status)))
      (should (equal "Original." (buffer-string))))))

(ert-deftest ogent-workbench-reader-preserves-comment-and-visits-selection ()
  "Keyboard review and refresh retain the selected source passage."
  (save-window-excursion
    (ogent-workbench-tests--with-source "First. Second."
      (ogent-workbench--add 1 7 "Shorten this." 'comment)
      (ogent-workbench--add 8 15 "Explain this." 'comment)
      (switch-to-buffer source)
      (ogent-workbench-comments)
      (unwind-protect
	  (progn
            (let ((overriding-terminal-local-map nil) (overriding-local-map nil))
              (call-interactively (key-binding (kbd "n"))))
	    (let ((selected (get-text-property (point) 'ogent-comment)))
	      (should selected)
              (let ((overriding-terminal-local-map nil) (overriding-local-map nil))
                (call-interactively (key-binding (kbd "g"))))
	      (should (eq selected (get-text-property (point) 'ogent-comment)))
              (let ((overriding-terminal-local-map nil) (overriding-local-map nil))
                (call-interactively (key-binding (kbd "RET"))))
	      (should (eq (current-buffer) source))
	      (should (equal (buffer-substring-no-properties (region-beginning) (region-end))
			     (plist-get selected :text)))))
	(when-let ((reader (get-buffer (format "*ogent-review:%s*" (buffer-name source)))))
	  (kill-buffer reader))))))

(ert-deftest ogent-workbench-reader-shows-draft-and-opens-its-live-proposal ()
  "Saved replacement text remains readable and a live proposal opens with e."
  (save-window-excursion
    (ogent-workbench-tests--with-source "Original."
      (let* ((record (ogent-workbench--add 1 10 "Be concrete." 'comment))
             (response (json-serialize (vector (list :id (plist-get record :id) :text "Concrete."))))
             (ogent-ui--request-history
              (list (make-ogent-ui-request :status 'done :context '(:workbench-run "reader"))))
             edit)
        (puthash "reader" (list :id "reader" :buffer source :records (list record))
                 ogent-workbench--runs)
        (cl-letf (((symbol-function 'ogent-ui--response-body-text) (lambda (_) response)))
          (ogent-workbench--finished '(:workbench-run "reader")))
        (setq edit (plist-get record :proposal))
        (switch-to-buffer source)
        (ogent-workbench-comments)
        (unwind-protect
            (progn
              (should (string-match-p "Proposed replacement\nConcrete" (buffer-string)))
              (goto-char (point-min)) (search-forward "Be concrete")
              (let ((overriding-terminal-local-map nil) (overriding-local-map nil))
                (call-interactively (key-binding (kbd "e"))))
              (should (derived-mode-p 'ogent-edit-diff-mode))
              (should (equal ogent-edit-diff--edits (list edit)))
              (with-current-buffer source
                (setq ogent-workbench--records nil)
                (ogent-workbench--load)
                (should (equal "Concrete." (plist-get (car ogent-workbench--records) :draft))))
              (switch-to-buffer source) (ogent-workbench-comments)
              (should (string-match-p "Saved draft\nConcrete" (buffer-string))))
          (when-let ((reader (get-buffer (format "*ogent-review:%s*" (buffer-name source)))))
            (kill-buffer reader))
          (when-let ((diff (get-buffer ogent-edit-diff-buffer-name))) (kill-buffer diff)))))))

(ert-deftest ogent-workbench-reader-refresh-retains-position-within-feedback ()
  "Adding another comment keeps the selected note and its exact text offset."
  (save-window-excursion
    (ogent-workbench-tests--with-source "First. Second. Third."
      (ogent-workbench--add 1 7 "One note.\nSecond line of feedback." 'comment)
      (switch-to-buffer source) (ogent-workbench-comments)
      (unwind-protect
          (progn
            (goto-char (point-min)) (search-forward "Second line")
            (let ((selected (get-text-property (point) 'ogent-comment)))
              (with-current-buffer source (ogent-workbench--add 8 15 "Another note." 'comment))
              (ogent-workbench-comments-refresh)
              (should (eq selected (get-text-property (point) 'ogent-comment)))
              (should (looking-back "Second line" (line-beginning-position)))))
        (kill-buffer (current-buffer))))))

(ert-deftest ogent-workbench-reader-stale-and-empty-states-explain-recovery ()
  "Empty and stale reviews give a usable next action without changing source text."
  (save-window-excursion
    (ogent-workbench-tests--with-source "Original."
      (switch-to-buffer source) (ogent-workbench-comments)
      (unwind-protect
          (progn
            (should (string-match-p "C-c . C-l" (buffer-string)))
            (with-current-buffer source
              (ogent-workbench--add 1 10 "Improve." 'comment)
              (goto-char 1) (delete-char 1) (insert "X"))
            (ogent-workbench-comments-refresh)
            (should (string-match-p "STALE" (buffer-string)))
            (should (string-match-p "Mark the passage again" (buffer-string)))
            (goto-char (point-min)) (search-forward "Improve.")
            (should-error (ogent-workbench-comment-review) :type 'user-error)
            (should-error (ogent-workbench-comment-visit) :type 'user-error)
            (ogent-workbench-comment-dismiss)
            (should (string-match-p "DISMISSED" (buffer-string))))
        (kill-buffer (current-buffer))))))

(provide 'ogent-workbench-tests)
;;; ogent-workbench-tests.el ends here
