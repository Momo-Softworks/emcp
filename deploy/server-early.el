;;; early.el --- Momomacs overlay for the emacs-mcp server -*- lexical-binding: t; -*-

;; The emacs-mcp service installs this as ~/.config/momomacs/early.el on
;; every start, so edits made there are lost.  Put machine tweaks in
;; ~/.config/momomacs/late.el, or change this file in the emcp repository.
;;
;; It runs before Momomacs loads any package (see init.el), and turns emcp
;; on right away, so the connector keeps working even if a later module
;; fails to load on this headless machine.
;;
;; The service sets, on every start:
;;   EMCP_DIR               the emcp checkout, matching the bridge
;;   EMCP_ROOTS             the roots, NAME=DIRECTORY:NAME=DIRECTORY
;;   EMCP_SEALED            paths no tool may touch, e.g. the archive
;;   EMCP_SYNCTHING_URL     and EMCP_SYNCTHING_CONFIG, for sync_status
;; emcp reads those itself, so nothing here repeats them.

;;; Code:

(when-let* ((dir (getenv "EMCP_DIR")))
  (add-to-list 'load-path dir)
  (require 'emcp)
  ;; A service from before EMCP_ROOTS: the roots Momomacs knows about.
  (unless emcp-roots
    (setq emcp-roots `(("org" . ,momo-capture-directory)
                       ("roam" . ,momo-roam-directory)
                       ("config" . ,momo-personal-dir)
                       ("emacs" . ,user-emacs-directory))))
  ;; Org's own settings (org-directory, capture targets) follow the org root.
  (when-let* ((org (emcp-root "org")))
    (setq momo-capture-directory (directory-file-name org))
    ;; org_archive files finished entries into the archive, which the
    ;; service seals.
    (setq org-archive-location
          (concat (expand-file-name "GTD/archive.org" org) "::")))
  ;; Without a roam root, Momomacs' Roam directory stays out of the way.
  (unless (emcp-root "roam")
    (setq emcp-notes-roots '("org")))
  (setq
   ;; The service manager restarts the daemon, so a restart tool is safe.
   emcp-allow-restart t
   ;; eval_elisp stays off; it would get around the roots and the seal.
   emcp-allow-eval nil)
  ;; Before EMCP_SYNCTHING_URL, Syncthing ran with this --gui-address.
  (unless emcp-sync-syncthing-url
    (setq emcp-sync-syncthing-url "http://127.0.0.1:8385"))
  (emcp-mode 1))

;; Momomacs' own module would set emcp up again; it is already running.
(setq momo-emcp-enable nil)

;;; early.el ends here
