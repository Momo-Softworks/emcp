;;; early.el --- Momomacs overlay for the emacs-mcp server -*- lexical-binding: t; -*-

;; The emacs-mcp service copies this to ~/.config/momomacs/early.el on its
;; first start and never overwrites it afterwards, so edit it freely.
;;
;; It runs before Momomacs loads any package (see init.el), and turns emcp
;; on right away, so the connector keeps working even if a later module
;; fails to load on this headless machine.

;;; Code:

;; emcp comes from the deployed checkout, so it always matches the bridge.
;; The service sets EMCP_DIR to that checkout on every start.
(when-let* ((dir (getenv "EMCP_DIR")))
  (add-to-list 'load-path dir)
  (setq emcp-roots `(("org" . ,momo-capture-directory)
                     ("roam" . ,momo-roam-directory)
                     ("config" . ,momo-personal-dir)
                     ("emacs" . ,user-emacs-directory))
        ;; The service manager restarts the daemon, so a restart tool is safe.
        emcp-allow-restart t
        ;; This user's Syncthing runs with --gui-address=127.0.0.1:8385.
        emcp-sync-syncthing-url "http://127.0.0.1:8385"
        ;; eval_elisp stays off; flip this only if you want raw elisp access.
        emcp-allow-eval nil)
  (require 'emcp)
  (emcp-mode 1))

;; Momomacs' own module would set emcp up again; it is already running.
(setq momo-emcp-enable nil)

;;; early.el ends here
