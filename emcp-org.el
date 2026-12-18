;;; emcp-org.el --- Org tools for emcp -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Momo Softworks
;; This file is not part of GNU Emacs.  License: GPL-3.0-or-later.

;;; Commentary:

;; TODOs, agenda, outlines, search, capture and entry editing.  Changes
;; go through Org's own commands (`org-todo', `org-schedule',
;; `org-refile', `org-capture' ...) so repeaters, logging, tag alignment
;; and the user's capture templates behave as they do interactively.
;;
;; Entries are identified by file and outline path (the list of
;; headings from the top, as Org's refile shows them), by file and line,
;; or by an :ID: property.  IDs are never added to files.

;;; Code:

(require 'emcp)
(require 'emcp-files)
(eval-when-compile
  (require 'org)
  (require 'org-agenda)
  (require 'org-capture))

(declare-function org-agenda-get-day-entries "org-agenda")
(declare-function org-capture "org-capture")
(declare-function org-archive-subtree "org-archive")
(declare-function org-archive--compute-location "org-archive")
(declare-function org-id-uuid "org-id")
(declare-function calendar-gregorian-from-absolute "calendar")
(defvar org-capture-templates)
(defvar org-capture-last-stored-marker)
(defvar org-bookmark-names-plist)
(defvar org-archive-location)
(defvar org-inhibit-logging)
(defvar org-outline-path-cache)

(defcustom emcp-org-max-text 60000
  "Most characters of entry text returned in one call."
  :type 'integer :group 'emcp)

(defun emcp-org--ensure ()
  "Load Org."
  (require 'org)
  (require 'org-id))

;;;; Files

(defun emcp-org--org-file-p (file)
  "Non-nil if FILE is an Org file the tools should read."
  (and (string-match-p "\\.org\\'" file)
       (not (string-match-p "\\.sync-conflict-\\|\\(?:\\`\\|/\\)\\.#\\|~\\'" file))
       (file-regular-p file)))

(defun emcp-org-files ()
  "Return the Org files the TODO, agenda and capture tools cover.
That is `org-agenda-files' when set, otherwise every Org file under the
first of `emcp-notes-roots'.  Files outside the roots, and sealed
files (see `emcp-sealed-paths'), are left out."
  (emcp-org--ensure)
  (let ((files (if (bound-and-true-p org-agenda-files)
                   (ignore-errors (org-agenda-files t))
                 (when-let* ((dir (emcp-root (car emcp-notes-roots))))
                   (emcp-files-under dir "\\.org\\'")))))
    (sort (cl-remove-duplicates
           (cl-remove-if-not (lambda (f) (and (emcp-org--org-file-p f) (emcp-in-roots-p f)
                                              (not (emcp-hidden-p f))))
                             (mapcar #'expand-file-name files))
           :test #'equal)
          #'string<)))

(defun emcp-org--note-dirs ()
  "Directories of the notes roots that exist."
  (or (cl-remove-if-not #'file-directory-p (delq nil (mapcar #'emcp-root emcp-notes-roots)))
      (mapcar #'cdr (emcp-roots))))

;;;; Describing entries

(defun emcp-org--ts (property)
  "Return the timestamp in PROPERTY of the entry at point, without brackets."
  (when-let* ((v (org-entry-get nil property)))
    (string-trim v "[[<]" "[]>]")))

(defun emcp-org--entry (&optional extra)
  "Describe the entry at point as a plist, followed by EXTRA."
  (save-excursion
    (org-back-to-heading t)
    (let ((c (org-heading-components)))
      (append
       (emcp-compact
        :file (emcp-display-path (buffer-file-name (buffer-base-buffer)))
        :olp (vconcat (org-get-outline-path t))
        :line (line-number-at-pos)
        :level (nth 0 c)
        :todo (nth 2 c)
        :priority (and (nth 3 c) (char-to-string (nth 3 c)))
        :title (org-get-heading t t t t)
        :tags (when-let* ((tags (org-get-tags nil t))) (vconcat tags))
        :scheduled (emcp-org--ts "SCHEDULED")
        :deadline (emcp-org--ts "DEADLINE")
        :closed (emcp-org--ts "CLOSED")
        :id (org-entry-get nil "ID"))
       extra))))

(defun emcp-org--clip (text)
  "Return TEXT, cut to `emcp-org-max-text' characters."
  (if (> (length text) emcp-org-max-text)
      (concat (substring text 0 emcp-org-max-text)
              (format "\n[... %d more characters; use read_file with line ranges]"
                      (- (length text) emcp-org-max-text)))
    text))

;;;; Finding entries

(eval-and-compile
  (defconst emcp-org--ref-params
    '((file :doc "ROOT/RELATIVE-PATH of the Org file, e.g. \"org/GTD/tasks.org\".")
      (olp :type (array string)
           :doc "Outline path: the headings from the top down to the entry, e.g. [\"Tasks\", \"Call the bank\"].")
      (id :doc "The entry's :ID: property, instead of file and olp.")
      (line :type integer :doc "Line of the heading (from another tool's output); with olp it only breaks ties."))
    "Parameters that identify one Org entry."))

(defun emcp-org--norm (s)
  "Normalize heading text S for comparisons."
  (string-trim
   (replace-regexp-in-string
    "[ \t]+" " "
    (replace-regexp-in-string "\\[[0-9]*%\\]\\|\\[[0-9]*/[0-9]*\\]" ""
                              (org-link-display-format s)))))

(defun emcp-org--positions-for-olp (olp)
  "Return heading positions in the current buffer whose outline path is OLP."
  (let ((want (mapcar #'emcp-org--norm olp))
        exact folded)
    (setq org-outline-path-cache nil)
    (org-with-wide-buffer
     (goto-char (point-min))
     (while (re-search-forward org-outline-regexp-bol nil t)
       (save-excursion
         (beginning-of-line)
         (let ((have (mapcar #'emcp-org--norm (org-get-outline-path t t))))
           (cond ((equal have want) (push (point) exact))
                 ((and (= (length have) (length want))
                       (cl-every #'string-equal-ignore-case have want))
                  (push (point) folded)))))))
    (nreverse (or exact folded))))

(defun emcp-org--find-id (id)
  "Return a marker at the entry whose ID property is ID, or nil."
  (let ((hits (cdr (emcp-files-search id (emcp-org--note-dirs) nil "*.org" 20)))
        found)
    (dolist (hit hits)
      (unless found
        (let ((file (emcp-resolve (plist-get hit :path))))
          (with-current-buffer (emcp-buffer file)
            (when-let* ((pos (org-with-wide-buffer (org-find-property "ID" id))))
              (setq found (copy-marker pos)))))))
    found))

(defun emcp-org--describe-hit (marker)
  "Short description of the heading at MARKER, for error messages."
  (with-current-buffer (marker-buffer marker)
    (org-with-wide-buffer
     (goto-char marker)
     (format "%s:%d %s" (emcp-display-path (buffer-file-name))
             (line-number-at-pos) (string-join (org-get-outline-path t) " › ")))))

(defun emcp-org-locate (file olp id line)
  "Return a marker at the heading identified by FILE, OLP, ID and LINE."
  (emcp-org--ensure)
  (cond
   (id (or (emcp-org--find-id id) (emcp-error "No entry has the ID %s" id)))
   ((and (null olp) (null line))
    (emcp-error "Identify the entry with file and olp, file and line, or id"))
   ((and (null file) (null olp))
    (emcp-error "A line number needs a file"))
   (t
    (let ((files (if file (list (emcp-resolve file t)) (emcp-org-files)))
          hits)
      (dolist (f files)
        (with-current-buffer (emcp-buffer f)
          (unless (derived-mode-p 'org-mode)
            (emcp-error "%s isn't an Org file" (emcp-display-path f)))
          (org-with-wide-buffer
           (if olp
               (dolist (pos (emcp-org--positions-for-olp olp))
                 (push (copy-marker pos) hits))
             (goto-char (point-min))
             (forward-line (1- line))
             (when (org-before-first-heading-p)
               (emcp-error "Line %d of %s is before the first heading" line file))
             (org-back-to-heading t)
             (push (point-marker) hits)))))
      (setq hits (nreverse hits))
      (when (and (cdr hits) line)
        (setq hits (list (car (sort hits (lambda (a b)
                                           (< (abs (- (emcp-org--line-of a) line))
                                              (abs (- (emcp-org--line-of b) line)))))))))
      (cond ((null hits)
             (emcp-error "No heading %s in %s; org_outline lists a file's headings"
                         (string-join olp " › ") (or file "the Org files")))
            ((cdr hits)
             (emcp-error "%d headings match %s; add line to pick one:\n%s"
                         (length hits) (string-join olp " › ")
                         (mapconcat #'emcp-org--describe-hit hits "\n")))
            (t (car hits)))))))

(defun emcp-org--line-of (marker)
  "Line number of MARKER in its buffer."
  (with-current-buffer (marker-buffer marker)
    (org-with-wide-buffer (line-number-at-pos marker))))

(defmacro emcp-org--at (marker &rest body)
  "Run BODY at MARKER's heading, widened."
  (declare (indent 1) (debug t))
  `(let ((m ,marker))
     (with-current-buffer (marker-buffer m)
       (org-with-wide-buffer
        (goto-char m)
        (org-back-to-heading t)
        (prog1 (progn ,@body)
          (emcp-touch (buffer-file-name (buffer-base-buffer))))))))

;;;; Changing entries

(defun emcp-org--valid-tag (tag)
  "Signal an error unless TAG can be an Org tag."
  (unless (string-match-p "\\`[[:alnum:]_@#%]+\\'" tag)
    (emcp-error "\"%s\" can't be an Org tag (letters, digits, _ @ # %% only)" tag))
  tag)

(defun emcp-org--blank-p (value)
  "Non-nil if VALUE asks to clear a field."
  (or (eq value :null) (and (stringp value) (member (downcase (string-trim value)) '("" "none")))))

(defun emcp-org-date-string (value)
  "VALUE with the words Org's date reader doesn't know replaced.
\"today\", \"tomorrow\" and \"yesterday\" (alone or before a time)
become relative dates."
  (let ((case-fold-search t)
        (v (string-trim value)))
    (dolist (pair '(("\\`today\\b" . "+0d") ("\\`tomorrow\\b" . "+1d") ("\\`yesterday\\b" . "-1d")))
      (setq v (replace-regexp-in-string (car pair) (cdr pair) v t t)))
    v))

(defun emcp-org-read-date (value)
  "Parse VALUE as an Org date and return a Lisp time."
  (org-read-date nil t (emcp-org-date-string value)))

(defun emcp-org--planning (kind value)
  "Set KIND (`scheduled' or `deadline') of the entry at point to VALUE.
A blank VALUE removes it.  VALUE is any Org date; a repeater or
warning such as \"2026-12-01 +1w\" is kept."
  (let ((fn (if (eq kind 'deadline) #'org-deadline #'org-schedule))
        (prop (if (eq kind 'deadline) "DEADLINE" "SCHEDULED")))
    (org-back-to-heading t)
    (if (emcp-org--blank-p value)
        (when (org-entry-get nil prop) (funcall fn '(4)))
      (let* ((v (emcp-org-date-string value))
             (cookie-re "\\(?:[.+]?\\+[0-9]+[hdwmy]\\|-[0-9]+[hdwmy]\\)")
             (cookies (let (cs (start 0))
                        (while (string-match (concat "\\(?:\\`\\| \\)\\(" cookie-re "\\)") v start)
                          (push (match-string 1 v) cs)
                          (setq start (match-end 0)))
                        (nreverse cs))))
        (if (and cookies (string-match-p "\\`[<[]?[0-9]\\{4\\}-" v))
            ;; Org keeps cookies only from a full timestamp; build one.
            (let* ((date-part (string-trim (replace-regexp-in-string
                                            (concat " " cookie-re) "" (string-trim v "[<[]" "[]>]"))))
                   (time (emcp-org-read-date date-part))
                   (fmt (if (string-match-p "[0-9]:[0-9]" date-part) "%Y-%m-%d %a %H:%M" "%Y-%m-%d %a"))
                   (ts (format "<%s %s>" (format-time-string fmt time) (string-join cookies " "))))
              (funcall fn nil ts))
          (funcall fn nil v))))))

(defun emcp-org--body-region ()
  "Return (BEG . END) of the entry's own text: after planning and drawers,
before its first child."
  (save-excursion
    (org-back-to-heading t)
    (let ((end (save-excursion (outline-next-heading) (point))))
      (org-end-of-meta-data t)
      (cons (min (point) end) end))))

(defun emcp-org--insert-text (text)
  "Insert TEXT at point as whole lines."
  (unless (bolp) (insert "\n"))
  (insert text)
  (unless (string-suffix-p "\n" text) (insert "\n")))

(defun emcp-org--check-text (&rest texts)
  "Signal an error if one of TEXTS has a line Org would read as a heading.
Tools call this before changing anything."
  (dolist (text texts)
    (when (and (stringp text) (string-match "^\\*+ .*" text))
      (emcp-error "Body text can't contain the line \"%s\": lines starting with \
stars and a space become headings. Nothing was changed. Indent the line or use \
\"-\" for a list; to add sub-headings, use org_add_entry"
                  (match-string 0 text)))))

(defun emcp-org-apply (&rest fields)
  "Apply FIELDS (a plist) to the entry at point; return notes for the client.
Keys: :title :todo :priority :tags :add-tags :remove-tags :scheduled
:deadline :properties (alist) :body :append-body.
Point ends at the entry's heading."
  (emcp-org--check-text (plist-get fields :body) (plist-get fields :append-body))
  (org-back-to-heading t)
  (let ((start (point-marker)))
    (unwind-protect
        (prog1 (emcp-org--apply-1 fields)
          (goto-char start))
      (set-marker start nil))))

(defun emcp-org--apply-1 (fields)
  "Do the work of `emcp-org-apply' for FIELDS."
  (let ((heading (point-marker))
        notes)
    (when-let* ((title (plist-get fields :title)))
      (when (string-match-p "\n" title) (emcp-error "A title is one line"))
      (org-edit-headline (string-trim title)))
    (when-let* ((todo (plist-get fields :todo)))
      (goto-char heading)
      (let ((kw (if (emcp-org--blank-p todo) 'none (string-trim todo))))
        (unless (or (eq kw 'none) (member kw org-todo-keywords-1))
          (emcp-error "Unknown TODO keyword %s; this file uses: %s"
                      todo (string-join org-todo-keywords-1 ", ")))
        (let ((before (org-get-todo-state))
              (repeat (org-get-repeat)))
          (let ((org-inhibit-logging 'note))
            (org-todo kw))
          (goto-char heading)
          (let ((after (org-get-todo-state)))
            (cond ((equal after (unless (eq kw 'none) kw)))
                  ((and repeat (member kw org-done-keywords))
                   (push (format "Repeating entry (%s): Org logged it as %s and moved it to the \
next date, so it is %s again" repeat kw (or after "without a keyword"))
                         notes))
                  (t (emcp-error "Org did not change %s to %s (blocked by unfinished \
children or checkboxes?)" (or before "no keyword") todo)))))))
    (when-let* ((p (plist-get fields :priority)))
      (goto-char heading)
      (if (emcp-org--blank-p p)
          (org-priority 'remove)
        (let ((c (upcase (string-to-char (string-trim p)))))
          (unless (and (>= c org-priority-highest) (<= c org-priority-lowest))
            (emcp-error "Priority must be %c to %c, or none" org-priority-highest org-priority-lowest))
          (org-priority c))))
    (when (or (plist-member fields :tags) (plist-get fields :add-tags) (plist-get fields :remove-tags))
      (goto-char heading)
      (let* ((base (if (plist-member fields :tags)
                       (let ((v (plist-get fields :tags))) (if (eq v :null) nil v))
                     (org-get-tags nil t)))
             (new (cl-remove-duplicates
                   (cl-set-difference (append base (plist-get fields :add-tags))
                                      (plist-get fields :remove-tags) :test #'equal)
                   :test #'equal :from-end t)))
        (mapc #'emcp-org--valid-tag new)
        (org-set-tags new)))
    (when (plist-member fields :scheduled)
      (emcp-org--planning 'scheduled (plist-get fields :scheduled)))
    (when (plist-member fields :deadline)
      (emcp-org--planning 'deadline (plist-get fields :deadline)))
    (dolist (prop (plist-get fields :properties))
      (goto-char heading)
      (let ((name (upcase (format "%s" (car prop))))
            (value (cdr prop)))
        (when (member name '("TODO" "PRIORITY" "TAGS" "ALLTAGS" "ITEM" "SCHEDULED" "DEADLINE"
                             "CLOSED" "TIMESTAMP" "TIMESTAMP_IA" "FILE" "BLOCKED" "CLOCKSUM"))
          (emcp-error "%s is set with its own parameter, not properties" name))
        (if (or (null value) (emcp-org--blank-p value))
            (org-entry-delete nil name)
          (org-entry-put nil name (if (stringp value) value (format "%s" value))))))
    (when (plist-member fields :body)
      (pcase-let ((`(,beg . ,end) (progn (goto-char heading) (emcp-org--body-region))))
        (delete-region beg end)
        (goto-char beg)
        (let ((body (plist-get fields :body)))
          (when (and (stringp body) (not (string-empty-p body)))
            (emcp-org--insert-text body)))))
    (when-let* ((more (plist-get fields :append-body)))
      (pcase-let ((`(,_ . ,end) (progn (goto-char heading) (emcp-org--body-region))))
        (goto-char end)
        (emcp-org--insert-text more)))
    (goto-char heading)
    (set-marker heading nil)
    (nreverse notes)))

(defun emcp-org--fields (&rest plist)
  "Build a fields plist for `emcp-org-apply' from PLIST, dropping nil values.
:scheduled, :deadline and :tags are kept when they are :null, which clears them."
  (let (out)
    (while plist
      (let ((k (car plist)) (v (cadr plist)))
        (when v (setq out (append out (list k v)))))
      (setq plist (cddr plist)))
    out))

;;;; Read tools

(defun emcp-org--todo-keywords-doc ()
  "Describe the TODO keywords in use, for tool descriptions."
  (condition-case nil
      (progn
        (emcp-org--ensure)
        (let ((seqs (default-value 'org-todo-keywords)))
          (mapconcat (lambda (seq)
                       (mapconcat (lambda (k) (replace-regexp-in-string "(.*)" "" k))
                                  (cdr seq) " "))
                     seqs "; ")))
    (error "TODO | DONE")))

(defun emcp-org--state-ok (kw state)
  "Non-nil if TODO keyword KW fits STATE."
  (pcase state
    ("open" (member kw org-not-done-keywords))
    ("done" (member kw org-done-keywords))
    ("any" t)
    (_ (equal kw state))))

(emcp-define-tool org_todos
  (format "List TODO entries across the Org files (or one file), with state, \
priority, tags, scheduled and deadline dates.  TODO keywords in use: %s."
          (emcp-org--todo-keywords-doc))
  :read-only t
  :params ((state :doc "\"open\" (default), \"done\", \"any\", or one keyword such as \"NEXT\".")
           (tag :doc "Only entries with this tag (inherited tags count).")
           (file :doc "Only this file, ROOT/RELATIVE-PATH.")
           (match :doc "An Org match string instead of tag, e.g. \"+work-home\" or \
\"PRIORITY=\\\"A\\\"\".  With match, state defaults to \"any\".")
           (limit :type integer :default 200))
  (emcp-org--ensure)
  (let* ((files (if file (list (emcp-resolve file t)) (emcp-org-files)))
         (state (or state (if match "any" "open")))
         (matcher (cond (match match)
                        (tag (concat "+" (emcp-org--valid-tag tag)))
                        (t t)))
         out (n 0) truncated)
    (catch 'full
      (dolist (f files)
        (emcp-with-file f
          (when (derived-mode-p 'org-mode)
            (org-map-entries
             (lambda ()
               (let ((kw (org-get-todo-state)))
                 (when (and kw (emcp-org--state-ok kw state))
                   (when (>= n limit) (setq truncated t) (throw 'full nil))
                   (push (emcp-org--entry) out)
                   (cl-incf n))))
             matcher nil)))))
    (list :count n :truncated (if truncated t :false) :entries (vconcat (nreverse out)))))

(defun emcp-org--agenda-item (item)
  "Describe agenda ITEM (a string with Org's agenda text properties)."
  (let ((m (or (get-text-property 0 'org-hd-marker item)
               (get-text-property 0 'org-marker item)))
        (tod (get-text-property 0 'time-of-day item))
        (extra (get-text-property 0 'extra item)))
    (when (and m (marker-buffer m))
      (with-current-buffer (marker-buffer m)
        (org-with-wide-buffer
         (goto-char m)
         (emcp-org--entry
          (emcp-compact
           :type (get-text-property 0 'type item)
           :time (and (integerp tod) (format "%02d:%02d" (/ tod 100) (% tod 100)))
           :note (and (stringp extra)
                      (let ((e (string-trim extra "[ \t:]*" "[ \t:]*")))
                        (unless (string-empty-p e) e))))))))))

(defun emcp-org--agenda-sort-key (item)
  "Sort key for agenda ITEM: timed entries first, then deadlines, scheduled."
  (let ((tod (get-text-property 0 'time-of-day item))
        (type (or (get-text-property 0 'type item) "")))
    (+ (* 10 (if (integerp tod) tod 9999))
       (cond ((string-match-p "deadline" type) 1)
             ((string-match-p "scheduled" type) 2)
             (t 3)))))

(emcp-define-tool org_agenda
  "What is scheduled, due or timestamped on a range of days, as Org's agenda \
shows it: repeating entries appear on every date they fall on, and today's \
list includes overdue items and upcoming deadlines."
  :read-only t
  :params ((start :doc "First day: any Org date such as \"2026-12-01\", \"today\", \"mon\", \"+3d\". Default today.")
           (days :type integer :default 7 :doc "Number of days, 1 to 60.")
           (file :doc "Only this file, ROOT/RELATIVE-PATH."))
  (emcp-org--ensure)
  (require 'org-agenda)
  (let* ((days (max 1 (min 60 days)))
         (start-day (if start (time-to-days (emcp-org-read-date start)) (org-today)))
         (files (if file (list (emcp-resolve file t)) (emcp-org-files)))
         out)
    (dolist (f files) (emcp-buffer f))
    (dotimes (i days)
      (let* ((day (+ start-day i))
             (date (calendar-gregorian-from-absolute day))
             items)
        (dolist (f files)
          (setq items (append items (org-agenda-get-day-entries
                                     f date :deadline :scheduled :timestamp :sexp))))
        (setq items (sort items (lambda (a b) (< (emcp-org--agenda-sort-key a)
                                                 (emcp-org--agenda-sort-key b)))))
        (when items
          (push (list :date (format-time-string "%F %a" (org-time-from-absolute day))
                      :items (vconcat (delq nil (mapcar #'emcp-org--agenda-item items))))
                out))))
    (list :today (format-time-string "%F %a")
          :start (format-time-string "%F" (org-time-from-absolute start-day))
          :end (format-time-string "%F" (org-time-from-absolute (+ start-day days -1)))
          :days (vconcat (nreverse out)))))

(emcp-define-tool org_outline
  "List the headings of an Org file in order, with level, TODO state, tags and line."
  :read-only t
  :params ((file :required t :doc "ROOT/RELATIVE-PATH of the Org file.")
           (max-level :type integer :doc "Deepest heading level to include."))
  (emcp-org--ensure)
  (let ((f (emcp-resolve file t)) out (n 0))
    (emcp-with-file f
      (unless (derived-mode-p 'org-mode) (emcp-error "%s isn't an Org file" file))
      (goto-char (point-min))
      (while (and (re-search-forward org-outline-regexp-bol nil t) (< n 5000))
        (save-excursion
          (beginning-of-line)
          (let ((level (org-current-level)))
            (when (or (null max-level) (<= level max-level))
              (push (emcp-compact :level level
                                  :todo (org-get-todo-state)
                                  :title (org-get-heading t t t t)
                                  :tags (when-let* ((tags (org-get-tags nil t))) (vconcat tags))
                                  :line (line-number-at-pos))
                    out)
              (cl-incf n))))))
    (list :file (emcp-display-path f) :headings (vconcat (nreverse out)))))

(defun emcp-org--properties ()
  "The entry's drawer properties as a hash table, or nil."
  (let ((props (org-entry-properties nil 'standard)))
    (when props
      (let ((h (make-hash-table :test #'equal)))
        (dolist (p props) (puthash (car p) (cdr p) h))
        h))))

(emcp-define-tool org_get_entry
  "Read one Org entry: its fields, properties and full text (with sub-headings \
unless children is false)."
  :read-only t
  :params ((:include emcp-org--ref-params)
           (children :type boolean :default t :doc "Include sub-headings in the text."))
  (emcp-org--at (emcp-org-locate file olp id line)
    (let* ((beg (point))
           (end (save-excursion
                  (if children (org-end-of-subtree t t) (outline-next-heading))
                  (point))))
      (emcp-org--entry
       (emcp-compact :properties (emcp-org--properties)
                     :text (emcp-org--clip (buffer-substring-no-properties beg end)))))))

(emcp-define-tool org_search
  "Find Org entries whose heading or text contains a string (or regexp), in the \
notes roots or one file.  Returns each matching entry with the matching lines."
  :read-only t
  :params ((query :required t :doc "Text to find; case-insensitive unless it has capitals.")
           (regexp :type boolean :default nil :doc "Treat query as a regexp (ripgrep syntax).")
           (file :doc "Only this file or directory, ROOT/RELATIVE-PATH.")
           (limit :type integer :default 50 :doc "Most entries to return."))
  (emcp-org--ensure)
  (let* ((dirs (if file (list (emcp-resolve file t)) (emcp-org--note-dirs)))
         (res (emcp-files-search query dirs regexp "*.org" (* 10 limit)))
         seen order)
    (dolist (hit (cdr res))
      (let ((f (emcp-resolve (plist-get hit :path))))
        (when (emcp-org--org-file-p f)
          (emcp-with-file f
            (goto-char (point-min))
            (forward-line (1- (plist-get hit :line)))
            (let* ((top (org-before-first-heading-p))
                   (key (cons f (if top 0 (progn (org-back-to-heading t) (point)))))
                   (cell (assoc key seen))
                   (match (list :line (plist-get hit :line) :text (plist-get hit :text))))
              (cond (cell (setcdr cell (append (cdr cell) (list match))))
                    ((< (length seen) limit)
                     (push (cons key (list match)) seen)
                     (push (cons key (if top
                                         (list :file (emcp-display-path f) :line 1
                                               :title "(file text before the first heading)")
                                       (emcp-org--entry)))
                           order))))))))
    (list :truncated (if (or (car res) (>= (length seen) limit)) t :false)
          :entries (vconcat
                    (mapcar (lambda (o)
                              (append (cdr o) (list :matches (vconcat (cdr (assoc (car o) seen))))))
                            (nreverse order))))))

;;;; Write tools

(defun emcp-org--target-summary (target)
  "Describe capture TARGET in a few words."
  (let ((file (and (consp target) (stringp (nth 1 target)) (nth 1 target))))
    (pcase (car-safe target)
      ('file+headline (format "%s › %s" (emcp-org--short-file file) (nth 2 target)))
      ('file+olp (format "%s › %s" (emcp-org--short-file file) (string-join (nthcdr 2 target) " › ")))
      ('file+olp+datetree (format "%s, under today's date" (emcp-org--short-file file)))
      ('file+datetree (format "%s, under today's date" (emcp-org--short-file file)))
      ('file (emcp-org--short-file file))
      ('id (format "entry %s" (nth 1 target)))
      (_ (format "%S" target)))))

(defun emcp-org--short-file (file)
  "FILE as ROOT/RELATIVE when possible."
  (if (stringp file)
      (or (emcp-display-path (expand-file-name file (bound-and-true-p org-directory))) file)
    (format "%S" file)))

(defun emcp-org--capture-templates ()
  "The usable capture templates (full entries, not group headers)."
  (cl-remove-if-not (lambda (tpl) (and (consp tpl) (>= (length tpl) 4)))
                    (bound-and-true-p org-capture-templates)))

(defun emcp-org--templates-doc ()
  "Describe the capture templates for the tool description."
  (condition-case nil
      (let ((tpls (emcp-org--capture-templates)))
        (if (null tpls)
            "No capture templates are defined, so this tool can't be used; use org_add_entry."
          (mapconcat (lambda (tpl)
                       (format "- %s: %s (%s, filed to %s)" (nth 0 tpl) (nth 1 tpl) (nth 2 tpl)
                               (emcp-org--target-summary (nth 3 tpl))))
                     tpls "\n")))
    (error "(could not read the templates)")))

(defconst emcp-org--capture-kept-props
  '(:prepend :empty-lines :empty-lines-before :empty-lines-after :tree-type :table-line-pos)
  "Template properties that carry over to captures made through emcp.")

(emcp-define-tool org_capture
  (concat "File a new entry with one of the user's Org capture templates, in the \
place that template files to (an inbox heading, a date tree...).  The template's \
TODO keyword is used unless todo is given.  Templates:\n"
          (emcp-org--templates-doc))
  :params ((template :doc "Template key from the list. Default \"t\" if it exists.")
           (title :required t :doc "Heading text (or the text of a list item).")
           (body :doc "Text under the heading. No lines starting with \"* \".")
           (todo :doc "TODO keyword, or \"none\".")
           (priority :doc "A, B, C... or \"none\".")
           (tags :type (array string))
           (scheduled :doc "Any Org date, e.g. \"2026-12-01\", \"fri 10:00\", \"2026-12-01 +1w\".")
           (deadline :doc "Any Org date."))
  (emcp-org--ensure)
  (require 'org-capture)
  ;; The capture saves the entry before the body is added, so check first.
  (emcp-org--check-text body)
  (let* ((key (or template
                  (and (assoc "t" (emcp-org--capture-templates)) "t")
                  (emcp-error "Say which template to use:\n%s" (emcp-org--templates-doc))))
         (tpl (or (assoc key (emcp-org--capture-templates))
                  (emcp-error "No capture template \"%s\". Templates:\n%s" key (emcp-org--templates-doc))))
         (type (or (nth 2 tpl) 'entry))
         (orig (nth 4 tpl))
         (placeholder (concat "EMCP-PLACEHOLDER-" (org-id-uuid)))
         (text (pcase type
                 ('entry (concat "* " placeholder))
                 ('item (concat "- " placeholder))
                 ('checkitem (concat "- [ ] " placeholder))
                 ('table-line (concat "| " placeholder " |"))
                 (_ placeholder)))
         (kept (cl-loop for (k v) on (nthcdr 5 tpl) by #'cddr
                        when (memq k emcp-org--capture-kept-props) append (list k v)))
         (org-capture-templates
          (list (append (list "emcp-capture" "emcp" type (nth 3 tpl) text)
                        kept '(:immediate-finish t))))
         (org-bookmark-names-plist nil))
    (when (and (not (eq type 'entry)) (or body todo priority tags scheduled deadline))
      (emcp-error "Template %s adds a %s, which has no body, TODO state, tags or dates" key type))
    (org-capture nil "emcp-capture")
    (let ((m org-capture-last-stored-marker))
      (unless (and (markerp m) (marker-buffer m))
        (emcp-error "Org did not report where the capture went"))
      (with-current-buffer (marker-buffer m)
        (org-with-wide-buffer
         (goto-char m)
         (unless (search-forward placeholder nil t)
           (goto-char (point-min))
           (unless (search-forward placeholder nil t)
             (emcp-error "Could not find the captured entry")))
         (emcp-touch (buffer-file-name (buffer-base-buffer)))
         (if (not (eq type 'entry))
             (progn
               (replace-match (string-trim title) t t)
               (list :file (emcp-display-path (buffer-file-name)) :line (line-number-at-pos)
                     :template key :text (string-trim (buffer-substring-no-properties (pos-bol) (pos-eol)))))
           (org-back-to-heading t)
           (let* ((default-todo (and (stringp orig)
                                     (string-match "\\`\\*+ +\\([[:upper:]]+\\)\\b" orig)
                                     (member (match-string 1 orig) org-todo-keywords-1)
                                     (match-string 1 orig)))
                  (notes (apply #'emcp-org-apply
                                (emcp-org--fields :title title
                                                  :todo (or todo default-todo)
                                                  :priority priority :tags tags
                                                  :scheduled scheduled :deadline deadline
                                                  :body body))))
             (emcp-org--entry (emcp-compact :template key :notes (and notes (vconcat notes)))))))))))

(emcp-define-tool org_add_entry
  "Add a heading at a specific place: under a parent heading (as its last or \
first child) or at the top level of a file.  A missing .org file is created."
  :params ((file :required t :doc "ROOT/RELATIVE-PATH of the Org file.")
           (parent-olp :type (array string) :doc "Outline path of the parent heading; omit for top level.")
           (parent-id :doc "ID of the parent heading, instead of parent_olp.")
           (parent-line :type integer :doc "Line of the parent heading, to break ties.")
           (title :required t)
           (todo :doc "TODO keyword, or omit.")
           (priority)
           (tags :type (array string))
           (scheduled :doc "Any Org date.")
           (deadline :doc "Any Org date.")
           (properties :type object :doc "Property drawer entries, e.g. {\"EFFORT\": \"1:00\"}.")
           (body :doc "Text under the heading. No lines starting with \"* \".")
           (position :enum ("last" "first") :default "last"))
  (emcp-org--ensure)
  (emcp-org--check-text body)
  (let* ((f (emcp-resolve file))
         (_ (unless (or (file-exists-p f) (string-suffix-p ".org" f))
              (emcp-error "%s doesn't exist" file)))
         (parent (when (or parent-olp parent-id parent-line)
                   (emcp-org-locate (unless parent-id file) parent-olp parent-id parent-line))))
    (unless (file-exists-p f) (make-directory (file-name-directory f) t))
    (with-current-buffer (if parent (marker-buffer parent) (emcp-buffer f))
      (org-with-wide-buffer
       (let ((level
              (if parent
                  (progn (goto-char parent)
                         (prog1 (1+ (org-current-level))
                           (if (and (equal position "first") (save-excursion (org-goto-first-child)))
                               (org-goto-first-child)
                             (org-end-of-subtree t t))))
                (if (equal position "first")
                    (progn (goto-char (point-min))
                           (unless (org-at-heading-p) (outline-next-heading)))
                  (goto-char (point-max)))
                1)))
         (unless (bolp) (insert "\n"))
         (let ((start (point-marker)))
           (insert (make-string level ?*) " " (string-trim title) "\n")
           (goto-char start)
           (emcp-touch (buffer-file-name))
           (let ((notes (apply #'emcp-org-apply
                               (emcp-org--fields :todo todo :priority priority :tags tags
                                                 :scheduled scheduled :deadline deadline
                                                 :properties properties :body body))))
             (emcp-org--entry (emcp-compact :notes (and notes (vconcat notes)))))))))))

(emcp-define-tool org_update_entry
  (format "Change an Org entry: title, TODO state, priority, tags, dates, \
properties or text.  Only the fields given change; use \"\" or \"none\" to clear \
one.  State changes go through Org, so repeating entries move to their next \
date and logging works.  TODO keywords: %s." (emcp-org--todo-keywords-doc))
  :params ((:include emcp-org--ref-params)
           (title :doc "New heading text (without TODO keyword, priority or tags).")
           (todo :doc "New TODO keyword, or \"none\".")
           (priority :doc "A, B, C... or \"none\".")
           (tags :type (array string) :doc "Replace all of the entry's own tags.")
           (add-tags :type (array string))
           (remove-tags :type (array string))
           (scheduled :doc "Any Org date (\"2026-12-01\", \"tue 9:00\", \"2026-12-01 +1w\"), or \"none\".")
           (deadline :doc "Any Org date, or \"none\".")
           (properties :type object :doc "Property drawer entries to set; null or \"\" deletes one.")
           (body :doc "Replace the entry's own text (not its sub-headings). No lines \
starting with \"* \". To tick a checkbox, use org_toggle_checkbox.")
           (append-body :doc "Add text at the end of the entry's own text. No lines \
starting with \"* \"."))
  (emcp-org--at (emcp-org-locate file olp id line)
    (let ((notes (apply #'emcp-org-apply
                        (emcp-org--fields :title title :todo todo :priority priority
                                          :tags tags :add-tags add-tags :remove-tags remove-tags
                                          :scheduled scheduled :deadline deadline
                                          :properties properties :body body
                                          :append-body append-body))))
      (emcp-org--entry (emcp-compact :notes (and notes (vconcat notes)))))))

(defun emcp-org--checkbox-items ()
  "The checkbox items in the entry's own text, as (POSITION LINE TEXT)."
  (pcase-let ((`(,beg . ,end) (emcp-org--body-region))
              (items nil))
    (save-excursion
      (goto-char beg)
      (while (< (point) end)
        (when (and (org-at-item-p) (org-at-item-checkbox-p))
          (push (list (point) (line-number-at-pos)
                      (string-trim (buffer-substring-no-properties (match-end 1) (pos-eol))))
                items))
        (forward-line 1)))
    (nreverse items)))

(defun emcp-org--find-checkbox (text line)
  "Return the entry's checkbox item matching TEXT, as (POSITION LINE TEXT).
An item whose whole text is TEXT wins over items that only contain it.
LINE picks among several matches."
  (let* ((items (emcp-org--checkbox-items))
         (want (downcase (emcp-org--norm text)))
         (have (lambda (item) (downcase (emcp-org--norm (nth 2 item)))))
         (hits (or (cl-remove-if-not (lambda (i) (equal (funcall have i) want)) items)
                   (cl-remove-if-not (lambda (i) (string-search want (funcall have i))) items)))
         (listing (lambda (list)
                    (mapconcat (lambda (i) (format "line %d: %s" (nth 1 i) (nth 2 i))) list "\n"))))
    (when line
      (setq hits (cl-remove-if-not (lambda (i) (= (nth 1 i) line)) hits)))
    (cond ((null hits)
           (emcp-error "No checkbox item matches \"%s\"%s. %s" text
                       (if line (format " on line %d" line) "")
                       (if items
                           (concat "This entry's items:\n" (funcall listing items))
                         "This entry's own text has no checkboxes (sub-headings are separate entries)")))
          ((cdr hits)
           (emcp-error "%d checkbox items match \"%s\"; add item_line to pick one:\n%s"
                       (length hits) text (funcall listing hits)))
          (t (car hits)))))

(emcp-define-tool org_toggle_checkbox
  "Tick or untick one checkbox item in an entry's own text, as C-c C-c does in \
Org: parent items and [1/3] progress cookies update too."
  :params ((:include emcp-org--ref-params)
           (item :required t :doc "The item's text after the checkbox, or a part of it that only it has.")
           (item-line :type integer :doc "Line of the item, when several match.")
           (state :enum ("toggle" "on" "off") :default "toggle"))
  (emcp-org--at (emcp-org-locate file olp id line)
    (pcase-let* ((`(,pos ,at ,label) (emcp-org--find-checkbox item item-line))
                 (box (lambda () (goto-char pos) (org-at-item-checkbox-p) (match-string-no-properties 1)))
                 (before (funcall box))
                 (done (equal before "[X]"))
                 (change (pcase state ("on" (not done)) ("off" (not (equal before "[ ]"))) (_ t)))
                 (after before))
      (when change
        ;; Roll back whatever Org changed if the box itself can't change.
        (atomic-change-group
          (goto-char pos)
          ;; From [-], Org only toggles to [X]; unticking takes two steps.
          (org-toggle-checkbox)
          (when (and (equal state "off") (equal (funcall box) "[X]") (not done))
            (goto-char pos)
            (org-toggle-checkbox))
          (setq after (funcall box))
          (when (or (equal after before)
                    (and (equal state "on") (not (equal after "[X]")))
                    (and (equal state "off") (not (equal after "[ ]"))))
            (emcp-error "Org kept \"%s\" at %s. A box with sub-items follows them, \
so toggle the sub-items; in an ORDERED entry, earlier items come first" label before))))
      (goto-char m)
      (emcp-org--entry (list :item label :item_line at :checkbox after
                             :changed (if change t :false))))))

(defun emcp-org--last-heading-titled (title beg end)
  "Return the position of the last heading titled TITLE between BEG and END."
  (let ((want (emcp-org--norm title)) found)
    (save-excursion
      (goto-char beg)
      (while (re-search-forward org-outline-regexp-bol end t)
        (save-excursion
          (beginning-of-line)
          (when (equal (emcp-org--norm (org-get-heading t t t t)) want)
            (setq found (point))))))
    found))

(emcp-define-tool org_refile
  "Move an entry (with its sub-headings) under another heading, or to the top \
level of a file."
  :params ((:include emcp-org--ref-params)
           (target-file :doc "File to move it to. Required unless target_id is given.")
           (target-olp :type (array string) :doc "Outline path of the new parent; omit for the top level.")
           (target-id :doc "ID of the new parent heading."))
  (emcp-org--ensure)
  (let* ((m (emcp-org-locate file olp id line))
         (tm (when (or target-olp target-id)
               (emcp-org-locate (unless target-id target-file) target-olp target-id nil)))
         (tfile (cond (tm (buffer-file-name (marker-buffer tm)))
                      (target-file (emcp-resolve target-file t))
                      (t (emcp-error "Give target_file, target_olp or target_id"))))
         title)
    (with-current-buffer (marker-buffer m)
      (org-with-wide-buffer
       (goto-char m)
       (setq title (org-get-heading t t t t))
       (when (and tm (eq (marker-buffer tm) (current-buffer))
                  (>= tm m) (< tm (save-excursion (org-end-of-subtree t t) (point))))
         (emcp-error "Can't move an entry under itself"))
       (emcp-touch (buffer-file-name))
       (let ((org-refile-keep nil)
             (org-bookmark-names-plist nil)
             (org-log-refile (if (eq org-log-refile 'note) 'time org-log-refile))
             (org-refile-allow-creating-parent-nodes nil))
         (org-refile nil nil (list title tfile nil (and tm (marker-position tm)))))))
    (with-current-buffer (find-buffer-visiting tfile)
      (emcp-touch tfile)
      (org-with-wide-buffer
       (let* ((beg (if tm (marker-position tm) (point-min)))
              (end (if tm (save-excursion (goto-char tm) (org-end-of-subtree t t) (point)) (point-max)))
              (pos (emcp-org--last-heading-titled title beg end)))
         (if pos
             (progn (goto-char pos) (emcp-org--entry))
           (list :moved title :to (emcp-display-path tfile))))))))

(emcp-define-tool restore_sealed_entry
  "Bring an entry back out of a sealed file (an archive of finished tasks): \
move it, with its sub-headings, under a heading or to the top level of an \
ordinary file.  Use it only when the owner asks, in this conversation, to bring \
that entry back; read_sealed finds it."
  :enabled emcp-sealed-paths
  :params ((:include emcp-org--ref-params)
           (target-file :doc "File to move it to. Required unless target_id is given.")
           (target-olp :type (array string) :doc "Outline path of the new parent; omit for the top level.")
           (target-id :doc "ID of the new parent heading."))
  (emcp-org--ensure)
  (let ((emcp--allow-sealed t))
    (let ((m (emcp-org-locate file olp id line)))
      (unless (emcp-sealed-p (buffer-file-name (marker-buffer m)))
        (emcp-error "That entry isn't in a sealed file; move it with org_refile")))
    (when (or (and target-file (emcp-sealed-p (emcp-resolve target-file)))
              (and target-id
                   (emcp-sealed-p (buffer-file-name
                                   (marker-buffer (emcp-org-locate nil nil target-id nil))))))
      (emcp-error "The target is sealed too; restore the entry into an ordinary file"))
    (funcall (emcp-tool-function "org_refile")
             `((file . ,file) (olp . ,olp) (id . ,id) (line . ,line)
               (target_file . ,target-file) (target_olp . ,target-olp)
               (target_id . ,target-id)))))

(emcp-define-tool org_archive
  "Archive an entry the way Org does (by default into FILE.org_archive)."
  :destructive t
  :params ((:include emcp-org--ref-params))
  (require 'org-archive)
  (emcp-org--at (emcp-org-locate file olp id line)
    (let* ((entry (emcp-org--entry))
           (loc (ignore-errors
                  (org-archive--compute-location
                   (or (org-entry-get nil "ARCHIVE" 'inherit) org-archive-location)))))
      (org-archive-subtree)
      (when (car loc) (emcp-touch (car loc)))
      (list :archived entry :to (or (and (car loc) (emcp-display-path (car loc))) "the archive")))))

(emcp-define-tool org_delete_entry
  "Delete an entry and its sub-headings.  history_restore can undo it."
  :destructive t
  :params ((:include emcp-org--ref-params))
  (emcp-org--at (emcp-org-locate file olp id line)
    (let* ((entry (emcp-org--entry))
           (beg (point))
           (end (save-excursion (org-end-of-subtree t t) (point)))
           (text (buffer-substring-no-properties beg end)))
      (delete-region beg end)
      (list :deleted entry :text (emcp-org--clip text)))))

(provide 'emcp-org)
;;; emcp-org.el ends here
