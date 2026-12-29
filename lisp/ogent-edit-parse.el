;;; ogent-edit-parse.el --- Parser for edit blocks -*- lexical-binding: t; -*-

;;; Commentary:
;; Parses LLM responses to extract SEARCH/REPLACE edit blocks.
;; See specs/inline-edits.org for full specification.

;;; Code:

(require 'cl-lib)
(require 'json)
(require 'subr-x)
(require 'ogent-edit-format)

;;; Parsing

(defun ogent-edit-parse-response (response source-buffer)
  "Parse RESPONSE text for SEARCH/REPLACE blocks.
SOURCE-BUFFER is the buffer containing the source code.
Return a list of `ogent-edit' structs, including errors in mixed responses.
Warn and return nil if none of the blocks are complete."
  (let ((source-file (and (buffer-live-p source-buffer)
                          (buffer-file-name source-buffer)))
        edits complete)
    (with-temp-buffer
      (insert response)
      (goto-char (point-min))
      (let ((case-fold-search nil)
            (delimiter (rx bol (group (or "<<<<<<< SEARCH" "=======" ">>>>>>> REPLACE"))
                           (* blank) eol))
            start separator replacement)
        (cl-labels
            ((finish (end)
               (let ((problem (cond ((not separator) "Missing ======= separator")
                                    ((not end) "Missing >>>>>>> REPLACE terminator"))))
                 (unless problem (setq complete t))
                 (push (make-ogent-edit
                        :id (ogent-edit--generate-id)
                        :old-text (ogent-edit--normalize-text
                                   (buffer-substring-no-properties
                                    start (or separator end (point))))
                        :new-text (if problem ""
                                    (ogent-edit--normalize-text
                                     (buffer-substring-no-properties replacement end)))
                        :source-buffer source-buffer :source-file source-file
                        :status (if problem 'error 'pending) :error-message problem
                        :timestamp (current-time))
                       edits)
                 (setq start nil separator nil replacement nil))))
          (while (re-search-forward delimiter nil t)
            (let ((marker (match-string-no-properties 1))
                  (begin (match-beginning 0)))
              (forward-line 1)
              (cond
               ((equal marker ogent-edit-search-marker)
                (when start (finish nil))
                (setq start (point)))
               ((and start (equal marker ogent-edit-replace-marker))
                (finish begin))
               ((and start (not separator))
                (setq separator begin replacement (point))))))
          (when start (finish nil)))))
    (cond (complete (nreverse edits))
          (edits
           (display-warning 'ogent (ogent-edit-error-message (car edits)) :warning)
           nil))))

(defun ogent-edit--normalize-text (text)
  "Normalize TEXT by removing trailing newline if present.
Preserves internal newlines but removes single trailing one."
  (if (and text (string-suffix-p "\n" text))
      (substring text 0 -1)
    text))

;;; Structured Output (JSON schema)

(define-error 'ogent-edit-structured-invalid
              "Invalid structured edit payload")

(defconst ogent-edit-structured-schema
  '(:type "array"
          :items (:type "object"
                        :properties
                        (:file (:type "string"
                                      :description "Name of the file the edit applies to.")
                               :search (:type "string"
                                              :description "Exact original code to find.  Must match the source verbatim, whitespace included.")
                               :replace (:type "string"
                                               :description "Full replacement for the matched code.")
                               :rationale (:type "string"
                                                 :description "Optional short explanation of the change."))
                        :required ["file" "search" "replace"]))
  "JSON schema describing a structured edit response.
The response is an array of edit objects, each carrying the file
name, the exact text to search for, its replacement, and an
optional rationale.")

(defun ogent-edit--json-parse (string)
  "Parse STRING as JSON with plist objects and list arrays.
Signal `ogent-edit-structured-invalid' when STRING is not valid JSON."
  (condition-case nil
      (if (fboundp 'json-parse-string)
          (json-parse-string string
                             :object-type 'plist
                             :array-type 'list
                             :null-object nil
                             :false-object nil)
        (let ((json-object-type 'plist)
              (json-array-type 'list)
              (json-false nil)
              (json-null nil))
          (json-read-from-string string)))
    (error (signal 'ogent-edit-structured-invalid
                   (list "Response is not valid JSON")))))

(defun ogent-edit--structured-entries (payload)
  "Return the list of edit entries described by PAYLOAD.
PAYLOAD is a parsed JSON value: either a list of edit objects, or
an object whose \"items\" key holds that list (gptel wraps
top-level arrays this way for providers that require an object
root).  Signal `ogent-edit-structured-invalid' when PAYLOAD has
neither shape."
  (cond
   ;; Object payload: require an "items" array.
   ((and (consp payload) (keywordp (car payload)))
    (let ((items (plist-get payload :items)))
      (unless (and (plist-member payload :items) (listp items))
        (signal 'ogent-edit-structured-invalid
                (list "Object payload lacks an \"items\" array" payload)))
      items))
   ;; Array payload (nil is the empty array).
   ((listp payload) payload)
   (t (signal 'ogent-edit-structured-invalid
              (list "Payload is not an array of edits" payload)))))

(defun ogent-edit--structured-entry-to-edit (entry source-buffer source-file)
  "Convert structured edit ENTRY into an `ogent-edit' struct.
ENTRY is a plist with string :search and :replace fields; :file
and :rationale are accepted but not stored.  SOURCE-BUFFER and
SOURCE-FILE seed the struct's origin slots.  Signal
`ogent-edit-structured-invalid' when ENTRY is malformed."
  (unless (and (listp entry)
               (stringp (plist-get entry :search))
               (stringp (plist-get entry :replace)))
    (signal 'ogent-edit-structured-invalid
            (list "Edit entry needs string \"search\" and \"replace\" fields"
                  entry)))
  (make-ogent-edit
   :id (ogent-edit--generate-id)
   :old-text (ogent-edit--normalize-text (plist-get entry :search))
   :new-text (ogent-edit--normalize-text (plist-get entry :replace))
   :source-buffer source-buffer
   :source-file source-file
   :status 'pending
   :timestamp (current-time)))

(defun ogent-edit-structured-to-edits (payload source-buffer)
  "Convert parsed structured PAYLOAD into a list of `ogent-edit' structs.
PAYLOAD is a parsed JSON value (see `ogent-edit--structured-entries').
SOURCE-BUFFER is the buffer the edits target.  Signal
`ogent-edit-structured-invalid' when PAYLOAD does not describe a
list of well-formed edits."
  (let ((entries (ogent-edit--structured-entries payload))
        (source-file (when (and source-buffer (buffer-live-p source-buffer))
                       (buffer-file-name source-buffer))))
    (mapcar (lambda (entry)
              (ogent-edit--structured-entry-to-edit
               entry source-buffer source-file))
            entries)))

(defun ogent-edit-parse-structured-response (response source-buffer)
  "Parse RESPONSE as a structured JSON edit payload.
Return a list of `ogent-edit' structs targeting SOURCE-BUFFER,
equivalent to what `ogent-edit-parse-response' produces for the
same edits in SEARCH/REPLACE form.  Signal
`ogent-edit-structured-invalid' when RESPONSE is not a valid
structured payload; callers should fall back to the text parser
in that case."
  (unless (stringp response)
    (signal 'ogent-edit-structured-invalid
            (list "Response is not a string")))
  (ogent-edit-structured-to-edits (ogent-edit--json-parse response)
                                  source-buffer))

;;; Validation

(defun ogent-edit--search-matches (text)
  "Return the bounds of each exact occurrence of TEXT in the current buffer.
Include occurrences that overlap, such as those of two closing braces
among three.  Letter case matters whatever `case-fold-search' says, as
it does in code.  The empty string occurs nowhere."
  (let ((case-fold-search nil)
        (occurrences nil))
    (unless (string-empty-p text)
      (save-excursion
        (goto-char (point-min))
        (while (search-forward text nil t)
          (push (cons (match-beginning 0) (match-end 0)) occurrences)
          (goto-char (1+ (match-beginning 0))))))
    (nreverse occurrences)))

(defun ogent-edit--restrict-region (edit)
  "Narrow to EDIT's requested region and return non-nil if accessible."
  (let ((start (ogent-edit-region-start edit))
        (end (ogent-edit-region-end edit)))
    (or (not (or start end))
        (and (cl-every (lambda (pos)
                         (or (integerp pos)
                             (and (markerp pos)
                                  (eq (marker-buffer pos) (current-buffer)))))
                       (list start end))
             (<= (point-min) start end (point-max))
             (progn
               (narrow-to-region start end)
               t)))))

(defun ogent-edit-validate (edit &optional region-start region-end)
  "Validate EDIT within REGION-START and REGION-END in its source buffer.
Retain the bounds for later review and record any validation error on EDIT."
  (let ((buf (ogent-edit-source-buffer edit))
        (text (ogent-edit-old-text edit))
        matches problem)
    (when (or region-start region-end)
      (setf (ogent-edit-region-start edit) region-start
            (ogent-edit-region-end edit) region-end))
    (setq problem
          (cond
           ((ogent-edit-error-p edit) (ogent-edit-error-message edit))
           ((string-empty-p text) "SEARCH text must not be empty")
           ((not (buffer-live-p buf)) "SEARCH text not found in source")
           (t
            (with-current-buffer buf
              (save-restriction
                (if (not (ogent-edit--restrict-region edit))
                    "Invalid edit region"
                  (when (ogent-edit-region-start edit)
                    (setf (ogent-edit-region-start edit) (copy-marker (point-min) t)
                          (ogent-edit-region-end edit) (copy-marker (point-max))))
                  (setq matches (ogent-edit--search-matches text))
                  (pcase (length matches)
                    (0 "SEARCH text not found in source")
                    (1 nil)
                    (n (format "SEARCH text matches %d locations (must be unique)"
                               n)))))))))
    (if problem
        (setf (ogent-edit-start-pos edit) nil
              (ogent-edit-end-pos edit) nil
              (ogent-edit-status edit) 'error
              (ogent-edit-error-message edit) problem)
      (setf (ogent-edit-start-pos edit) (caar matches)
            (ogent-edit-end-pos edit) (cdar matches)))
    edit))

(defun ogent-edit-validate-all (edits &optional region-start region-end)
  "Validate EDITS within the optional REGION-START and REGION-END."
  (mapcar (lambda (edit) (ogent-edit-validate edit region-start region-end)) edits))

;;; Utility Functions

(defun ogent-edit-pending-p (edit)
  "Return non-nil if EDIT is pending (not yet applied or rejected)."
  (eq (ogent-edit-status edit) 'pending))

(defun ogent-edit-error-p (edit)
  "Return non-nil if EDIT has an error."
  (eq (ogent-edit-status edit) 'error))

(defun ogent-edit-valid-p (edit)
  "Return non-nil if EDIT is valid (has positions set, no error)."
  (and (ogent-edit-start-pos edit)
       (ogent-edit-end-pos edit)
       (not (ogent-edit-error-p edit))))

(defun ogent-edit-filter-valid (edits)
  "Return only valid edits from EDITS list."
  (cl-remove-if-not #'ogent-edit-valid-p edits))

(defun ogent-edit-filter-errors (edits)
  "Return only error edits from EDITS list."
  (cl-remove-if-not #'ogent-edit-error-p edits))

(provide 'ogent-edit-parse)

;;; ogent-edit-parse.el ends here
