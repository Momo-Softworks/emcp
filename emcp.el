;;; emcp.el --- Let MCP clients such as Claude work in Emacs through structured tools -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Momo Softworks

;; Author: Samuel Willey
;; Version: 0.1.0
;; Package-Requires: ((emacs "30.1"))
;; Keywords: tools, outlines, convenience
;; URL: https://github.com/chubbymomo/emcp.el

;; This file is not part of GNU Emacs.

;; This program is free software: you can redistribute it and/or modify
;; it under the terms of the GNU General Public License as published by
;; the Free Software Foundation, either version 3 of the License, or
;; (at your option) any later version.

;;; Commentary:

;; emcp lets an MCP client (Claude, for example) work in a running Emacs
;; through a fixed set of tools: Org TODOs and agenda, org-roam notes,
;; files, an undo history and sync status.  Tools are plain elisp,
;; registered with `emcp-define-tool', so any package or personal config
;; can add more.
;;
;; Emacs does not speak MCP itself.  A small bridge (bridge/ in this
;; repository) connects to the Emacs server socket, asks for the tool
;; list and forwards calls.  Every call goes through `emcp-dispatch',
;; which takes the tool name and base64-encoded JSON arguments and
;; returns base64-encoded JSON, so arguments are never spliced into code.
;;
;; Tools only touch files under `emcp-roots'.  Calls never prompt: any
;; attempt to ask a question signals an error instead, and every call
;; has a timeout, so a client can't leave Emacs waiting for input.
;;
;; Quick start:
;;
;;   (use-package emcp
;;     :custom (emcp-roots '(("org" . "~/Documents/Org")))
;;     :config (emcp-mode 1))
;;
;; then run the bridge against the server socket (see README.md).

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'server)

(defconst emcp-version "0.1.0")

(defgroup emcp nil
  "Structured tools for MCP clients."
  :group 'tools
  :prefix "emcp-")

(defun emcp--env-list (variable)
  "Split environment VARIABLE at `path-separator' into its non-empty parts."
  (when-let* ((value (getenv variable)))
    (split-string value (regexp-quote path-separator) t "[ \t\n]+")))

(defun emcp--env-roots ()
  "Roots from EMCP_ROOTS, written NAME=DIRECTORY:NAME=DIRECTORY."
  (cl-loop for entry in (emcp--env-list "EMCP_ROOTS")
           for eq = (string-search "=" entry)
           when (and eq (> eq 0) (< (1+ eq) (length entry)))
           collect (cons (substring entry 0 eq) (substring entry (1+ eq)))))

