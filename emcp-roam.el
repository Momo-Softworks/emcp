;;; emcp-roam.el --- org-roam tools for emcp -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Momo Softworks
;; This file is not part of GNU Emacs.  License: GPL-3.0-or-later.

;;; Commentary:

;; roam_search, roam_get_node and roam_create_node, available when
;; org-roam is installed.  The database is synced before queries (at most
;; once a minute) and every few minutes while `emcp-mode' is on, because
;; notes that arrive by file sync never pass through org-roam's save hook.

;;; Code:

(require 'emcp)
(require 'emcp-files)

(declare-function org-roam-db-sync "org-roam-db")
(declare-function org-roam-db-query "org-roam-db")
(declare-function org-roam-db-update-file "org-roam-db")
(declare-function org-roam-node-list "org-roam-node")
(declare-function org-roam-node-from-id "org-roam-node")
(declare-function org-roam-node-create "org-roam-node")
(declare-function org-roam-node-slug "org-roam-node")
(declare-function org-roam-node-id "org-roam-node")
(declare-function org-roam-node-title "org-roam-node")
(declare-function org-roam-node-file "org-roam-node")
(declare-function org-roam-node-level "org-roam-node")
(declare-function org-roam-node-point "org-roam-node")
(declare-function org-roam-node-tags "org-roam-node")
(declare-function org-roam-node-aliases "org-roam-node")
(declare-function org-roam-node-olp "org-roam-node")
(declare-function org-roam-backlinks-get "org-roam-mode")
(declare-function org-roam-backlink-source-node "org-roam-mode")
(declare-function org-id-uuid "org-id")
(defvar org-roam-directory)

(defcustom emcp-roam-sync-interval 60
  "Seconds after a roam database sync before queries sync again."
  :type 'integer :group 'emcp)

(defcustom emcp-roam-background-sync 300
  "Seconds between background roam database syncs while `emcp-mode' is on.
nil turns background syncing off."
  :type '(choice (const nil) integer) :group 'emcp)

(defvar emcp-roam--last-sync 0)
(defvar emcp-roam--timer nil)

