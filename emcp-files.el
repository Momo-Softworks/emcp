;;; emcp-files.el --- File tools for emcp -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Momo Softworks
;; This file is not part of GNU Emacs.  License: GPL-3.0-or-later.

;;; Commentary:

;; list_files, read_file, search_files, write_file, edit_file, move_file
;; and delete_file.  Writes go through Emacs buffers, so modes, hooks and
;; any open buffers stay consistent with what is on disk.

;;; Code:

(require 'emcp)

(defcustom emcp-read-max-lines 2000
  "Most lines `read_file' returns in one call."
  :type 'integer :group 'emcp)

(defcustom emcp-list-max-entries 1000
  "Most entries `list_files' returns."
  :type 'integer :group 'emcp)

(defun emcp-files--entry (file)
  "Describe FILE for listings."
  (let ((attrs (file-attributes file)))
    (list :path (emcp-display-path file)
          :type (if (eq t (file-attribute-type attrs)) "directory" "file")
          :size (file-attribute-size attrs)
          :modified (format-time-string "%FT%T%z" (file-attribute-modification-time attrs)))))

(emcp-define-tool list_files
  "List files and directories.  With no path, list the roots.  \
Directories such as .git, .stversions and package caches are skipped."
  :read-only t
  :params ((path :doc "ROOT or ROOT/DIR, e.g. \"org\" or \"org/GTD\". Omit to list the roots.")
           (recursive :type boolean :doc "Include everything below, not just direct children." :default nil)
           (pattern :doc "Only names matching this glob, e.g. \"*.org\"."))
  (if (or (null path) (string-empty-p path))
      (mapcar (lambda (r) (list :path (car r) :type "root" :directory (cdr r)
                                :exists (if (file-directory-p (cdr r)) t :false)))
              (emcp-roots))
    (let* ((dir (emcp-resolve path t))
           (re (if pattern (wildcard-to-regexp pattern) "")))
      (unless (file-directory-p dir) (emcp-error "%s is a file, not a directory" path))
      (let* ((files (if recursive
                        (emcp-files-under dir re)
                      (cl-remove-if
                       (lambda (f) (or (member (file-name-nondirectory f) emcp-ignored-directories)
                                       (emcp-hidden-p f)
                                       (and pattern (file-directory-p f)
                                            (not (string-match-p re (file-name-nondirectory f))))))
                       (directory-files dir t (if pattern re directory-files-no-dot-files-regexp) t))))
             (files (cl-remove-if (lambda (f) (member (file-name-nondirectory f) '("." ".."))) files))
             (total (length files)))
        (list :path (emcp-display-path dir)
              :total total
              :truncated (if (> total emcp-list-max-entries) t :false)
              :entries (vconcat (mapcar #'emcp-files--entry (take emcp-list-max-entries (sort files #'string<)))))))))

(defun emcp-files--text (file)
  "Return the current text of FILE, from its buffer when one is open."
  (if-let* ((buf (find-buffer-visiting file)))
      (with-current-buffer (emcp-buffer file)
        (save-restriction (widen) (buffer-substring-no-properties (point-min) (point-max))))
    (with-temp-buffer
      (insert-file-contents file)
      (buffer-string))))

(emcp-define-tool read_file
  "Read a text file, optionally a range of lines.  Lines are numbered from 1."
  :read-only t
  :params ((path :required t :doc "ROOT/RELATIVE-PATH of the file.")
           (start-line :type integer :doc "First line to return (default 1).")
           (end-line :type integer :doc "Last line to return (default: start + 1999)."))
  (let ((file (emcp-resolve path t)))
    (when (file-directory-p file) (emcp-error "%s is a directory; use list_files" path))
    (let* ((text (emcp-files--text file))
           (lines (split-string text "\n"))
           (total (if (string-suffix-p "\n" text) (1- (length lines)) (length lines)))
           (start (max 1 (or start-line 1)))
           (end (min total (or end-line (+ start emcp-read-max-lines -1))
                     (+ start emcp-read-max-lines -1))))
      (list :path (emcp-display-path file)
            :total_lines total
            :start_line start
            :end_line end
            :content (if (> start total) ""
                       (mapconcat #'identity (seq-subseq lines (1- start) end) "\n"))))))

(defun emcp-files--rg (pattern dirs regexp glob limit)
  "Search DIRS for PATTERN with ripgrep; return (TRUNCATED . MATCHES)."
  ;; --with-filename: given a single file, ripgrep otherwise leaves the
  ;; name out, and every match would fail to parse below.
  (let ((args (append (list "--line-number" "--no-heading" "--color=never"
                            "--with-filename" "--max-columns=400" "--smart-case" "--null")
                      (unless regexp (list "--fixed-strings"))
                      (when glob (list "--glob" glob))
                      (mapcan (lambda (d) (list "--glob" (format "!%s/" d)))
                              emcp-ignored-directories)
                      (list "--regexp" pattern "--")
                      dirs))
        matches (n 0) truncated)
    (with-temp-buffer
      (let ((status (apply #'process-file "rg" nil t nil args)))
        (unless (memq status '(0 1))
          (emcp-error "ripgrep failed: %s" (string-trim (buffer-string)))))
      (goto-char (point-min))
      (while (and (not (eobp)) (not truncated))
        (let ((line (buffer-substring-no-properties (pos-bol) (pos-eol))))
          (when (and (string-match "\\`\\([^\0]+\\)\0\\([0-9]+\\):\\(.*\\)\\'" line)
                     (not (save-match-data (emcp-hidden-p (match-string 1 line)))))
            (if (>= n limit)
                (setq truncated t)
              (push (list :path (emcp-display-path (match-string 1 line))
                          :line (string-to-number (match-string 2 line))
                          :text (match-string 3 line))
                    matches)
              (cl-incf n))))
        (forward-line 1)))
    (cons truncated (nreverse matches))))

(defun emcp-files--elisp-search (pattern dirs regexp glob limit)
  "Search DIRS for PATTERN without ripgrep; return (TRUNCATED . MATCHES)."
  (let ((re (if regexp pattern (regexp-quote pattern)))
        (case-fold-search (not (string-match-p "[[:upper:]]" pattern)))
        matches (n 0) truncated)
    (catch 'done
      (dolist (dir dirs)
        ;; As with ripgrep, a file named directly is searched whatever GLOB says.
        (dolist (file (if (file-directory-p dir)
                          (emcp-files-under dir (if glob (wildcard-to-regexp glob) ""))
                        (list dir)))
          (when (and (file-regular-p file) (< (or (file-attribute-size (file-attributes file)) 0) 5000000))
            (with-temp-buffer
              (insert-file-contents file)
              (goto-char (point-min))
              (while (re-search-forward re nil t)
                (when (>= n limit) (setq truncated t) (throw 'done nil))
                (push (list :path (emcp-display-path file)
                            :line (line-number-at-pos)
                            :text (truncate-string-to-width
                                   (buffer-substring-no-properties (pos-bol) (pos-eol)) 400))
                      matches)
                (cl-incf n)
                (forward-line 1)))))))
    (cons truncated (nreverse matches))))

(defun emcp-files-search (pattern dirs &optional regexp glob limit)
  "Search DIRS for PATTERN; return (TRUNCATED . MATCHES).
Each match is a plist (:path :line :text).  Uses ripgrep when available.
REGEXP, GLOB and LIMIT are as for the search_files tool."
  (funcall (if (executable-find "rg") #'emcp-files--rg #'emcp-files--elisp-search)
           pattern dirs regexp glob (or limit 100)))

(emcp-define-tool search_files
  "Search file contents across the roots (or one root or directory).  \
Plain text by default; case-insensitive unless the pattern has capitals."
  :read-only t
  :params ((pattern :required t :doc "Text to find, or a regexp with regexp=true.")
           (path :doc "ROOT or ROOT/DIR to search (default: the notes roots).")
           (regexp :type boolean :doc "Treat pattern as a regular expression (ripgrep syntax)." :default nil)
           (glob :doc "Only files matching this glob, e.g. \"*.org\".")
           (limit :type integer :default 100 :doc "Most matches to return."))
  (let* ((dirs (if path (list (emcp-resolve path t))
                 (or (delq nil (mapcar #'emcp-root emcp-notes-roots))
                     (mapcar #'cdr (emcp-roots)))))
         (res (emcp-files-search pattern dirs regexp glob limit)))
    (list :matches (vconcat (cdr res)) :truncated (if (car res) t :false))))

(defun emcp-files-write (file content)
  "Replace FILE's text with CONTENT through its buffer, then save."
  (make-directory (file-name-directory file) t)
  (with-current-buffer (emcp-buffer file)
    (save-restriction
      (widen)
      (let ((inhibit-read-only t))
        (erase-buffer)
        (insert content)))
    (save-buffer))
  (emcp-touch file))

(emcp-define-tool write_file
  "Create a file or replace its whole contents.  Parent directories are created."
  :destructive t
  :params ((path :required t :doc "ROOT/RELATIVE-PATH of the file.")
           (content :required t :doc "The complete new contents."))
  (let ((file (emcp-resolve path)))
    (when (file-directory-p file) (emcp-error "%s is a directory" path))
    (let ((existed (file-exists-p file)))
      (emcp-files-write file content)
      (list :path (emcp-display-path file) :created (if existed :false t)
            :bytes (string-bytes content)))))

(emcp-define-tool edit_file
  "Replace exact text in a file.  old_text must match exactly once unless \
replace_all is true; include enough surrounding text to make it unique."
  :params ((path :required t :doc "ROOT/RELATIVE-PATH of the file.")
           (old-text :required t :doc "Text to find, exactly as it appears.")
           (new-text :required t :doc "Replacement text (may be empty).")
           (replace-all :type boolean :default nil :doc "Replace every occurrence."))
  (let ((file (emcp-resolve path t))
        (case-fold-search nil)
        positions)
    (with-current-buffer (emcp-buffer file)
      (save-excursion
        (save-restriction
          (widen)
          (goto-char (point-min))
          (while (search-forward old-text nil t)
            (push (match-beginning 0) positions))
          (setq positions (nreverse positions))
          (cond
           ((null positions)
            (emcp-error "old_text was not found in %s (it must match exactly, \
including whitespace)" path))
           ((and (cdr positions) (not replace-all))
            (emcp-error "old_text occurs %d times in %s (lines %s); add context \
or set replace_all" (length positions) path
                        (mapconcat (lambda (p) (number-to-string (line-number-at-pos p)))
                                   positions ", "))))
          (let ((inhibit-read-only t))
            (dolist (p (reverse positions))
              (goto-char p)
              (delete-region p (+ p (length old-text)))
              (insert new-text)))))
      (save-buffer))
    (emcp-touch file)
    (list :path (emcp-display-path file) :replacements (length positions))))

(defun emcp-files--forget (file)
  "Save and kill any buffer visiting FILE."
  (when-let* ((buf (find-buffer-visiting file)))
    (with-current-buffer buf
      (when (buffer-modified-p) (save-buffer))
      (set-buffer-modified-p nil))
    (kill-buffer buf)))

(emcp-define-tool move_file
  "Move or rename a file, within or between roots."
  :destructive t
  :params ((from :required t :doc "ROOT/RELATIVE-PATH of the file to move.")
           (to :required t :doc "New ROOT/RELATIVE-PATH.")
           (overwrite :type boolean :default nil :doc "Replace an existing file at the destination."))
  (let ((src (emcp-resolve from t))
        (dst (emcp-resolve to)))
    (when (file-directory-p src) (emcp-error "Only files can be moved"))
    (when (and (file-exists-p dst) (not overwrite))
      (emcp-error "%s already exists; set overwrite to replace it" to))
    (emcp-files--forget src)
    (emcp-files--forget dst)
    (make-directory (file-name-directory dst) t)
    (rename-file src dst overwrite)
    (emcp-touch src)
    (emcp-touch dst)
    (list :from (emcp-display-path src) :to (emcp-display-path dst))))

(emcp-define-tool delete_file
  "Delete a file (or an empty directory).  history_restore can bring it back \
when the file is in a root with history."
  :destructive t
  :params ((path :required t :doc "ROOT/RELATIVE-PATH of the file."))
  (let ((file (emcp-resolve path t)))
    (when (member file (mapcar (lambda (r) (directory-file-name (cdr r))) (emcp-roots)))
      (emcp-error "Refusing to delete a root"))
    (if (file-directory-p file)
        (if (directory-empty-p file)
            (delete-directory file)
          (emcp-error "%s is a directory that isn't empty" path))
      (emcp-files--forget file)
      (let ((delete-by-moving-to-trash nil))
        (delete-file file)))
    (emcp-touch file)
    (list :deleted (emcp-display-path file))))

;;;; Sealed files

(defun emcp-files--sealed-files ()
  "Every file covered by `emcp-sealed-paths', as sorted absolute names."
  (let* ((emcp--allow-sealed t)
         (names (delete-dups (mapcar (lambda (p) (car (split-string p "/" t)))
                                     emcp-sealed-paths)))
         out)
    (dolist (r (emcp-roots))
      (when (member (car r) names)
        (dolist (f (emcp-files-under (cdr r) ""))
          (when (emcp-sealed-p f) (push f out)))))
    (sort out #'string<)))

(emcp-define-tool read_sealed
  "Open the owner's sealed files: archives of finished tasks and anything else \
they keep out of reach of the other tools.  Use it only when the owner asks, in \
this conversation, for something in them, and read only what that needs; never \
to look around or to gather context.  With no path or pattern it lists the \
sealed files; with pattern it searches them (or just path); with path alone it \
reads that file."
  :read-only t
  :enabled emcp-sealed-paths
  :params ((path :doc "ROOT/RELATIVE-PATH of a sealed file.")
           (pattern :doc "Text to find; case-insensitive unless it has capitals.")
           (regexp :type boolean :default nil :doc "Treat pattern as a regular expression (ripgrep syntax).")
           (start-line :type integer :doc "With path: first line to return (default 1).")
           (end-line :type integer :doc "With path: last line to return.")
           (limit :type integer :default 50 :doc "Most matches to return."))
  (let* ((emcp--allow-sealed t)
         (file (when path (emcp-resolve path t))))
    (when (and file (not (emcp-sealed-p file)))
      (emcp-error "%s isn't sealed; read it with read_file" path))
    (when (and file (file-directory-p file))
      (emcp-error "%s is a directory; call read_sealed without path to list the sealed files" path))
    (cond
     (pattern
      (let* ((files (if file (list file) (emcp-files--sealed-files)))
             (res (if files (emcp-files-search pattern files regexp nil limit) '(nil))))
        (list :matches (vconcat (cdr res)) :truncated (if (car res) t :false))))
     (file
      (funcall (emcp-tool-function "read_file")
               `((path . ,path) (start_line . ,start-line) (end_line . ,end-line))))
     (t
      (list :sealed (vconcat emcp-sealed-paths)
            :files (vconcat (mapcar #'emcp-files--entry (emcp-files--sealed-files))))))))

(provide 'emcp-files)
;;; emcp-files.el ends here
