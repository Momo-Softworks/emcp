;;; emcp on Willey-Server: drafts for the system configuration.
;;;
;;; Adds, as one list you append to your services (%emcp-services):
;;;   - the user and group emacs-mcp (uid/gid 1002, no login, no sudo),
;;;     home /var/lib/emacs-mcp
;;;   - emacs-mcp-emacs: a headless Momomacs daemon running as that user,
;;;     with emcp turned on (socket /var/lib/emacs-mcp/run/server)
;;;   - syncthing-emacs-mcp: that user's own Syncthing (GUI on 127.0.0.1:8385)
;;;   - emacs-mcp: the MCP bridge in Docker, like ont-sync (127.0.0.1:8111)
;;;
;;; Modules this needs, if your config doesn't already use them:
;;;   (use-modules (guix gexp))
;;;   (use-service-modules shepherd syncthing docker certbot)
;;;   (use-package-modules admin docker version-control)
;;;
;;; Also: the certificate below, the nginx server block in
;;; deploy/nginx-emacs.conf, the env file /docker/emacs-mcp/emacs-mcp.env
;;; (see deploy/emacs-mcp.env.example) and a DNS record for
;;; emacs.thewilley.family.

;; The emcp checkout is copied into the store at reconfigure time, as with
;; ont-sync, so the elisp the daemon loads and the bridge always match.
(define emcp-checkout
  (local-file "/home/claude/Projects/emcp" "emcp-checkout"
              #:recursive? #t
              #:select? (lambda (file stat)
                          (not (or (string-contains file "/node_modules")
                                   (string-contains file "/dist")
                                   (string-contains file "/.git"))))))