(defun emcp-roam--available-p ()
  "Non-nil if org-roam can be used."
  (or (featurep 'org-roam) (locate-library "org-roam")))

(defun emcp-roam--sync (&optional force)
  "Sync the org-roam database if it hasn't been recently (or FORCE)."
  (when (and (emcp-roam--available-p)
             (or force (> (- (float-time) emcp-roam--last-sync) emcp-roam-sync-interval)))
    (require 'org-roam)
    (let ((inhibit-message t))
      (org-roam-db-sync))
    (setq emcp-roam--last-sync (float-time))))

(defun emcp-roam--ensure ()
  "Load org-roam and bring its database up to date."
  (unless (emcp-roam--available-p)
    (emcp-error "org-roam isn't installed in this Emacs"))
  (require 'org)
  (require 'org-id)
  (require 'org-roam)
  (emcp-roam--sync))

(defun emcp-roam--dir ()
  "The directory new notes go to."
  (let ((dir (or (emcp-root "roam") (and (boundp 'org-roam-directory) org-roam-directory))))
    (unless (and dir (emcp-in-roots-p dir))
      (emcp-error "The org-roam directory isn't one of emcp's roots"))
    (expand-file-name dir)))

(defun emcp-roam--node (node)
  "Describe org-roam NODE."
  (emcp-compact
   :id (org-roam-node-id node)
   :title (org-roam-node-title node)
   :file (emcp-display-path (org-roam-node-file node))
   :level (org-roam-node-level node)
   :olp (when-let* ((olp (org-roam-node-olp node))) (vconcat olp))
   :tags (when-let* ((tags (org-roam-node-tags node))) (vconcat tags))
   :aliases (when-let* ((a (org-roam-node-aliases node))) (vconcat a))))

(defun emcp-roam--visible-nodes ()
  "Nodes whose files lie in the roots."
  (cl-remove-if-not (lambda (n) (emcp-in-roots-p (org-roam-node-file n)))
                    (org-roam-node-list)))

(defun emcp-roam--matches-p (node query)
  "Non-nil if NODE's title, aliases or tags contain QUERY (case-insensitively)."
  (let ((case-fold-search t)
        (q (regexp-quote query)))
    (cl-some (lambda (s) (and s (string-match-p q s)))
             (append (list (org-roam-node-title node))
                     (org-roam-node-aliases node)
                     (org-roam-node-tags node)))))

(emcp-define-tool roam_search
  "Find org-roam notes by title, alias or tag.  For the text inside notes use \
org_search or search_files."
  :read-only t
  :enabled (emcp-roam--available-p)
  :params ((query :doc "Text in the title, an alias or a tag. Omit to list notes.")
           (tag :doc "Only notes with this tag.")
           (limit :type integer :default 100))
  (emcp-roam--ensure)
  (let* ((nodes (cl-remove-if-not
                 (lambda (n)
                   (and (or (null query) (emcp-roam--matches-p n query))
                        (or (null tag) (member tag (org-roam-node-tags n)))))
                 (emcp-roam--visible-nodes)))
         (nodes (sort nodes (lambda (a b) (string-lessp (downcase (org-roam-node-title a))
                                                        (downcase (org-roam-node-title b)))))))
    (list :count (length nodes)
          :truncated (if (> (length nodes) limit) t :false)
          :nodes (vconcat (mapcar #'emcp-roam--node (take limit nodes))))))

(defun emcp-roam--find (id title)
  "Return the node with ID, or titled (or aliased) TITLE."
  (cond
   (id (or (org-roam-node-from-id id) (emcp-error "No note has the ID %s" id)))
   (title
    (let* ((nodes (emcp-roam--visible-nodes))
           (exact (cl-remove-if-not
                   (lambda (n) (cl-some (lambda (s) (string-equal-ignore-case s title))
                                        (cons (org-roam-node-title n) (org-roam-node-aliases n))))
                   nodes)))
      (cond ((null exact)
             (let ((close (cl-remove-if-not (lambda (n) (emcp-roam--matches-p n title)) nodes)))
               (emcp-error "No note titled \"%s\"%s" title
                           (if close
                               (concat "; similar: "
                                       (mapconcat #'org-roam-node-title (take 10 close) ", "))
                             ""))))
            ((cdr exact)
             (emcp-error "%d notes are titled \"%s\"; use the id: %s" (length exact) title
                         (mapconcat (lambda (n) (format "%s (%s)" (org-roam-node-id n)
                                                        (emcp-display-path (org-roam-node-file n))))
                                    exact ", ")))
            (t (car exact)))))
   (t (emcp-error "Give the note's id or title"))))

(defun emcp-roam--text (node)
  "The text of NODE: the whole file for a file node, else its subtree."
  (let ((file (org-roam-node-file node)))
    (with-current-buffer (emcp-buffer file)
      (org-with-wide-buffer
       (if (zerop (org-roam-node-level node))
           (buffer-substring-no-properties (point-min) (point-max))
         (goto-char (org-roam-node-point node))
         (org-back-to-heading t)
         (buffer-substring-no-properties (point) (save-excursion (org-end-of-subtree t t) (point))))))))

(defun emcp-roam--links-from (id)
  "Notes that the note ID links to."
  (let ((rows (org-roam-db-query
               [:select :distinct [links:dest nodes:title]
                :from links :left-join nodes :on (= links:dest nodes:id)
                :where (and (= links:source $s1) (= links:type "id"))]
               id)))
    (vconcat (mapcar (lambda (r) (emcp-compact :id (nth 0 r) :title (nth 1 r))) rows))))

(emcp-define-tool roam_get_node
  "Read an org-roam note: its text, tags and aliases, the notes it links to \
and the notes that link to it."
  :read-only t
  :enabled (emcp-roam--available-p)
  :params ((id :doc "The note's ID.")
           (title :doc "The note's title or an alias, instead of id."))
  (emcp-roam--ensure)
  (let ((node (emcp-roam--find id title)))
    (append (emcp-roam--node node)
            (list :text (let ((text (emcp-roam--text node)))
                          (if (> (length text) 60000)
                              (concat (substring text 0 60000) "\n[... truncated; use read_file]")
                            text))
                  :links (emcp-roam--links-from (org-roam-node-id node))
                  :backlinks (vconcat
                              (cl-remove-duplicates
                               (mapcar (lambda (b) (let ((src (org-roam-backlink-source-node b)))
                                                     (emcp-compact :id (org-roam-node-id src)
                                                                   :title (org-roam-node-title src)
                                                                   :file (emcp-display-path (org-roam-node-file src)))))
                                       (org-roam-backlinks-get node))
                               :test #'equal))))))

(emcp-define-tool roam_create_node
  "Create a new org-roam note as its own file.  Link to other notes in the body \
with [[id:THEIR-ID][Their title]]."
  :enabled (emcp-roam--available-p)
  :params ((title :required t)
           (body :doc "The note's text (Org markup).")
           (tags :type (array string))
           (aliases :type (array string))
           (directory :doc "Subdirectory of the roam directory, if any."))
  (emcp-roam--ensure)
  (when (cl-some (lambda (n) (string-equal-ignore-case (org-roam-node-title n) title))
                 (emcp-roam--visible-nodes))
    (emcp-error "A note titled \"%s\" already exists; use roam_get_node or edit_file" title))
  (dolist (tag tags)
    (unless (string-match-p "\\`[[:alnum:]_@#%]+\\'" tag)
      (emcp-error "\"%s\" can't be an Org tag" tag)))
  (let* ((root (emcp-roam--dir))
         (dir (if directory
                  (emcp-resolve (concat (emcp-display-path root) "/" directory))
                root))
         (slug (org-roam-node-slug (org-roam-node-create :title title)))
         (file (expand-file-name (format "%s-%s.org" (format-time-string "%Y%m%d%H%M%S") slug) dir))
         (id (org-id-uuid))
         (text (concat ":PROPERTIES:\n:ID:       " id "\n"
                       (when aliases
                         (concat ":ROAM_ALIASES: "
                                 (mapconcat (lambda (a) (prin1-to-string a)) aliases " ") "\n"))
                       ":END:\n#+title: " title "\n"
                       (when tags (concat "#+filetags: :" (string-join tags ":") ":\n"))
                       "\n" (or body "") (if (and body (string-suffix-p "\n" body)) "" "\n"))))
    (emcp-files-write file text)
    (org-roam-db-update-file file)
    (list :id id :title title :file (emcp-display-path file))))

(defun emcp-roam--mode-hook ()
  "Start or stop background database syncing with `emcp-mode'."
  (when emcp-roam--timer (cancel-timer emcp-roam--timer) (setq emcp-roam--timer nil))
  (when (and emcp-mode emcp-roam-background-sync (emcp-roam--available-p))
    (run-with-idle-timer 10 nil (lambda () (ignore-errors (emcp-roam--sync t))))
    (setq emcp-roam--timer
          (run-with-timer emcp-roam-background-sync emcp-roam-background-sync
                          (lambda () (ignore-errors (emcp-roam--sync t)))))))

(add-hook 'emcp-mode-hook #'emcp-roam--mode-hook)

(provide 'emcp-roam)
;;; emcp-roam.el ends here
