;;; emcp-history.el --- Undo history for emcp -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Momo Softworks
;; This file is not part of GNU Emacs.  License: GPL-3.0-or-later.

;;; Commentary:

;; Each root that isn't a git repository of its own gets a private git
;; repository under `emcp-history-directory' (never inside the root, so
;; file sync doesn't copy it).  Before a tool writes, anything that
;; changed since the last snapshot is committed as an outside change;
;; after it writes, the tool's change is committed as "emcp: TOOL ...".
;; history_log, history_diff and history_restore work on those commits.

;;; Code:

(require 'emcp)

(defcustom emcp-history-directory
  (expand-file-name "emcp/history" (or (getenv "XDG_DATA_HOME") "~/.local/share"))
  "Where the history repositories live, one per root."
  :type 'directory :group 'emcp)

(defcustom emcp-history-roots 'auto
  "Roots that get history: `auto' (every root that isn't itself a git
repository), a list of root names, or nil for none."
  :type '(choice (const auto) (repeat string) (const nil)) :group 'emcp)

(defconst emcp-history--exclude
  ".stfolder/\n.stversions/\n.stignore\n*.tmp\n.syncthing.*\n~syncthing~*\n.#*\n#*#\n*~\n"
  "Patterns the history repositories ignore.")

(defun emcp-history--roots ()
  "Roots that have history, as (NAME . DIR)."
  (cl-remove-if-not
   (lambda (r)
     (and (file-directory-p (cdr r))
          (if (eq emcp-history-roots 'auto)
              (not (file-exists-p (expand-file-name ".git" (cdr r))))
            (member (car r) emcp-history-roots))))
   (emcp-roots)))

(defun emcp-history--root-for (path)
  "The history root containing PATH (ROOT or ROOT/RELATIVE), or an error."
  (let* ((abs (emcp-resolve path))
         (root (cl-find-if (lambda (r) (emcp--inside-p abs (cdr r))) (emcp-history--roots))))
    (or root (emcp-error "%s isn't in a root with history (roots that are git \
repositories use config_status instead)" path))))

(defun emcp-history--gitdir (root)
  "The git directory holding ROOT's history."
  (expand-file-name (concat (car root) ".git") emcp-history-directory))

(defun emcp-history--git (root &rest args)
  "Run git ARGS on ROOT's history; return (STATUS . OUTPUT)."
  (let ((default-directory (cdr root))
        (process-environment (append '("GIT_TERMINAL_PROMPT=0" "LC_ALL=C") process-environment)))
    (with-temp-buffer
      (let ((status (apply #'process-file "git" nil t nil
                           (concat "--git-dir=" (emcp-history--gitdir root))
                           (concat "--work-tree=" (directory-file-name (cdr root)))
                           "-c" "core.quotepath=false" "-c" "user.name=emcp"
                           "-c" "user.email=emcp@localhost" "-c" "commit.gpgsign=false"
                           "-c" "core.hooksPath=/dev/null"
                           args)))
        (cons status (buffer-string))))))

(defun emcp-history--git-ok (root &rest args)
  "Run git ARGS on ROOT's history and return its output, or signal an error."
  (let ((res (apply #'emcp-history--git root args)))
    (unless (eq 0 (car res))
      (emcp-error "git %s failed: %s" (car args) (string-trim (cdr res))))
    (cdr res)))

(defun emcp-history--ensure (root)
  "Create ROOT's history repository if needed."
  (let ((gitdir (emcp-history--gitdir root)))
    (unless (file-exists-p (expand-file-name "HEAD" gitdir))
      (unless (executable-find "git") (emcp-error "History needs git, which isn't installed"))
      (make-directory gitdir t)
      (emcp-history--git-ok root "init" "-q")
      (make-directory (expand-file-name "info" gitdir) t)
      (with-temp-file (expand-file-name "info/exclude" gitdir)
        (insert emcp-history--exclude)))))

(defun emcp-history--snapshot (root message)
  "Commit everything in ROOT that changed, with MESSAGE; non-nil if anything did."
  (emcp-history--ensure root)
  (emcp-history--git-ok root "add" "-A" ".")
  (when (eq 1 (car (emcp-history--git root "diff" "--cached" "--quiet")))
    (emcp-history--git-ok root "commit" "-q" "--no-verify" "-m" message)
    t))

(defun emcp-history--before (_tool)
  "Snapshot outside changes before a tool writes."
  (when (executable-find "git")
    (dolist (root (emcp-history--roots))
      (condition-case err
          (emcp-history--snapshot root "Changes from outside emcp (sync or edits elsewhere)")
        (error (display-warning 'emcp (format "History snapshot failed: %s"
                                              (error-message-string err))))))))

(defun emcp-history--after (tool files)
  "Commit what TOOL changed in FILES."
  (when (executable-find "git")
    (dolist (root (emcp-history--roots))
      (let ((mine (cl-remove-if-not (lambda (f) (emcp--inside-p f (cdr root))) files)))
        (when mine
          (condition-case err
              (emcp-history--snapshot
               root (format "emcp: %s %s" tool
                            (mapconcat (lambda (f) (or (emcp-display-path f) f)) mine ", ")))
            (error (display-warning 'emcp (format "History commit failed: %s"
                                                  (error-message-string err))))))))))

(add-hook 'emcp-before-write-functions #'emcp-history--before)
(add-hook 'emcp-after-write-functions #'emcp-history--after)

(defun emcp-history--excludes (root)
  "Git pathspecs that keep ROOT's sealed paths out of logs and diffs.
Git's plain pathspecs let * match across directories, as
`emcp-sealed-paths' does.  Syncthing's conflict copies of a sealed file
are left out too; its versions are never in the history."
  (let ((prefix (concat (car root) "/")))
    (cl-loop for p in emcp-sealed-paths
             for clean = (string-trim p "/+" "/+")
             when (string-prefix-p prefix clean)
             append (let* ((rel (substring clean (length prefix)))
                           (ext (file-name-extension rel t)))
                      (cons (concat ":(exclude)" rel)
                            (unless (string-empty-p ext)
                              (list (concat ":(exclude)" (file-name-sans-extension rel)
                                            ".sync-conflict-*" ext))))))))

(defun emcp-history--rel (root path)
  "PATH relative to ROOT, or \".\" for the root itself."
  (let ((rel (file-relative-name (emcp-resolve path) (cdr root))))
    (if (member rel '("." "./")) "." rel)))

(defun emcp-history--log (root rel limit)
  "Parsed log of ROOT limited to REL, newest first, at most LIMIT entries."
  (when (file-exists-p (expand-file-name "HEAD" (emcp-history--gitdir root)))
    (let ((res (apply #'emcp-history--git root "log" (format "-n%d" limit)
                      "--format=%x1e%h%x1f%cI%x1f%s" "--name-status" "--" rel
                      (emcp-history--excludes root))))
      (when (eq 0 (car res))
        (delq nil
              (mapcar
               (lambda (chunk)
                 (let* ((lines (split-string chunk "\n" t))
                        (head (split-string (car lines) "\x1f")))
                   (when (= 3 (length head))
                     (list :root (car root) :commit (nth 0 head) :date (nth 1 head) :message (nth 2 head)
                           :files (vconcat
                                   (mapcar (lambda (l)
                                             (let ((parts (split-string l "\t")))
                                               (format "%s %s/%s" (car parts) (car root)
                                                       (car (last parts)))))
                                           (cdr lines)))))))
               (split-string (cdr res) "\x1e" t)))))))

(emcp-define-tool history_log
  "List recent snapshots: every emcp change (\"emcp: ...\") and every batch of \
changes made elsewhere, newest first, with the files each touched."
  :read-only t
  :params ((path :doc "ROOT or ROOT/FILE to limit the history to. Default: everything.")
           (limit :type integer :default 20))
  (let* ((entries (if path
                      (let ((root (emcp-history--root-for path)))
                        (emcp-history--log root (emcp-history--rel root path) limit))
                    (apply #'append (mapcar (lambda (r) (emcp-history--log r "." limit))
                                            (emcp-history--roots)))))
         (entries (sort entries (lambda (a b) (string> (plist-get a :date) (plist-get b :date))))))
    (list :roots (vconcat (mapcar #'car (emcp-history--roots)))
          :snapshots (vconcat (take limit entries)))))

(defun emcp-history--root-with-commit (commit)
  "The history root that has COMMIT."
  (or (cl-find-if (lambda (r)
                    (and (file-exists-p (expand-file-name "HEAD" (emcp-history--gitdir r)))
                         (eq 0 (car (emcp-history--git r "cat-file" "-e" (concat commit "^{commit}"))))))
                  (emcp-history--roots))
      (emcp-error "No snapshot %s; history_log lists them" commit)))

(emcp-define-tool history_diff
  "Show what a snapshot changed, or with to_now, everything that changed since it."
  :read-only t
  :params ((commit :required t :doc "Snapshot id from history_log.")
           (path :doc "Only this ROOT/FILE.")
           (to-now :type boolean :default nil :doc "Diff from the snapshot to the current files."))
  (let* ((root (if path (emcp-history--root-for path) (emcp-history--root-with-commit commit)))
         (rel (if path (emcp-history--rel root path) "."))
         (out (if to-now
                  (progn (emcp-history--snapshot root "Changes from outside emcp (sync or edits elsewhere)")
                         (apply #'emcp-history--git-ok root "diff" "--stat" "--patch"
                                commit "--" rel (emcp-history--excludes root)))
                (apply #'emcp-history--git-ok root "show" "--format=%h %cI %s" "--stat" "--patch"
                       commit "--" rel (emcp-history--excludes root)))))
    (list :root (car root) :commit commit
          :diff (if (> (length out) 50000)
                    (concat (substring out 0 50000) "\n[... diff truncated; narrow it with path]")
                  out))))

(defun emcp-history--changed-files (root)
  "Files that differ between ROOT's last snapshot and the work tree."
  (let ((out (cdr (emcp-history--git root "status" "--porcelain" "--untracked-files=all"))))
    (delq nil (mapcar (lambda (l) (when (> (length l) 3)
                                    (expand-file-name (car (last (split-string (substring l 3) " -> ")))
                                                      (cdr root))))
                      (split-string out "\n" t)))))

(defun emcp-history--last-emcp-commit (roots)
  "The newest \"emcp:\" snapshot among ROOTS, as (ROOT COMMIT MESSAGE)."
  (let (best)
    (dolist (r roots)
      (when (file-exists-p (expand-file-name "HEAD" (emcp-history--gitdir r)))
        (let ((res (emcp-history--git r "log" "-n1" "--grep=^emcp: " "--format=%H%x1f%cI%x1f%s")))
          (when (and (eq 0 (car res)) (not (string-empty-p (string-trim (cdr res)))))
            (let ((parts (split-string (string-trim (cdr res)) "\x1f")))
              (when (or (null best) (string> (nth 1 parts) (nth 2 best)))
                (setq best (list r (nth 0 parts) (nth 1 parts) (nth 2 parts)))))))))
    (when best (list (nth 0 best) (nth 1 best) (nth 3 best)))))

(emcp-define-tool history_restore
  "Undo changes.  With no commit, undo the most recent emcp change (later \
changes to other parts of the files are kept).  With commit, put the file (or \
everything, when path is a root or omitted) back the way it was in that snapshot."
  :destructive t
  :params ((commit :doc "Snapshot id from history_log to go back to.")
           (path :doc "ROOT/FILE, or a ROOT, to restore; default everything in the commit's root."))
  (let (root restored what)
    (if (null commit)
        (pcase-let* ((roots (if path (list (emcp-history--root-for path)) (emcp-history--roots)))
                     (`(,r ,c ,msg) (or (emcp-history--last-emcp-commit roots)
                                        (emcp-error "There is no emcp change to undo"))))
          (setq root r what (format "undid %s (%s)" (substring c 0 8) msg))
          (let ((res (emcp-history--git root "revert" "--no-commit" "--no-edit" c)))
            (unless (eq 0 (car res))
              (emcp-history--git root "revert" "--abort")
              (emcp-history--git root "reset" "--hard" "-q" "HEAD")
              (emcp-error "Later changes overlap that change, so it can't be undone on its \
own; use history_restore with a commit and path instead (%s)" (string-trim (cdr res))))))
      (setq root (if path (emcp-history--root-for path) (emcp-history--root-with-commit commit)))
      (let ((rel (if path (emcp-history--rel root path) ".")))
        (emcp-history--git-ok root "restore" (concat "--source=" commit)
                              "--staged" "--worktree" "--" rel)
        (setq what (format "restored %s to %s" (if path path (car root)) commit))))
    (setq restored (emcp-history--changed-files root))
    (let ((staged (cdr (emcp-history--git root "diff" "--cached" "--name-only"))))
      (dolist (f (split-string staged "\n" t))
        (push (expand-file-name f (cdr root)) restored)))
    (setq restored (delete-dups restored))
    (dolist (f restored)
      (emcp-touch f)
      (when-let* ((buf (find-buffer-visiting f)))
        (with-current-buffer buf
          (if (file-exists-p f) (revert-buffer t t t) (kill-buffer buf)))))
    (list :root (car root) :done what
          :files (vconcat (mapcar (lambda (f) (or (emcp-display-path f) f)) restored)))))

(provide 'emcp-history)
;;; emcp-history.el ends here
