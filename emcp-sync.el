;;; emcp-sync.el --- Sync status for emcp -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Momo Softworks
;; This file is not part of GNU Emacs.  License: GPL-3.0-or-later.

;;; Commentary:

;; sync_status reports what Syncthing (when it runs as the same user) says
;; about the folders holding the roots, and lists Syncthing's conflict
;; copies (FILE.sync-conflict-DATE-TIME-DEVICE.EXT) so they can be merged.

;;; Code:

(require 'emcp)
(require 'url)
(require 'url-http)

(defvar url-http-response-status)
(defvar gnutls-verify-error)

(defcustom emcp-sync-syncthing-config (getenv "EMCP_SYNCTHING_CONFIG")
  "Syncthing's config.xml, or nil to look in the usual places.
The default comes from the EMCP_SYNCTHING_CONFIG environment variable."
  :type '(choice (const nil) file) :group 'emcp)

(defcustom emcp-sync-syncthing-url (getenv "EMCP_SYNCTHING_URL")
  "Base URL of Syncthing's GUI/API, e.g. \"http://127.0.0.1:8385\".
nil means the address in config.xml; set this when Syncthing is started
with --gui-address, which overrides the file.  The default comes from
the EMCP_SYNCTHING_URL environment variable."
  :type '(choice (const nil) string) :group 'emcp)

(defconst emcp-sync--conflict-re
  "\\.sync-conflict-\\([0-9]\\{8\\}\\)-\\([0-9]\\{6\\}\\)-\\([A-Z0-9]\\{7\\}\\)"
  "Matches the part Syncthing adds to a conflict copy's name.")

(defun emcp-sync--config-file ()
  "Find Syncthing's config.xml."
  (cl-find-if #'file-readable-p
              (delq nil
                    (list emcp-sync-syncthing-config
                          (expand-file-name "syncthing/config.xml"
                                            (or (getenv "XDG_STATE_HOME") "~/.local/state"))
                          (expand-file-name "syncthing/config.xml"
                                            (or (getenv "XDG_CONFIG_HOME") "~/.config"))
                          "~/Library/Application Support/Syncthing/config.xml"
                          (and (getenv "LOCALAPPDATA")
                               (expand-file-name "Syncthing/config.xml" (getenv "LOCALAPPDATA")))))))

(defun emcp-sync--endpoint ()
  "Return (BASE-URL . API-KEY) for the local Syncthing, or nil.
BASE-URL is unix:///SOCKET when Syncthing's GUI listens on a Unix socket,
which config.xml gives as the socket's absolute file name."
  (when-let* ((file (emcp-sync--config-file)))
    (with-temp-buffer
      (insert-file-contents file)
      (goto-char (point-min))
      (let (tls address key)
        (when (re-search-forward "<gui\\([^>]*\\)>" nil t)
          (setq tls (string-match-p "tls=\"true\"" (match-string 1)))
          (let ((end (save-excursion (re-search-forward "</gui>" nil t))))
            (save-excursion
              (when (re-search-forward "<address>\\([^<]+\\)</address>" end t)
                (setq address (match-string 1))))
            (when (re-search-forward "<apikey>\\([^<]+\\)</apikey>" end t)
              (setq key (match-string 1)))))
        (cond
         ((and emcp-sync-syncthing-url key)
          (cons (string-remove-suffix "/" emcp-sync-syncthing-url) key))
         ((and address key (string-prefix-p "/" address))
          (cons (concat "unix://" address) key))
         ((and address key (string-prefix-p "unix:///" address))
          (cons address key))
         ((and address key (not (string-prefix-p "unix" address)))
          (setq address (replace-regexp-in-string "\\`0\\.0\\.0\\.0\\|\\`\\[::\\]" "127.0.0.1" address))
          (cons (concat (if tls "https://" "http://") address) key)))))))

(defun emcp-sync--parse ()
  "Parse the JSON body after the headers of the HTTP answer in this buffer."
  (goto-char (point-min))
  (re-search-forward "\r?\n\r?\n" nil t)
  (json-parse-buffer :object-type 'alist :array-type 'list
                     :null-object nil :false-object :false))

(defun emcp-sync--get (endpoint path)
  "GET PATH from Syncthing at ENDPOINT; return parsed JSON (alists)."
  (if (string-prefix-p "unix://" (car endpoint))
      (emcp-sync--get-unix (substring (car endpoint) (length "unix://"))
                           (cdr endpoint) path)
    (emcp-sync--get-http endpoint path)))

(defun emcp-sync--get-unix (socket key path)
  "GET PATH with API KEY from Syncthing's GUI on the Unix SOCKET."
  (let* ((buf (generate-new-buffer " *emcp-syncthing*" t))
         (proc (condition-case err
                   (make-network-process :name "emcp-syncthing" :buffer buf
                                         :family 'local :service socket
                                         :coding 'binary :noquery t)
                 (file-error (kill-buffer buf)
                             (emcp-error "Syncthing didn't answer on %s: %s"
                                         socket (error-message-string err))))))
    (unwind-protect
        (let ((deadline (+ (float-time) 5)))
          (process-send-string
           proc (format "GET %s HTTP/1.0\r\nHost: localhost\r\nX-API-Key: %s\r\n\r\n"
                        path key))
          (while (and (process-live-p proc) (< (float-time) deadline))
            (accept-process-output proc 0.1))
          (with-current-buffer buf
            (goto-char (point-min))
            (unless (looking-at "HTTP/[0-9.]+ \\([0-9]+\\)")
              (emcp-error "Syncthing didn't answer"))
            (let ((status (string-to-number (match-string 1))))
              (unless (= status 200)
                (emcp-error "Syncthing answered %s for %s" status path)))
            (set-buffer-multibyte t)
            (decode-coding-region (point-min) (point-max) 'utf-8)
            (emcp-sync--parse)))
      (delete-process proc)
      (kill-buffer buf))))

(defun emcp-sync--get-http (endpoint path)
  "GET PATH from Syncthing's GUI at ENDPOINT, an HTTP(S) URL and API key."
  (let ((url-request-extra-headers `(("X-API-Key" . ,(cdr endpoint))))
        (url-request-method "GET")
        (url-show-status nil)
        (url-automatic-caching nil)
        (gnutls-verify-error nil)
        (network-security-level 'low))
    (let ((buf (url-retrieve-synchronously (concat (car endpoint) path) t t 5)))
      (unless buf (emcp-error "Syncthing didn't answer"))
      (unwind-protect
          (with-current-buffer buf
            (unless (eq url-http-response-status 200)
              (emcp-error "Syncthing answered %s for %s" url-http-response-status path))
            (emcp-sync--parse))
        (kill-buffer buf)))))

(defun emcp-sync--folder-relevant-p (path)
  "Non-nil if the Syncthing folder at PATH holds or lies in a root."
  (let ((dir (file-name-as-directory (expand-file-name path))))
    (cl-some (lambda (r) (or (string-prefix-p dir (cdr r)) (string-prefix-p (cdr r) dir)))
             (emcp-roots))))

(defun emcp-sync--syncthing ()
  "What Syncthing says about the folders that hold the roots."
  (let ((ep (emcp-sync--endpoint)))
    (if (null ep)
        (list :available :false
              :reason "No Syncthing configuration was found for this user")
      (condition-case err
          (let* ((status (emcp-sync--get ep "/rest/system/status"))
                 (my-id (alist-get 'myID status))
                 (devices (emcp-sync--get ep "/rest/config/devices"))
                 (conns (alist-get 'connections (emcp-sync--get ep "/rest/system/connections")))
                 (dev-stats (emcp-sync--get ep "/rest/stats/device"))
                 (folder-stats (emcp-sync--get ep "/rest/stats/folder"))
                 (name-of (lambda (id)
                            (or (alist-get 'name (cl-find-if (lambda (d) (equal (alist-get 'deviceID d) id))
                                                             devices))
                                (substring id 0 7))))
                 (folders (cl-remove-if-not (lambda (f) (emcp-sync--folder-relevant-p (alist-get 'path f)))
                                            (emcp-sync--get ep "/rest/config/folders"))))
            (list
             :available t
             :this_device (funcall name-of my-id)
             :devices (vconcat
                       (delq nil
                             (mapcar (lambda (d)
                                       (let ((id (alist-get 'deviceID d)))
                                         (unless (equal id my-id)
                                           (list :name (funcall name-of id)
                                                 :connected (if (eq t (alist-get 'connected (alist-get (intern id) conns)))
                                                                t :false)
                                                 :last_seen (let ((seen (alist-get 'lastSeen (alist-get (intern id) dev-stats))))
                                                              (unless (and (stringp seen) (string-match-p "\\`19[67]" seen))
                                                                seen))))))
                                     devices)))
             :folders (vconcat
                       (mapcar
                        (lambda (f)
                          (let* ((id (alist-get 'id f))
                                 (st (ignore-errors (emcp-sync--get ep (concat "/rest/db/status?folder=" (url-hexify-string id))))))
                            (emcp-compact
                             :id id
                             :label (alist-get 'label f)
                             :path (or (emcp-display-path (expand-file-name (alist-get 'path f))) (alist-get 'path f))
                             :paused (if (eq t (alist-get 'paused f)) t :false)
                             :state (alist-get 'state st)
                             :files_to_fetch (alist-get 'needFiles st)
                             :errors (alist-get 'errors st)
                             :pull_errors (alist-get 'pullErrors st)
                             :last_change (alist-get 'stateChanged st)
                             :last_scan (alist-get 'lastScan (alist-get (intern id) folder-stats))
                             :shared_with (vconcat
                                           (delq nil (mapcar (lambda (d)
                                                               (let ((did (alist-get 'deviceID d)))
                                                                 (unless (equal did my-id) (funcall name-of did))))
                                                             (alist-get 'devices f)))))))
                        folders))))
        (error (list :available :false :reason (error-message-string err)))))))

(defun emcp-sync-conflicts ()
  "Conflict copies under the roots, as plists."
  (let (out)
    (dolist (r (emcp-roots))
      (dolist (f (emcp-files-under (cdr r) emcp-sync--conflict-re))
        (let* ((name (file-name-nondirectory f))
               (orig (expand-file-name (replace-regexp-in-string emcp-sync--conflict-re "" name)
                                       (file-name-directory f))))
          (string-match emcp-sync--conflict-re name)
          (push (emcp-compact
                 :conflict (emcp-display-path f)
                 :original (emcp-display-path orig)
                 :original_exists (if (file-exists-p orig) t :false)
                 :from_device (match-string 3 name)
                 :conflict_modified (format-time-string "%FT%T%z" (file-attribute-modification-time (file-attributes f)))
                 :original_modified (and (file-exists-p orig)
                                         (format-time-string "%FT%T%z" (file-attribute-modification-time (file-attributes orig)))))
                out))))
    (vconcat (nreverse out))))

(emcp-define-tool sync_status
  "Check file sync: Syncthing's view of the folders holding the roots (state, \
devices connected, errors) and any conflict copies.  A conflict copy holds one \
device's version of a file that was changed in two places; merge it by reading \
both, writing the merged text to the original, then deleting the copy."
  :read-only t
  (list :syncthing (emcp-sync--syncthing)
        :conflicts (emcp-sync-conflicts)))

(provide 'emcp-sync)
;;; emcp-sync.el ends here