(defcustom emcp-roots (emcp--env-roots)
  "Directories the tools may read and write, as an alist (NAME . DIRECTORY).
Tools address files as NAME/RELATIVE-PATH, for example
\"org/GTD/tasks.org\".  Nothing outside these directories can be
touched through emcp.  When nil, `org-directory' is used as \"org\".

The default comes from the EMCP_ROOTS environment variable, written
NAME=DIRECTORY:NAME=DIRECTORY, so a service manager can set the roots
without touching any Lisp."
  :type '(alist :key-type (string :tag "Name") :value-type (directory :tag "Directory")))

(defcustom emcp-sealed-paths (emcp--env-list "EMCP_SEALED")
  "Files and directories in the roots that the tools must not touch.
Each is ROOT/RELATIVE-PATH and may contain wildcards (* matches across
directories), e.g. \"org/GTD/archive.org\" or \"org/*.org_archive\".  A
sealed path is left out of every listing, search, agenda and history
diff, and naming it is an error, so its contents never reach a client
by accident.  Only `read_sealed' and `restore_sealed_entry' open it,
and they say they are for when the owner asks.  Syncthing's conflict
and version copies of a sealed file are sealed too.  Archiving into a
sealed file (`org_archive') still works.

The default comes from the EMCP_SEALED environment variable, the paths
separated by colons."
  :type '(repeat string))

(defvar emcp--allow-sealed nil
  "Non-nil while a tool made for sealed paths runs; lifts the seal.")

(defcustom emcp-notes-roots '("org" "roam")
  "Names of the roots that hold notes; Org searches and listings cover these."
  :type '(repeat string))

(defcustom emcp-call-timeout 30
  "Seconds a single tool call may take before it is abandoned."
  :type 'integer)

(defcustom emcp-allow-eval nil
  "Non-nil enables the `eval_elisp' tool, which runs arbitrary code.
Only turn this on for an Emacs that runs as an account with nothing
else to protect."
  :type 'boolean)

(defcustom emcp-allow-restart nil
  "Non-nil enables the `emacs_restart' tool.
Meant for a daemon run by a service manager that starts it again."
  :type 'boolean)

(defcustom emcp-ignored-directories
  '(".git" ".stfolder" ".stversions" "elpaca" "eln-cache" "node_modules"
    "auto-save-list" "auto-saves" "backups" "tree-sitter" ".cache")
  "Directory names that file listings and searches skip."
  :type '(repeat string))

(defcustom emcp-instructions
  "This is a live Emacs.  Files are addressed as ROOT/RELATIVE-PATH (see \
`emacs_status' for the roots).  Edits are saved immediately and, where the \
roots are synced, reach the owner's other devices within seconds.  Prefer the \
org_* tools for TODOs and headings: they keep Org's own bookkeeping \
(repeaters, logging, tags).  Every change is snapshotted; `history_log' and \
`history_restore' undo mistakes.  `sync_status' lists sync conflicts to merge."
  "Instructions sent to MCP clients when they connect."
  :type 'string)

(define-error 'emcp-error "emcp")

(defun emcp-error (format-string &rest args)
  "Signal a tool error built from FORMAT-STRING and ARGS.
The message is returned to the client as is (plain `format', so
quotes stay ASCII)."
  (signal 'emcp-error (list (apply #'format format-string args))))

;;;; Roots and paths

(defun emcp-roots ()
  "Return the effective roots as an alist (NAME . ABSOLUTE-DIRECTORY)."
  (let ((roots (or emcp-roots
                   (and (boundp 'org-directory) org-directory
                        `(("org" . ,org-directory))))))
    (cl-loop for (name . dir) in roots
             when dir
             collect (cons name (file-name-as-directory (expand-file-name dir))))))

(defun emcp-root (name)
  "Return the directory of root NAME, or nil."
  (alist-get name (emcp-roots) nil nil #'equal))

(defun emcp--existing-ancestor (file)
  "Return FILE or its nearest ancestor that exists."
  (let ((f (directory-file-name file)))
    (while (and f (not (file-exists-p f)))
      (let ((parent (directory-file-name (file-name-directory f))))
        (setq f (unless (equal parent f) parent))))
    f))

(defun emcp--inside-p (file dir)
  "Non-nil if FILE (resolving symlinks) is DIR or inside it."
  (let ((real (file-truename (emcp--existing-ancestor file)))
        (root (file-name-as-directory (file-truename dir))))
    (or (string-prefix-p root (file-name-as-directory real))
        (equal (file-name-as-directory real) root))))

(defun emcp-resolve (path &optional must-exist)
  "Turn PATH, written ROOT or ROOT/RELATIVE, into an absolute file name.
Signal an error if PATH names an unknown root, tries to leave its root
\(through \"..\", an absolute name or a symlink) or, with MUST-EXIST,
does not exist."
  (unless (and (stringp path) (not (string-empty-p (string-trim path))))
    (emcp-error "A path is required, written ROOT/RELATIVE-PATH"))
  (let* ((clean (string-trim (replace-regexp-in-string "\\\\" "/" path) "/+" "/+"))
         (slash (string-search "/" clean))
         (name (if slash (substring clean 0 slash) clean))
         (rel (if slash (substring clean (1+ slash)) ""))
         (root (emcp-root name)))
    (unless root
      (emcp-error "Unknown root \"%s\" in \"%s\". Paths start with one of: %s"
                  name path (mapconcat #'car (emcp-roots) ", ")))
    (when (or (file-name-absolute-p rel)
              (string-match-p "\\`~" rel)
              (member ".." (split-string rel "/" t)))
      (emcp-error "\"%s\" leaves its root; use ROOT/RELATIVE-PATH without \"..\"" path))
    (let ((abs (if (string-empty-p rel)
                   (directory-file-name root)
                 (expand-file-name rel root))))
      (unless (emcp--inside-p abs root)
        (emcp-error "\"%s\" resolves outside its root (a symlink?)" path))
      (when (emcp--state-file-p abs)
        (emcp-error "\"%s\" is emcp's own state (backups, auto-saves, locks), \
which tools don't serve; history_log and history_diff show past versions" path))
      (when (and (not emcp--allow-sealed) (emcp-sealed-p abs))
        (emcp-error "\"%s\" is sealed: the owner keeps it out of reach of every \
tool.  Leave it alone unless the owner asks, in this conversation, to look \
in it" path))
      (when (and must-exist (not (file-exists-p abs)))
        (emcp-error "No such file: %s" path))
      abs)))

(defun emcp-display-path (file)
  "Return FILE written as ROOT/RELATIVE, or nil when it is in no root.
The deepest matching root wins."
  (when file
    (let* ((abs (expand-file-name file))
           best best-len)
      (dolist (root (emcp-roots))
        (let ((dir (cdr root)))
          (when (and (or (string-prefix-p dir abs)
                         (equal (file-name-as-directory abs) dir))
                     (or (null best-len) (> (length dir) best-len)))
            (setq best root best-len (length dir)))))
      (when best
        (if (equal (file-name-as-directory abs) (cdr best))
            (car best)
          (concat (car best) "/" (string-remove-prefix (cdr best) abs)))))))

(defun emcp-in-roots-p (file)
  "Non-nil if FILE lies inside one of the roots."
  (and file (emcp-display-path file) t))

(defun emcp-ignored-p (file)
  "Non-nil if FILE sits in a directory listed in `emcp-ignored-directories'."
  (cl-some (lambda (part) (member part emcp-ignored-directories))
           (split-string (file-name-directory (expand-file-name file)) "/" t)))

;;;; Sealed paths

(defun emcp--state-file-p (file)
  "Non-nil if FILE is in emcp's own state directory.
That directory holds the backup, auto-save and lock files of root
files (see `emcp--install-hygiene'), so serving it would hand out
copies of everything, sealed files included."
  (let ((state (file-name-as-directory
                (expand-file-name (locate-user-emacs-file "emcp/")))))
    (or (string-prefix-p state (file-name-as-directory (expand-file-name file)))
        (string-prefix-p (file-name-as-directory (file-truename state))
                         (file-name-as-directory (file-truename file))))))

(defun emcp--original-name (path)
  "PATH with the marks of Syncthing's copies removed.
A conflict copy \"a.sync-conflict-20260101-120000-ABCDEFG.org\" and a
version \".stversions/a~20260101-120000.org\" both become \"a.org\"."
  (let ((case-fold-search nil))
    (thread-last
      path
      (replace-regexp-in-string "\\(\\`\\|/\\)\\.stversions/" "\\1")
      (replace-regexp-in-string
       "\\.sync-conflict-[0-9]\\{8\\}-[0-9]\\{6\\}-[A-Z0-9]\\{7\\}" "")
      (replace-regexp-in-string "~[0-9]\\{8\\}-[0-9]\\{6\\}" ""))))

(defun emcp--sealed-match-p (path pattern)
  "Non-nil if PATH (ROOT/RELATIVE) is PATTERN or lies under it."
  (let ((case-fold-search nil)
        (re (string-remove-suffix "\\'" (wildcard-to-regexp
                                         (string-trim pattern "/+" "/+")))))
    (string-match-p (concat re "\\(?:/.*\\)?\\'") path)))

(defun emcp-sealed-p (file)
  "Non-nil if FILE is covered by `emcp-sealed-paths'.
FILE is checked as written and with symlinks resolved, and so are the
names of Syncthing's copies of it."
  (when emcp-sealed-paths
    (let ((names (delete-dups
                  (delq nil (list (emcp-display-path (expand-file-name file))
                                  (emcp-display-path (file-truename file)))))))
      (cl-some (lambda (name)
                 (let ((orig (emcp--original-name name)))
                   (cl-some (lambda (pattern)
                              (or (emcp--sealed-match-p name pattern)
                                  (emcp--sealed-match-p orig pattern)))
                            emcp-sealed-paths)))
               names))))

(defun emcp-hidden-p (file)
  "Non-nil if listings and searches must leave FILE out.
Keeps the match data, so callers can test files while parsing."
  (save-match-data
    (or (emcp--state-file-p file)
        (and (not emcp--allow-sealed) (emcp-sealed-p file)))))

(defun emcp-files-under (dir regexp)
  "Return files under DIR whose names match REGEXP.
Ignored directories and hidden files (see `emcp-hidden-p') are left out."
  (when (file-directory-p dir)
    (cl-remove-if
     #'emcp-hidden-p
     (directory-files-recursively
      dir regexp nil
      (lambda (sub) (not (or (member (file-name-nondirectory sub) emcp-ignored-directories)
                             (emcp-hidden-p sub))))))))

(defun emcp-compact (&rest plist)
  "Return PLIST without the pairs whose value is nil."
  (let (out)
    (while plist
      (when (cadr plist)
        (push (car plist) out)
        (push (cadr plist) out))
      (setq plist (cddr plist)))
    (nreverse out)))

;;;; Buffers

(defvar emcp--touched nil
  "Files written during the current call, as absolute names.")

(defun emcp-touch (file)
  "Record that the current call changed FILE."
  (cl-pushnew (expand-file-name file) emcp--touched :test #'equal))

(defun emcp-buffer (file)
  "Return a live buffer visiting FILE, reverting it first if it changed on disk."
  (let ((buf (find-buffer-visiting file)))
    (when (and buf (buffer-live-p buf))
      (with-current-buffer buf
        (unless (verify-visited-file-modtime buf)
          (if (buffer-modified-p)
              (emcp-error "%s has unsaved changes in Emacs and also changed on disk; \
save or revert it in Emacs first" (emcp-display-path file))
            (revert-buffer t t t)))))
    (or (and buf (buffer-live-p buf) buf)
        (let ((enable-local-variables :safe)
              (enable-dir-local-variables nil))
          (find-file-noselect file)))))

(defmacro emcp-with-file (file &rest body)
  "Run BODY in a buffer visiting FILE (an absolute name)."
  (declare (indent 1) (debug t))
  `(with-current-buffer (emcp-buffer ,file)
     (save-excursion
       (save-restriction
         (widen)
         ,@body))))

(defun emcp--refresh-buffers ()
  "Revert unmodified root buffers whose files changed or disappeared."
  (dolist (buf (buffer-list))
    (let ((file (buffer-file-name buf)))
      (when (and file (emcp-in-roots-p file) (not (buffer-modified-p buf)))
        (cond ((not (file-exists-p file)) (kill-buffer buf))
              ((not (verify-visited-file-modtime buf))
               (with-current-buffer buf (revert-buffer t t t))))))))

(defun emcp--save-buffers ()
  "Save every modified buffer visiting a file in a root."
  (dolist (buf (buffer-list))
    (let ((file (buffer-file-name buf)))
      (when (and file (buffer-modified-p buf) (emcp-in-roots-p file))
        (with-current-buffer buf
          (let ((before-save-hook (remq 'time-stamp before-save-hook)))
            (save-buffer)))
        (emcp-touch file)))))

;;;; Never prompt

(defun emcp--refuse (&rest args)
  "Stand-in for prompting functions; signal an error mentioning ARGS."
  (emcp-error "Emacs tried to ask a question (%s); tools can't answer prompts"
              (string-trim (format "%s" (or (car args) "")))))

(defmacro emcp--without-prompts (&rest body)
  "Run BODY with every prompting function replaced by an error."
  `(let ((use-dialog-box nil)
         (use-short-answers t)
         (enable-recursive-minibuffers nil)
         (large-file-warning-threshold nil)
         (find-file-suppress-same-file-warnings t)
         (revert-without-query '("."))
         (kill-buffer-query-functions nil)
         (inhibit-message t))
     (cl-letf (((symbol-function 'yes-or-no-p) #'emcp--refuse)
               ((symbol-function 'y-or-n-p) #'emcp--refuse)
               ((symbol-function 'map-y-or-n-p) #'emcp--refuse)
               ((symbol-function 'read-string) #'emcp--refuse)
               ((symbol-function 'read-from-minibuffer) #'emcp--refuse)
               ((symbol-function 'read-no-blanks-input) #'emcp--refuse)
               ((symbol-function 'completing-read) #'emcp--refuse)
               ((symbol-function 'completing-read-multiple) #'emcp--refuse)
               ((symbol-function 'read-file-name) #'emcp--refuse)
               ((symbol-function 'read-directory-name) #'emcp--refuse)
               ((symbol-function 'read-buffer) #'emcp--refuse)
               ((symbol-function 'read-number) #'emcp--refuse)
               ((symbol-function 'read-passwd) #'emcp--refuse)
               ((symbol-function 'read-char-choice) #'emcp--refuse)
               ((symbol-function 'read-multiple-choice) #'emcp--refuse)
               ((symbol-function 'read-answer) #'emcp--refuse)
               ((symbol-function 'ask-user-about-supersession-threat)
                (lambda (file)
                  (emcp-error "%s changed on disk while Emacs had it modified"
                              (or (emcp-display-path file) file))))
               ((symbol-function 'ask-user-about-lock) (lambda (_file _who) t)))
       ,@body)))

;;;; Tool registry

(defvar emcp--tools (make-hash-table :test #'equal)
  "Registered tools: name -> plist (:description :schema :function ...).")

(defvar emcp-before-write-functions nil
  "Functions called with the tool name before a tool that writes runs.")

(defvar emcp-after-write-functions nil
  "Functions called with the tool name and the touched files after it ran.")

(defun emcp--json-key (symbol)
  "Return the JSON property name for parameter SYMBOL: kebab-case to snake_case."
  (replace-regexp-in-string "-" "_" (symbol-name symbol)))

(defun emcp--type-schema (type)
  "Return a JSON schema plist for the parameter TYPE spec."
  (pcase type
    ('string '(:type "string"))
    ('integer '(:type "integer"))
    ('number '(:type "number"))
    ('boolean '(:type "boolean"))
    ('object '(:type "object"))
    ('any '())
    (`(array ,item) `(:type "array" :items ,(emcp--type-schema item)))
    (`(or . ,types) `(:anyOf ,(apply #'vector (mapcar #'emcp--type-schema types))))
    (_ (error "emcp: unknown parameter type %S" type))))

(defun emcp--params-schema (params)
  "Build an input JSON schema plist from the PARAMS spec of `emcp-define-tool'."
  (let (props required)
    (dolist (p params)
      (let* ((name (emcp--json-key (car p)))
             (plist (cdr p))
             (schema (append (emcp--type-schema (or (plist-get plist :type) 'string))
                             (when-let* ((doc (plist-get plist :doc))) (list :description doc))
                             (when-let* ((enum (plist-get plist :enum))) (list :enum (apply #'vector enum)))
                             (when (plist-member plist :default)
                               (list :default (plist-get plist :default))))))
        (push (intern (concat ":" name)) props)
        (push schema props)
        (when (plist-get plist :required) (push name required))))
    `(:type "object"
      :properties ,(if props (nreverse props) (make-hash-table))
      ,@(when required (list :required (apply #'vector (nreverse required)))))))

(defun emcp--check-type (name value type)
  "Signal an error unless VALUE fits TYPE; NAME labels the parameter."
  (let ((ok (pcase type
              ('string (stringp value))
              ('integer (integerp value))
              ('number (numberp value))
              ('boolean (memq value '(t nil)))
              ('object (listp value))
              ('any t)
              (`(array ,item) (and (listp value)
                                   (cl-every (lambda (v) (condition-case nil
                                                             (progn (emcp--check-type name v item) t)
                                                           (emcp-error nil)))
                                             value)))
              (`(or . ,types) (cl-some (lambda (ty) (condition-case nil
                                                        (progn (emcp--check-type name value ty) t)
                                                      (emcp-error nil)))
                                       types))
              (_ t))))
    (unless ok
      (emcp-error "Parameter %s should be %s" name
                  (pcase type (`(array ,i) (format "an array of %s" i)) (_ type))))))

(defun emcp--bind-args (params args)
  "Return the values for PARAMS taken from the parsed JSON ARGS alist."
  (mapcar
   (lambda (p)
     (let* ((key (intern (emcp--json-key (car p))))
            (plist (cdr p))
            (cell (assq key args))
            (value (if (and cell (not (eq (cdr cell) :null)))
                       (cdr cell)
                     (plist-get plist :default))))
       (when (and (plist-get plist :required) (or (null value) (equal value "")))
         (emcp-error "Missing required parameter %s" key))
       (when (and value (not (eq value :false)))
         (emcp--check-type key value (or (plist-get plist :type) 'string)))
       (when-let* ((enum (plist-get plist :enum)))
         (when (and value (not (member value enum)))
           (emcp-error "%s must be one of: %s" key (mapconcat #'identity enum ", "))))
       (if (eq value :false) nil value)))
   params))

(defmacro emcp-define-tool (name docstring &rest spec)
  "Define the MCP tool NAME (a symbol, used as the tool's name as written).
DOCSTRING is what the client sees; it may also be a form evaluated
each time the tool list is requested.  SPEC starts with keyword
options and ends with the body:

  :params ((VAR :type TYPE :doc DOC :required BOOL :default VAL :enum LIST) ...)
      TYPE is string, integer, number, boolean, object, any,
      (array TYPE) or (or TYPE...).  VAR is bound in the body; its JSON
      name is VAR with dashes turned into underscores.  An element
      (:include SYMBOL) splices in the parameter list held by SYMBOL,
      which must be defined at compile time (`eval-and-compile').
  :read-only BOOL     the tool changes nothing.
  :destructive BOOL   the tool can delete or overwrite (clients may ask first).
  :enabled FORM       evaluated on every listing and call; nil hides the tool.
  :title STRING       a short human-readable name.

The body's value is the result, converted to JSON by `emcp--normalize':
plists are objects, other lists and vectors are arrays, nil is null."
  (declare (indent defun) (doc-string 2))
  (let (params read-only destructive (enabled t) title)
    (while (keywordp (car spec))
      (pcase (pop spec)
        (:params (setq params (pop spec)))
        (:read-only (setq read-only (pop spec)))
        (:destructive (setq destructive (pop spec)))
        (:enabled (setq enabled (pop spec)))
        (:title (setq title (pop spec)))
        (k (error "emcp-define-tool: unknown option %s" k))))
    (setq params (mapcan (lambda (p)
                           (if (eq (car p) :include)
                               (copy-tree (symbol-value (cadr p)))
                             (list p)))
                         params))
    (let ((vars (mapcar #'car params)))
      `(emcp--register
        ,(symbol-name name)
        (list :description ,(if (stringp docstring) docstring `(lambda () ,docstring))
              :title ,title
              :params ',params
              :read-only ,read-only
              :destructive ,destructive
              :enabled (lambda () ,enabled)
              :function (lambda (args)
                          (cl-destructuring-bind ,vars (emcp--bind-args ',params args)
                            (ignore ,@vars)
                            ,@spec)))))))

(defun emcp--register (name plist)
  "Register tool NAME described by PLIST."
  (puthash name plist emcp--tools)
  name)

(defun emcp-tool-function (name)
  "Return the function behind tool NAME, which takes the parsed JSON args.
For tools that reuse another tool's work, such as the sealed ones."
  (or (plist-get (gethash name emcp--tools) :function)
      (error "emcp: no tool %s" name)))

(defun emcp-remove-tool (name)
  "Unregister the tool called NAME (a string)."
  (remhash name emcp--tools))

(defun emcp--tool-enabled-p (plist)
  "Non-nil if the tool described by PLIST is currently on."
  (condition-case nil (funcall (plist-get plist :enabled)) (error nil)))

(defun emcp--tool-list ()
  "Return the enabled tools in MCP's tools/list shape."
  (let (tools)
    (maphash
     (lambda (name plist)
       (when (emcp--tool-enabled-p plist)
         (let ((desc (plist-get plist :description)))
           (push `(:name ,name
                   ,@(when (plist-get plist :title) (list :title (plist-get plist :title)))
                   :description ,(if (functionp desc) (funcall desc) desc)
                   :inputSchema ,(emcp--params-schema (plist-get plist :params))
                   :annotations (:readOnlyHint ,(if (plist-get plist :read-only) t :false)
                                 :destructiveHint ,(if (plist-get plist :destructive) t :false)
                                 :openWorldHint :false))
                 tools))))
     emcp--tools)
    (sort tools (lambda (a b) (string< (plist-get a :name) (plist-get b :name))))))

;;;; JSON

(defun emcp--plist-p (v)
  "Non-nil if V looks like a plist with keyword keys."
  (and (consp v) (keywordp (car v)) (not (memq (car v) '(:null :false)))
       (proper-list-p v) (cl-evenp (length v))))

(defun emcp--normalize (v)
  "Convert V into something `json-serialize' encodes the way tools mean it.
Plists become objects, other lists and vectors arrays, nil null,
symbols strings, and strings lose their text properties."
  (cond ((null v) :null)
        ((memq v '(t :null :false)) v)
        ((stringp v) (substring-no-properties v))
        ((numberp v) v)
        ((keywordp v) (substring (symbol-name v) 1))
        ((symbolp v) (symbol-name v))
        ((emcp--plist-p v)
         (let (out)
           (while v
             (push (car v) out)
             (push (emcp--normalize (cadr v)) out)
             (setq v (cddr v)))
           (nreverse out)))
        ((hash-table-p v) v)
        ((markerp v) (marker-position v))
        ((or (consp v) (vectorp v))
         (if (and (consp v) (not (proper-list-p v)))
             (vector (emcp--normalize (car v)) (emcp--normalize (cdr v)))
           (vconcat (mapcar #'emcp--normalize v))))
        (t (format "%S" v))))

(defun emcp--encode (value)
  "Encode VALUE as base64 of its UTF-8 JSON."
  (let ((json (json-serialize (emcp--normalize value))))
    (base64-encode-string
     (if (multibyte-string-p json) (encode-coding-string json 'utf-8) json)
     t)))

(defun emcp--decode (b64)
  "Decode base64 JSON B64 into an alist (empty input gives nil)."
  (if (or (null b64) (string-empty-p b64))
      nil
    (let ((json (decode-coding-string (base64-decode-string b64) 'utf-8)))
      (if (string-empty-p (string-trim json))
          nil
        (json-parse-string json :object-type 'alist :array-type 'list
                           :null-object :null :false-object :false)))))

;;;; Dispatch

(defun emcp--server-info ()
  "Describe this Emacs for the bridge."
  (list :name "emacs"
        :version emcp-version
        :emacs emacs-version
        :instructions emcp-instructions
        :roots (vconcat (mapcar (lambda (r) (list :name (car r) :directory (cdr r)))
                                (emcp-roots)))))

(defun emcp--run-tool (name args)
  "Run tool NAME with parsed ARGS and return its result."
  (let ((plist (gethash name emcp--tools)))
    (unless (and plist (emcp--tool-enabled-p plist))
      (emcp-error "Unknown tool %s" name))
    (let ((writes (not (plist-get plist :read-only)))
          (emcp--touched nil))
      (emcp--refresh-buffers)
      (when writes (run-hook-with-args 'emcp-before-write-functions name))
      (prog1 (funcall (plist-get plist :function) args)
        (emcp--save-buffers)
        (when (and writes emcp--touched)
          (run-hook-with-args 'emcp-after-write-functions name (reverse emcp--touched)))))))

(defun emcp-call (name args)
  "Call tool NAME with ARGS (an alist) the way the bridge does.
Return a plist (:ok t :result R) or (:ok :false :error MESSAGE)."
  (condition-case err
      (emcp--without-prompts
       (with-timeout (emcp-call-timeout
                      (emcp-error "Timed out after %d seconds" emcp-call-timeout))
         (list :ok t
               :result (pcase name
                         ("tools/list" (emcp--tool-list))
                         ("server/info" (emcp--server-info))
                         (_ (emcp--run-tool name args))))))
    (emcp-error (list :ok :false :error (cadr err)))
    (quit (list :ok :false :error "Interrupted"))
    (error (list :ok :false :error (error-message-string err)))))

;;;###autoload
(defun emcp-dispatch (name b64-args)
  "Entry point for the bridge: run tool NAME with base64 JSON B64-ARGS.
Return the result as base64 JSON.  Never signals."
  (condition-case err
      (emcp--encode (emcp-call name (emcp--decode b64-args)))
    (error (emcp--encode (list :ok :false :error (error-message-string err))))))

;;;; Sync hygiene and the minor mode

(defun emcp--root-regexps ()
  "Return a regexp matching any file under the roots."
  (when-let* ((roots (emcp-roots)))
    (concat "\\`" (regexp-opt (mapcar #'cdr roots)))))

(defvar emcp--hygiene-entries nil
  "The entries `emcp-mode' added, so turning it off removes them.")

(defun emcp--state-dir (sub)
  "Return SUB inside emcp's own state directory, creating it."
  (let ((dir (file-name-as-directory
              (expand-file-name sub (locate-user-emacs-file "emcp/")))))
    (make-directory dir t)
    dir))

(defun emcp--install-hygiene ()
  "Keep lock, backup and auto-save files out of the roots."
  (emcp--remove-hygiene)
  (when-let* ((re (emcp--root-regexps)))
    (let ((backup (cons re (emcp--state-dir "backups")))
          (autosave (list (concat re ".*?\\([^/]*\\)\\'")
                          (concat (emcp--state-dir "auto-saves") "\\1") t))
          (lock (list (concat re ".*?\\([^/]*\\)\\'")
                      (concat (emcp--state-dir "locks") "\\1") t)))
      (push backup backup-directory-alist)
      (push autosave auto-save-file-name-transforms)
      (push lock lock-file-name-transforms)
      (setq emcp--hygiene-entries (list backup autosave lock)))))

(defun emcp--remove-hygiene ()
  "Undo `emcp--install-hygiene'."
  (pcase-let ((`(,backup ,autosave ,lock) emcp--hygiene-entries))
    (setq backup-directory-alist (delete backup backup-directory-alist)
          auto-save-file-name-transforms (delete autosave auto-save-file-name-transforms)
          lock-file-name-transforms (delete lock lock-file-name-transforms)))
  (setq emcp--hygiene-entries nil))

(defun emcp--find-file-hook ()
  "Follow changes on disk in buffers visiting root files."
  (when (and buffer-file-name (emcp-in-roots-p buffer-file-name))
    (auto-revert-mode 1)))

;;;###autoload
(define-minor-mode emcp-mode
  "Serve emcp tools from this Emacs.
Starts the Emacs server if needed, keeps lock, backup and auto-save
files out of `emcp-roots' (they would otherwise be synced), and
reverts root buffers when their files change on disk."
  :global t
  :group 'emcp
  (if emcp-mode
      (progn
        (condition-case err
            (unless (or (daemonp) server-process (server-running-p))
              (server-start))
          (error (display-warning 'emcp (format "Could not start the Emacs server: %s"
                                                (error-message-string err)))))
        (emcp--install-hygiene)
        (add-hook 'find-file-hook #'emcp--find-file-hook)
        (dolist (buf (buffer-list))
          (with-current-buffer buf (emcp--find-file-hook))))
    (emcp--remove-hygiene)
    (remove-hook 'find-file-hook #'emcp--find-file-hook)))

;;;; Load the tool sets

(defvar emcp--modules '(emcp-files emcp-org emcp-roam emcp-history emcp-sync emcp-emacs)
  "Tool modules loaded with emcp.")

(provide 'emcp)

(let ((dir (file-name-directory (or load-file-name buffer-file-name ""))))
  (dolist (m emcp--modules)
    (unless (featurep m)
      (condition-case err
          (if (and dir (file-exists-p (expand-file-name (format "%s.el" m) dir)))
              (load (expand-file-name (symbol-name m) dir) nil t)
            (require m))
        (error (display-warning 'emcp (format "Could not load %s: %s" m
                                              (error-message-string err))))))))

;;; emcp.el ends here
