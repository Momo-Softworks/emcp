;;; daemon-init.el --- Init file for a throwaway emcp test daemon -*- lexical-binding: t; -*-

;; emacs -Q --fg-daemon=SOCKET -L REPO -l test/daemon-init.el
;; with EMCP_TEST_ROOT naming a directory that holds Org/ and Roam/.

;;; Code:

(require 'org)
(let ((root (file-name-as-directory (getenv "EMCP_TEST_ROOT"))))
  (setq org-directory (expand-file-name "Org" root)
        org-todo-keywords '((sequence "TODO(t)" "NEXT(n)" "|" "DONE(d)"))
        org-capture-templates
        `(("t" "Todo" entry (file+headline ,(expand-file-name "Org/GTD/tasks.org" root) "Tasks")
           "* TODO %?\n  %i\n  %a"))
        emcp-roots `(("org" . ,(expand-file-name "Org" root))
                     ("roam" . ,(expand-file-name "Roam" root)))
        emcp-history-directory (expand-file-name "history" root)
        emcp-roam-background-sync nil)
  (when (locate-library "org-roam")
    (setq org-roam-directory (expand-file-name "Roam" root)
          org-roam-db-location (expand-file-name "roam.db" root))))
(require 'emcp)
(emcp-mode 1)

;;; daemon-init.el ends here
