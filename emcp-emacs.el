;;; emcp-emacs.el --- Emacs and config tools for emcp -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Momo Softworks
;; This file is not part of GNU Emacs.  License: GPL-3.0-or-later.

;;; Commentary:

;; emacs_status, emacs_reload, emacs_restart (opt-in), config_status,
;; config_pull, config_commit (for roots that are git repositories, such
;; as an Emacs configuration) and eval_elisp (opt-in).

;;; Code:

(require 'emcp)

(defcustom emcp-git-author '("emcp" . "emcp@localhost")
  "Name and email for config_commit when the repository sets neither."
  :type '(cons string string) :group 'emcp)

(defun emcp-emacs--tail (buffer-name chars)
  "The last CHARS characters of BUFFER-NAME, or nil."
  (when-let* ((buf (get-buffer buffer-name)))
    (with-current-buffer buf
      (let ((text (buffer-substring-no-properties (max (point-min) (- (point-max) chars)) (point-max))))
        (unless (string-empty-p (string-trim text)) text)))))

(emcp-define-tool emacs_status
  "Describe this Emacs: version, uptime, the roots tools can use, the paths \
sealed off from them, which tool sets are on, buffers with unsaved changes, \
and recent warnings."
  :read-only t
  :params ((messages :type boolean :default nil :doc "Include the end of *Messages*."))
  (let ((modified (cl-loop for b in (buffer-list)
                           for f = (buffer-file-name b)
                           when (and f (buffer-modified-p b) (emcp-in-roots-p f))
                           collect (emcp-display-path f))))
    (emcp-compact
     :emacs emacs-version
     :emcp emcp-version
     :org (and (featurep 'org) (bound-and-true-p org-version))
     :org_roam (if (featurep 'org-roam) t :false)
     :daemon (if (daemonp) t :false)
     :uptime (emacs-uptime)
     :roots (vconcat
             (mapcar (lambda (r)
                       (emcp-compact :name (car r) :directory (cdr r)
                                     :exists (if (file-directory-p (cdr r)) t :false)
                                     :git (if (file-exists-p (expand-file-name ".git" (cdr r))) t :false)
                                     :history (if (and (fboundp 'emcp-history--roots)
                                                       (assoc (car r) (emcp-history--roots)))
                                                  t :false)))
                     (emcp-roots)))
     :notes_roots (vconcat emcp-notes-roots)
     :sealed (and emcp-sealed-paths (vconcat emcp-sealed-paths))
     :eval_enabled (if emcp-allow-eval t :false)
     :restart_enabled (if emcp-allow-restart t :false)
     :unsaved (and modified (vconcat modified))
     :warnings (emcp-emacs--tail "*Warnings*" 3000)
     :messages (and messages (emcp-emacs--tail "*Messages*" 4000)))))

(emcp-define-tool emacs_reload
  "Load an Emacs Lisp file from a root, e.g. after editing a config file, so \
the change takes effect without restarting.  This runs the file's code."
  :destructive t
  :params ((path :required t :doc "ROOT/RELATIVE-PATH of the .el file."))
  (let ((file (emcp-resolve path t)))
    (unless (string-suffix-p ".el" file) (emcp-error "Only .el files can be loaded"))
    (load file nil t t)
    (list :loaded (emcp-display-path file))))

(emcp-define-tool emacs_restart
  "Restart this Emacs (its service manager starts it again), running the whole \
configuration from scratch.  Use after config changes that a reload can't apply."
  :destructive t
  :enabled emcp-allow-restart
  (emcp--save-buffers)
  (run-at-time 2 nil (lambda () (let ((confirm-kill-emacs nil)
                                      (kill-emacs-query-functions nil))
                                  (kill-emacs))))
  (list :restarting t :note "Emacs exits in 2 seconds; tools are unavailable until it is back up."))

;;;; Config repositories

(defun emcp-emacs--git-roots ()
  "Roots that are git repositories."
  (cl-remove-if-not (lambda (r) (file-exists-p (expand-file-name ".git" (cdr r)))) (emcp-roots)))

(defun emcp-emacs--git-root (name)
  "The git root called NAME, or an error."
  (or (assoc name (emcp-emacs--git-roots))
      (emcp-error "\"%s\" isn't a root that is a git repository; those are: %s"
                  name (mapconcat #'car (emcp-emacs--git-roots) ", "))))

(defun emcp-emacs--git (root &rest args)
  "Run git ARGS in ROOT; return (STATUS . OUTPUT)."
  (let ((default-directory (cdr root))
        (process-environment (append '("GIT_TERMINAL_PROMPT=0" "GIT_ASKPASS=true" "SSH_ASKPASS=true"
                                       "GIT_SSH_COMMAND=ssh -o BatchMode=yes" "LC_ALL=C")
                                     process-environment)))
    (with-temp-buffer
      (let ((status (apply #'process-file "git" nil t nil "-c" "core.quotepath=false" args)))
        (cons status (string-trim (buffer-string)))))))

(defun emcp-emacs--git-ok (root &rest args)
  "Run git ARGS in ROOT and return the output, or signal an error."
  (let ((res (apply #'emcp-emacs--git root args)))
    (unless (eq 0 (car res))
      (emcp-error "git %s failed: %s" (car args) (cdr res)))
    (cdr res)))

(defun emcp-emacs--redact (url)
  "URL without any credentials."
  (replace-regexp-in-string "//[^/@]+@" "//" url))

(emcp-define-tool config_status
  "Git status of the roots that are repositories (such as the Emacs \
configuration): branch, ahead/behind, uncommitted changes and the last commit."
  :read-only t
  (vconcat
   (mapcar (lambda (r)
             (let ((remote (emcp-emacs--git r "remote" "get-url" "origin")))
               (emcp-compact
                :root (car r)
                :status (cdr (emcp-emacs--git r "status" "--short" "--branch"))
                :last_commit (cdr (emcp-emacs--git r "log" "-1" "--format=%h %cI %an: %s"))
                :remote (and (eq 0 (car remote)) (emcp-emacs--redact (cdr remote))))))
           (emcp-emacs--git-roots))))

(emcp-define-tool config_pull
  "Fast-forward a repository root to its upstream (git pull --ff-only)."
  :params ((root :required t :doc "Name of the root, e.g. \"emacs\"."))
  (let ((r (emcp-emacs--git-root root)))
    (list :root root :output (emcp-emacs--git-ok r "pull" "--ff-only"))))

(emcp-define-tool config_commit
  "Commit all changes in a repository root, and optionally push them.  Pushing \
only works where this Emacs has credentials for the remote."
  :params ((root :required t :doc "Name of the root, e.g. \"config\".")
           (message :required t :doc "Commit message.")
           (push :type boolean :default nil))
  (let* ((r (emcp-emacs--git-root root))
         (who (unless (eq 0 (car (emcp-emacs--git r "config" "user.email")))
                (list "-c" (concat "user.name=" (car emcp-git-author))
                      "-c" (concat "user.email=" (cdr emcp-git-author))))))
    (emcp-emacs--git-ok r "add" "-A")
    (if (eq 0 (car (emcp-emacs--git r "diff" "--cached" "--quiet")))
        (list :root root :committed :false :note "Nothing to commit")
      (apply #'emcp-emacs--git-ok r (append who (list "commit" "-q" "-m" message)))
      (append (list :root root :committed t
                    :commit (cdr (emcp-emacs--git r "log" "-1" "--format=%h %s")))
              (when push
                (let ((res (emcp-emacs--git r "push")))
                  (if (eq 0 (car res))
                      (list :pushed t :output (cdr res))
                    (list :pushed :false :error (cdr res)))))))))

;;;; Eval

(emcp-define-tool eval_elisp
  "Evaluate Emacs Lisp and return the value of the last form.  Anything is \
possible here; prefer the other tools when one fits."
  :destructive t
  :enabled emcp-allow-eval
  :params ((code :required t :doc "One or more forms."))
  (let ((pos 0) value)
    (condition-case nil
        (while t
          (let ((r (read-from-string code pos)))
            (setq pos (cdr r)
                  value (eval (car r) t))))
      (end-of-file nil))
    (let ((printed (let ((print-length 200) (print-level 20)) (prin1-to-string value))))
      (list :value (if (> (length printed) 20000)
                       (concat (substring printed 0 20000) " ...[truncated]")
                     printed)))))

(provide 'emcp-emacs)
;;; emcp-emacs.el ends here