;; Momomacs branch the server installs on its first start.  Two fixes it
;; needs are on the "emcp" branch, not yet on main: main's Guix manifest
;; lists emacs-which-key, which current Guix no longer has (so the profile
;; can't be built), and settings.el calls scroll-bar-mode, which emacs-no-x
;; lacks (so init stops halfway).  Switch to "main" once that branch is merged.
(define %emcp-momomacs-branch "emcp")

(define %emcp-home "/var/lib/emacs-mcp")

;;; 1. The account.
(define %emcp-accounts
  (list (user-group (name "emacs-mcp") (id 1002) (system? #t))
        (user-account
         (name "emacs-mcp")
         (uid 1002)
         (group "emacs-mcp")
         (system? #t)
         (comment "Emacs for the Claude connector (emcp)")
         (home-directory %emcp-home)
         (create-home-directory? #t)
         (shell (file-append shadow "/sbin/nologin")))))

;;; 2. Directories.  run/ holds the Emacs socket and is bind-mounted into
;;; the bridge container, which runs as the same uid.
(define %emcp-activation
  #~(begin
      (use-modules (guix build utils))
      (let* ((pw (getpwnam "emacs-mcp"))
             (uid (passwd:uid pw))
             (gid (passwd:gid pw)))
        (for-each (lambda (spec)
                    (let ((dir (car spec)) (mode (cadr spec)) (mine? (caddr spec)))
                      (mkdir-p dir)
                      (when mine? (chown dir uid gid))
                      (chmod dir mode)))
                  '(("/var/lib/emacs-mcp" #o700 #t)
                    ("/var/lib/emacs-mcp/run" #o700 #t)
                    ("/var/lib/emacs-mcp/Documents" #o700 #t)
                    ("/docker/emacs-mcp" #o755 #f)
                    ("/docker/emacs-mcp/data" #o700 #t))))))

;;; 3. The Emacs daemon.  First start: clone Momomacs into ~/.emacs.d (the
;;; normal install).  Every start installs the server overlay
;;; ~/.config/momomacs/early.el and sets the roots and sealed paths through
;;; the environment, so the system config decides them.
;;; Packages come from Momomacs' own manifest through `guix shell', so the
;;; system config never has to track its package list.  The first start
;;; downloads that profile and takes a while; later starts reuse it.
(define emcp-emacs-launcher
  (program-file
   "emacs-mcp-start"
   (with-imported-modules '((guix build utils))
     #~(begin
         (use-modules (guix build utils))
         (let* ((home #$%emcp-home)
                (emacs.d (string-append home "/.emacs.d"))
                (overlay (string-append home "/.config/momomacs"))
                (early (string-append overlay "/early.el")))
           (unless (file-exists? (string-append emacs.d "/init.el"))
             (invoke #$(file-append git "/bin/git") "clone" "--quiet"
                     "--branch" #$%emcp-momomacs-branch
                     "https://github.com/Momo-Softworks/Momomacs.git" emacs.d))
           (mkdir-p overlay)
           (when (file-exists? early) (chmod early #o644))
           (copy-file #$(file-append emcp-checkout "/deploy/server-early.el") early)
           (chmod early #o444)
           (setenv "EMCP_DIR" #$emcp-checkout)
           (setenv "EMCP_ROOTS"
                   (string-append "org=" home "/Documents/Org"
                                  ":roam=" home "/Documents/Roam"
                                  ":config=" overlay
                                  ":emacs=" emacs.d))
           ;; Finished tasks: archived, and out of every tool's reach.
           (setenv "EMCP_SEALED" "org/GTD/archive.org:org/*.org_archive")
           (setenv "EMCP_SYNCTHING_URL" "http://127.0.0.1:8385")
           (execl "/run/current-system/profile/bin/guix" "guix" "shell"
                  "emacs-no-x" "git" "ripgrep" "nss-certs" "coreutils"
                  "-m" (string-append emacs.d "/manifest.scm")
                  "--" "emacs" (string-append "--fg-daemon=" home "/run/server")))))))

(define %emcp-emacs-service
  (shepherd-service
   (provision '(emacs-mcp-emacs))
   (requirement '(user-processes networking guix-daemon))
   (documentation "Headless Momomacs with emcp, for the Claude connector.")
   (start #~(make-forkexec-constructor
             (list #$emcp-emacs-launcher)
             #:user "emacs-mcp"
             #:group "emacs-mcp"
             #:directory #$%emcp-home
             #:environment-variables
             (list (string-append "HOME=" #$%emcp-home)
                   "USER=emacs-mcp"
                   "LANG=C.UTF-8"
                   "PATH=/run/current-system/profile/bin"
                   "SSL_CERT_DIR=/etc/ssl/certs"
                   "SSL_CERT_FILE=/etc/ssl/certs/ca-certificates.crt"
                   "GIT_SSL_CAINFO=/etc/ssl/certs/ca-certificates.crt")
             #:log-file "/var/log/emacs-mcp-emacs.log"))
   (stop #~(make-kill-destructor))
   (respawn? #t)))

;;; 4. The MCP bridge, the same way ont-sync runs.  It doesn't depend on the
;;; daemon: while Emacs is (re)starting, tools answer "Emacs isn't reachable".
(define %emcp-bridge-service
  (shepherd-service
   (provision '(emacs-mcp))
   (requirement '(user-processes dockerd))
   (documentation "MCP bridge for the emcp Emacs (claude.ai connector).")
   (start #~(make-forkexec-constructor
             (list #$(file-append docker-compose "/bin/docker-compose")
                   "--project-name" "emacs-mcp"
                   "--project-directory" #$(file-append emcp-checkout "/bridge")
                   "--file" #$(file-append emcp-checkout "/bridge/docker-compose.yml")
                   "--env-file" "/docker/emacs-mcp/emacs-mcp.env"
                   "up" "--build" "--remove-orphans")
             #:log-file "/var/log/emacs-mcp.log"))
   (stop #~(make-kill-destructor))
   (respawn? #t)))

;;; Everything, to append to your services:
;;;   (services (append %emcp-services ... your other services ...))
(define %emcp-services
  (list (simple-service 'emacs-mcp-accounts account-service-type %emcp-accounts)
        (simple-service 'emacs-mcp-directories activation-service-type %emcp-activation)
        (simple-service 'emacs-mcp-shepherd shepherd-root-service-type
                        (list %emcp-emacs-service %emcp-bridge-service))
        ;; Its own Syncthing, so its files belong to it.  The GUI can't use
        ;; 8384 (swilley's), hence the address.  Pair it once with
        ;; deploy/syncthing-pair.sh.
        (service syncthing-service-type
                 (syncthing-configuration
                  (user "emacs-mcp")
                  (group "emacs-mcp")
                  (home %emcp-home)
                  (arguments '("--gui-address=127.0.0.1:8385"))))))

;;; 5. Certificate, next to your other certificate-configurations:
;;   (certificate-configuration
;;     (domains '("emacs.thewilley.family"))
;;     (deploy-hook %nginx-deploy-hook))
