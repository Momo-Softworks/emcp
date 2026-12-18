;;; emcp-test.el --- Tests for emcp -*- lexical-binding: t; -*-

;; Run with:
;;   emacs -Q --batch -L . -l test/emcp-test.el -f ert-run-tests-batch-and-exit

;;; Code:

(require 'ert)
(require 'org)
(require 'emcp)

(defvar emcp-test-dir nil)
(defvar org-roam-directory)
(defvar org-roam-db-location)

(defun emcp-test-file (rel)
  "Absolute name of REL inside the test tree."
  (expand-file-name rel emcp-test-dir))

(defun emcp-test-write (rel text)
  "Write TEXT to REL in the test tree, outside Emacs's buffers."
  (let ((f (emcp-test-file rel)))
    (make-directory (file-name-directory f) t)
    (with-temp-file f (insert text))
    f))

(defun emcp-test-read (rel)
  "Contents of REL as on disk."
  (with-temp-buffer (insert-file-contents (emcp-test-file rel)) (buffer-string)))

(defun emcp-test-today () (format-time-string "%F"))

(defun emcp-test--setup ()
  "Create a fresh tree that looks like a Momomacs setup."
  (dolist (b (buffer-list))
    (when (buffer-file-name b)
      (with-current-buffer b (set-buffer-modified-p nil))
      (kill-buffer b)))
  (setq emcp-test-dir (file-name-as-directory (make-temp-file "emcp-test-" t)))
  (emcp-test-write "Org/GTD/tasks.org"
                   (concat "#+title: Tasks\n\n* Tasks\n"
                           "** TODO Call the bank :phone:\n"
                           "** NEXT [#A] Write report :work:\n"
                           "   SCHEDULED: <" (emcp-test-today) ">\n"
                           "   Some notes.\n"
                           "*** TODO Outline\n"
                           "** TODO Water plants\n"
                           "   SCHEDULED: <" (emcp-test-today) " +1d>\n"
                           "** DONE Old thing\n"
                           "* Errands\n"
                           "** TODO Buy milk :home:\n"
                           "** TODO Buy milk :home:\n"))
  (emcp-test-write "Org/GTD/journal.org" "")
  (emcp-test-write "Org/GTD/someday.org" "* Someday\n** TODO Learn the cello\n")
  (emcp-test-write "Org/ideas.org" "* An idea\n")
  (emcp-test-write "Roam/20260101000000-emacs.org"
                   ":PROPERTIES:\n:ID:       11111111-1111-1111-1111-111111111111\n:END:\n#+title: Emacs\n#+filetags: :tools:\n\nAn editor.\n")
  (make-directory (emcp-test-file "Config") t)
  (let ((default-directory (emcp-test-file "Config/")))
    (call-process "git" nil nil nil "init" "-q")
    (emcp-test-write "Config/early.el" ";; early\n"))
  (setq emcp-roots `(("org" . ,(emcp-test-file "Org"))
                     ("roam" . ,(emcp-test-file "Roam"))
                     ("config" . ,(emcp-test-file "Config")))
        emcp-history-directory (emcp-test-file "history")
        emcp-allow-eval nil
        emcp-sealed-paths nil
        emcp-call-timeout 20
        org-directory (emcp-test-file "Org")
        org-agenda-files nil
        org-todo-keywords '((sequence "TODO(t)" "NEXT(n)" "|" "DONE(d)"))
        org-log-done 'time
        org-log-into-drawer t
        org-capture-templates
        `(("t" "Todo" entry (file+headline ,(emcp-test-file "Org/GTD/tasks.org") "Tasks")
           "* TODO %?\n  %i\n  %a")
          ("j" "Journal" entry (file+olp+datetree ,(emcp-test-file "Org/GTD/journal.org"))
           "* %?\nEntered on %U\n  %i\n  %a")
          ("i" "Idea" entry (file ,(emcp-test-file "Org/ideas.org")) "* %?\n"))))

(defun emcp-test-call (tool &rest args)
  "Call TOOL through `emcp-dispatch' with ARGS (a plist); return the reply plist."
  (let* ((json (json-serialize (emcp--normalize (or args (make-hash-table)))))
         (b64 (base64-encode-string (if (multibyte-string-p json) (encode-coding-string json 'utf-8) json) t))
         (reply (emcp-dispatch tool b64)))
    (json-parse-string (decode-coding-string (base64-decode-string reply) 'utf-8)
                       :object-type 'plist :array-type 'list :null-object nil :false-object nil)))

(defun emcp-test-ok (tool &rest args)
  "Call TOOL with ARGS and return its result, failing the test on an error."
  (let ((reply (apply #'emcp-test-call tool args)))
    (unless (plist-get reply :ok)
      (ert-fail (list tool (plist-get reply :error))))
    (plist-get reply :result)))

(defun emcp-test-err (tool &rest args)
  "Call TOOL with ARGS and return its error message, failing if it succeeded."
  (let ((reply (apply #'emcp-test-call tool args)))
    (when (plist-get reply :ok) (ert-fail (list tool "succeeded" (plist-get reply :result))))
    (plist-get reply :error)))

(defmacro emcp-deftest (name &rest body)
  "Define test NAME running BODY in a fresh tree."
  (declare (indent 1))
  `(ert-deftest ,name ()
     (emcp-test--setup)
     (unwind-protect (progn ,@body)
       (delete-directory emcp-test-dir t))))

(defun emcp-test-titles (entries)
  (mapcar (lambda (e) (plist-get e :title)) entries))

;;;; Registry and protocol

(emcp-deftest emcp-tools-list
  (let* ((tools (emcp-test-ok "tools/list"))
         (names (mapcar (lambda (tl) (plist-get tl :name)) tools)))
    (dolist (n '("org_todos" "org_agenda" "org_capture" "org_update_entry" "org_refile"
                 "read_file" "edit_file" "history_restore" "sync_status" "roam_search"
                 "config_status" "emacs_status"))
      (should (member n names)))
    (should-not (member "eval_elisp" names))
    (should-not (member "emacs_restart" names))
    (let ((todos (cl-find "org_todos" tools :key (lambda (tl) (plist-get tl :name)) :test #'equal)))
      (should (equal (plist-get (plist-get todos :inputSchema) :type) "object"))
      (should (plist-get (plist-get (plist-get todos :inputSchema) :properties) :state))
      (should (eq t (plist-get (plist-get todos :annotations) :readOnlyHint)))
      (should (string-match-p "NEXT" (plist-get todos :description))))
    (let ((cap (cl-find "org_capture" tools :key (lambda (tl) (plist-get tl :name)) :test #'equal)))
      (should (string-match-p "t: Todo" (plist-get cap :description)))
      (should (equal '("title") (plist-get (plist-get cap :inputSchema) :required))))
    (setq emcp-allow-eval t)
    (should (member "eval_elisp" (mapcar (lambda (tl) (plist-get tl :name)) (emcp-test-ok "tools/list"))))
    (should (equal "3" (plist-get (emcp-test-ok "eval_elisp" :code "(+ 1 2)") :value)))))

(emcp-deftest emcp-dispatch-errors
  (should (string-match-p "Unknown tool" (emcp-test-err "no_such_tool")))
  (should (string-match-p "Missing required parameter path" (emcp-test-err "read_file")))
  (should (string-match-p "should be integer" (emcp-test-err "read_file" :path "org/ideas.org" :start_line "x")))
  (should (string-match-p "must be one of" (emcp-test-err "org_add_entry" :file "org/ideas.org" :title "x" :position "middle")))
  (should (string-match-p "Unknown tool" (emcp-test-err "eval_elisp" :code "1"))))

(emcp-deftest emcp-never-prompts-or-hangs
  (emcp-define-tool test_prompt "Asks a question." :read-only t (yes-or-no-p "Really? "))
  (emcp-define-tool test_slow "Takes too long." :read-only t (sleep-for 5) "done")
  (unwind-protect
      (progn
        (should (string-match-p "tried to ask" (emcp-test-err "test_prompt")))
        (let ((emcp-call-timeout 1))
          (should (string-match-p "Timed out" (emcp-test-err "test_slow")))))
    (emcp-remove-tool "test_prompt")
    (emcp-remove-tool "test_slow")))

(emcp-deftest emcp-unicode-round-trip
  (emcp-test-ok "write_file" :path "org/ünï.org" :content "* Café ☕ — naïve\n")
  (should (equal "* Café ☕ — naïve" (plist-get (emcp-test-ok "read_file" :path "org/ünï.org") :content))))

;;;; Single-file search

(emcp-deftest emcp-search-single-file
  (let ((found (plist-get (emcp-test-ok "org_search" :query "Write report" :file "org/GTD/tasks.org") :entries)))
    (should (equal '("Write report") (emcp-test-titles found))))
  (let ((hits (plist-get (emcp-test-ok "search_files" :pattern "Learn the" :path "org/GTD/someday.org") :matches)))
    (should (equal '("org/GTD/someday.org") (mapcar (lambda (h) (plist-get h :path)) hits)))))

(emcp-deftest emcp-search-single-file-without-ripgrep
  (let ((find (symbol-function 'executable-find)))
    (cl-letf (((symbol-function 'executable-find)
               (lambda (name &rest args) (unless (equal name "rg") (apply find name args)))))
      (let ((found (plist-get (emcp-test-ok "org_search" :query "Write report" :file "org/GTD/tasks.org") :entries)))
        (should (equal '("Write report") (emcp-test-titles found)))))))

;;;; Checkboxes

(defconst emcp-test-checklist
  (concat "* TODO Errands [0/3]\n"
          "- [ ] Buy stamps\n"
          "- [ ] Mail the forms :: before Friday\n"
          "- [ ] Mail the parcel\n"
          "  - [ ] Tape it\n"
          "#+begin_example\n- [ ] Buy stamps\n#+end_example\n"
          "** Later\n- [ ] Buy stamps\n"))

(defun emcp-test-tick (item &rest args)
  "Arguments for toggling ITEM in the test checklist, plus ARGS."
  (append (list "org_toggle_checkbox" :file "org/list.org" :olp ["Errands"] :item item) args))

(emcp-deftest emcp-checkbox-toggle
  (emcp-test-write "Org/list.org" emcp-test-checklist)
  (let ((r (apply #'emcp-test-ok (emcp-test-tick "buy stamps"))))
    (should (equal "[X]" (plist-get r :checkbox)))
    (should (eq t (plist-get r :changed)))
    (should (equal 2 (plist-get r :item_line))))
  (let ((text (emcp-test-read "Org/list.org")))
    (should (string-search "* TODO Errands [1/3]\n- [X] Buy stamps\n" text))
    ;; Only the item in the entry's own text changed.
    (should (string-search "#+begin_example\n- [ ] Buy stamps\n" text))
    (should (string-search "** Later\n- [ ] Buy stamps\n" text)))
  ;; Asking for the state it already has changes nothing.
  (let ((r (apply #'emcp-test-ok (emcp-test-tick "Buy stamps" :state "on"))))
    (should (equal "[X]" (plist-get r :checkbox)))
    (should-not (plist-get r :changed)))
  (should (equal "[ ]" (plist-get (apply #'emcp-test-ok (emcp-test-tick "Buy stamps")) :checkbox)))
  ;; A parent follows its sub-items.
  (apply #'emcp-test-ok (emcp-test-tick "Tape it" :state "on"))
  (should (string-search "- [X] Mail the parcel\n  - [X] Tape it\n" (emcp-test-read "Org/list.org"))))

(emcp-deftest emcp-checkbox-errors
  (emcp-test-write "Org/list.org" emcp-test-checklist)
  (should (string-match-p "2 checkbox items match" (apply #'emcp-test-err (emcp-test-tick "Mail the"))))
  (should (string-match-p "No checkbox item" (apply #'emcp-test-err (emcp-test-tick "Feed cat"))))
  (should (string-match-p "sub-items" (apply #'emcp-test-err (emcp-test-tick "Mail the parcel"))))
  ;; A failed toggle leaves nothing behind for a later call to save.
  (emcp-test-ok "org_search" :query "stamps")
  (should (equal emcp-test-checklist (emcp-test-read "Org/list.org")))
  (apply #'emcp-test-ok (emcp-test-tick "Mail the" :item_line 3 :state "on"))
  (should (string-search "- [X] Mail the forms" (emcp-test-read "Org/list.org"))))

;;;; Headings in body text

(emcp-deftest emcp-body-refuses-headings
  (let ((before (emcp-test-read "Org/GTD/tasks.org"))
        (olp ["Tasks" "Call the bank"]))
    (dolist (key '(:body :append_body))
      (should (string-match-p "heading"
                              (emcp-test-err "org_update_entry" :file "org/GTD/tasks.org" :olp olp
                                             :title "Changed" key "Notes\n** Sneaky"))))
    (should (string-match-p "heading" (emcp-test-err "org_add_entry" :file "org/GTD/tasks.org"
                                                     :title "New" :body "* Sneaky")))
    (should (string-match-p "heading" (emcp-test-err "org_capture" :title "New" :body "* Sneaky")))
    (emcp-test-ok "org_search" :query "bank")
    (should (equal before (emcp-test-read "Org/GTD/tasks.org"))))
  ;; Stars that don't start a heading are fine.
  (emcp-test-ok "org_update_entry" :file "org/GTD/tasks.org" :olp ["Tasks" "Call the bank"]
                :body "*bold* start\n  * indented item\n2 * 3"))

;;;; Paths

(emcp-deftest emcp-paths-stay-in-roots
  (should (string-match-p "Unknown root" (emcp-test-err "read_file" :path "etc/passwd")))
  (should (string-match-p "leaves its root" (emcp-test-err "read_file" :path "org/../Config/early.el")))
  (should (string-match-p "leaves its root\\|Unknown root" (emcp-test-err "read_file" :path "/etc/passwd")))
  (make-symbolic-link "/etc" (emcp-test-file "Org/escape"))
  (should (string-match-p "outside its root" (emcp-test-err "read_file" :path "org/escape/passwd")))
  (should (string-match-p "outside its root" (emcp-test-err "write_file" :path "org/escape/x" :content "x")))
  (should (string-match-p "Refusing" (emcp-test-err "delete_file" :path "org"))))

;;;; Files

(emcp-deftest emcp-file-tools
  (let ((roots (emcp-test-ok "list_files")))
    (should (equal '("org" "roam" "config") (mapcar (lambda (r) (plist-get r :path)) roots))))
  (let ((listing (emcp-test-ok "list_files" :path "org" :recursive t :pattern "*.org")))
    (should (member "org/GTD/tasks.org" (mapcar (lambda (e) (plist-get e :path)) (plist-get listing :entries)))))
  (should (plist-get (emcp-test-ok "write_file" :path "org/new/notes.txt" :content "one\ntwo\nthree\n") :created))
  (let ((r (emcp-test-ok "read_file" :path "org/new/notes.txt" :start_line 2 :end_line 3)))
    (should (equal "two\nthree" (plist-get r :content)))
    (should (= 3 (plist-get r :total_lines))))
  (should (string-match-p "occurs 2 times" (emcp-test-err "edit_file" :path "org/GTD/tasks.org"
                                                          :old_text "Buy milk" :new_text "Buy oat milk")))
  (should (string-match-p "not found" (emcp-test-err "edit_file" :path "org/GTD/tasks.org"
                                                     :old_text "Buy bread" :new_text "x")))
  (should (= 1 (plist-get (emcp-test-ok "edit_file" :path "org/GTD/tasks.org"
                                        :old_text "Call the bank" :new_text "Call the credit union")
                          :replacements)))
  (should (string-match-p "Call the credit union" (emcp-test-read "Org/GTD/tasks.org")))
  (let ((hits (plist-get (emcp-test-ok "search_files" :pattern "credit union") :matches)))
    (should (equal "org/GTD/tasks.org" (plist-get (car hits) :path))))
  (emcp-test-ok "move_file" :from "org/new/notes.txt" :to "org/new/moved.txt")
  (should (file-exists-p (emcp-test-file "Org/new/moved.txt")))
  (emcp-test-ok "delete_file" :path "org/new/moved.txt")
  (should-not (file-exists-p (emcp-test-file "Org/new/moved.txt"))))

(emcp-deftest emcp-sees-changes-made-on-disk
  (should (member "Call the bank" (emcp-test-titles (plist-get (emcp-test-ok "org_todos" :file "org/GTD/tasks.org") :entries))))
  (should (find-buffer-visiting (emcp-test-file "Org/GTD/tasks.org")))
  (sleep-for 1.1)
  (emcp-test-write "Org/GTD/tasks.org" "* Tasks\n** TODO Synced from the laptop\n")
  (should (equal '("Synced from the laptop")
                 (emcp-test-titles (plist-get (emcp-test-ok "org_todos" :file "org/GTD/tasks.org") :entries))))
  ;; A buffer with unsaved edits that also changed on disk is refused.
  (with-current-buffer (find-buffer-visiting (emcp-test-file "Org/GTD/tasks.org"))
    (goto-char (point-max)) (insert "** TODO Unsaved\n"))
  (sleep-for 1.1)
  (emcp-test-write "Org/GTD/tasks.org" "* Tasks\n** TODO Changed again\n")
  (should (string-match-p "unsaved changes" (emcp-test-err "edit_file" :path "org/GTD/tasks.org"
                                                           :old_text "Changed" :new_text "x"))))

(emcp-deftest emcp-keeps-lock-files-out-of-roots
  (cl-letf (((symbol-function 'server-start) #'ignore)
            ((symbol-function 'server-running-p) #'ignore))
    (let ((emcp-roam-background-sync nil))
      (emcp-mode 1)))
  (unwind-protect
      (let ((buf (find-file-noselect (emcp-test-file "Org/ideas.org"))))
        (with-current-buffer buf
          (insert "x")
          (should-not (file-exists-p (emcp-test-file "Org/.#ideas.org")))
          (set-buffer-modified-p nil)))
    (emcp-mode -1)))

;;;; Org

(emcp-deftest emcp-org-todos
  (let ((open (emcp-test-ok "org_todos")))
    (should (equal '("Learn the cello" "Call the bank" "Write report" "Outline" "Water plants" "Buy milk" "Buy milk")
                   (emcp-test-titles (plist-get open :entries))))
    (let ((report (cl-find "Write report" (plist-get open :entries)
                           :key (lambda (e) (plist-get e :title)) :test #'equal)))
      (should (equal "NEXT" (plist-get report :todo)))
      (should (equal "A" (plist-get report :priority)))
      (should (equal '("work") (plist-get report :tags)))
      (should (equal '("Tasks" "Write report") (plist-get report :olp)))
      (should (string-prefix-p (emcp-test-today) (plist-get report :scheduled)))))
  (should (equal '("Old thing") (emcp-test-titles (plist-get (emcp-test-ok "org_todos" :state "done") :entries))))
  (should (equal '("Write report" "Outline")
                 (emcp-test-titles (plist-get (emcp-test-ok "org_todos" :tag "work") :entries))))
  (should (equal '("Write report")
                 (emcp-test-titles (plist-get (emcp-test-ok "org_todos" :state "NEXT") :entries))))
  (should (= 2 (plist-get (emcp-test-ok "org_todos" :limit 2) :count))))

(emcp-deftest emcp-org-read-tools
  (let ((outline (plist-get (emcp-test-ok "org_outline" :file "org/GTD/tasks.org" :max_level 1) :headings)))
    (should (equal '("Tasks" "Errands") (emcp-test-titles outline))))
  (let ((entry (emcp-test-ok "org_get_entry" :file "org/GTD/tasks.org" :olp ["Tasks" "Write report"])))
    (should (string-match-p "Some notes" (plist-get entry :text)))
    (should (string-match-p "\\*\\*\\* TODO Outline" (plist-get entry :text))))
  (let ((entry (emcp-test-ok "org_get_entry" :file "org/GTD/tasks.org" :olp ["tasks" "write report"] :children :false)))
    (should-not (string-match-p "Outline" (plist-get entry :text))))
  (should (string-match-p "2 headings match"
                          (emcp-test-err "org_get_entry" :file "org/GTD/tasks.org" :olp ["Errands" "Buy milk"])))
  (should (emcp-test-ok "org_get_entry" :file "org/GTD/tasks.org" :olp ["Errands" "Buy milk"] :line 14))
  (should (string-match-p "No heading" (emcp-test-err "org_get_entry" :file "org/GTD/tasks.org" :olp ["Nope"])))
  (let ((found (plist-get (emcp-test-ok "org_search" :query "notes") :entries)))
    (should (equal '("Write report") (emcp-test-titles found)))
    (should (plist-get (car found) :matches)))
  (let ((found (plist-get (emcp-test-ok "org_search" :query "editor") :entries)))
    (should (equal "roam/20260101000000-emacs.org" (plist-get (car found) :file)))))

(emcp-deftest emcp-org-agenda
  (let* ((agenda (emcp-test-ok "org_agenda" :days 3))
         (days (plist-get agenda :days))
         (today (car days)))
    (should (string-prefix-p (emcp-test-today) (plist-get today :date)))
    (should (member "Write report" (emcp-test-titles (plist-get today :items))))
    (should (member "Water plants" (emcp-test-titles (plist-get today :items))))
    ;; The daily repeater shows on every day.
    (should (= 3 (length days)))
    (should (member "Water plants" (emcp-test-titles (plist-get (nth 2 days) :items))))))

(emcp-deftest emcp-org-capture
  ;; The Todo template files under Tasks, with its TODO keyword, and the
  ;; text is taken literally (no %-expansion, no prompts).
  (let ((e (emcp-test-ok "org_capture" :template "t" :title "Renew passport %^{when}"
                         :body "Bring %a and 100% of the forms" :tags ["errand"]
                         :scheduled "2026-12-01 +1y" :priority "B")))
    (should (equal "TODO" (plist-get e :todo)))
    (should (equal '("Tasks" "Renew passport %^{when}") (plist-get e :olp)))
    (should (equal "B" (plist-get e :priority)))
    (should (equal '("errand") (plist-get e :tags)))
    (should (string-match-p "\\`2026-12-01 [A-Z][a-z][a-z] \\+1y\\'" (plist-get e :scheduled))))
  (let ((text (emcp-test-read "Org/GTD/tasks.org")))
    (should (string-match-p "Bring %a and 100% of the forms" text))
    (should-not (string-match-p "EMCP-PLACEHOLDER" text)))
  ;; The journal template files into today's date tree.
  (let ((e (emcp-test-ok "org_capture" :template "j" :title "Went for a walk")))
    (should (= 4 (length (plist-get e :olp))))
    (should (string-match-p (format-time-string "%Y-%m-%d") (nth 2 (plist-get e :olp))))
    (should-not (plist-get e :todo)))
  (should (equal "NEXT" (plist-get (emcp-test-ok "org_capture" :title "Default template" :todo "NEXT") :todo)))
  (should (string-prefix-p (format-time-string "%F" (time-add nil (* 24 3600)))
                           (plist-get (emcp-test-ok "org_capture" :title "Soon" :scheduled "tomorrow") :scheduled)))
  (should (string-match-p "No capture template" (emcp-test-err "org_capture" :template "z" :title "x"))))

(emcp-deftest emcp-org-update
  (let ((e (emcp-test-ok "org_update_entry" :file "org/GTD/tasks.org" :olp ["Tasks" "Call the bank"]
                         :todo "NEXT" :priority "C" :add_tags ["urgent"] :deadline "2026-12-24"
                         :properties '(:EFFORT "0:30") :body "Ask about the fee.")))
    (should (equal "NEXT" (plist-get e :todo)))
    (should (equal "C" (plist-get e :priority)))
    (should (equal '("phone" "urgent") (plist-get e :tags)))
    (should (string-prefix-p "2026-12-24" (plist-get e :deadline))))
  (let ((entry (emcp-test-ok "org_get_entry" :file "org/GTD/tasks.org" :olp ["Tasks" "Call the bank"])))
    (should (string-match-p ":EFFORT: +0:30" (plist-get entry :text)))
    (should (string-match-p "Ask about the fee." (plist-get entry :text))))
  ;; Replacing the body keeps the drawers and the sub-headings.
  (emcp-test-ok "org_update_entry" :file "org/GTD/tasks.org" :olp ["Tasks" "Write report"]
                :body "New notes.\n" :title "Write the report")
  (let ((text (plist-get (emcp-test-ok "org_get_entry" :file "org/GTD/tasks.org" :olp ["Tasks" "Write the report"]) :text)))
    (should (string-match-p "SCHEDULED" text))
    (should (string-match-p "New notes." text))
    (should-not (string-match-p "Some notes" text))
    (should (string-match-p "\\*\\*\\* TODO Outline" text)))
  (emcp-test-ok "org_update_entry" :file "org/GTD/tasks.org" :olp ["Tasks" "Write the report"] :append_body "More.")
  (should (string-match-p "New notes.\nMore.\n\\*\\*\\* TODO Outline" (emcp-test-read "Org/GTD/tasks.org")))
  ;; Clearing fields.
  (let ((e (emcp-test-ok "org_update_entry" :file "org/GTD/tasks.org" :olp ["Tasks" "Call the bank"]
                         :priority "none" :deadline "none" :todo "none" :remove_tags ["urgent"])))
    (should-not (plist-get e :priority))
    (should-not (plist-get e :deadline))
    (should-not (plist-get e :todo))
    (should (equal '("phone") (plist-get e :tags))))
  (should (string-match-p "Unknown TODO keyword"
                          (emcp-test-err "org_update_entry" :file "org/GTD/tasks.org" :olp ["Errands"] :todo "WAITING"))))

(emcp-deftest emcp-org-repeating-done
  (let* ((e (emcp-test-ok "org_update_entry" :file "org/GTD/tasks.org" :olp ["Tasks" "Water plants"] :todo "DONE"))
         (tomorrow (format-time-string "%F" (time-add nil (* 24 3600)))))
    (should (equal "TODO" (plist-get e :todo)))
    (should (string-prefix-p tomorrow (plist-get e :scheduled)))
    (should (string-match-p "Repeating" (car (plist-get e :notes))))
    (should (string-match-p ":LAST_REPEAT:" (plist-get (emcp-test-ok "org_get_entry" :file "org/GTD/tasks.org"
                                                                      :olp ["Tasks" "Water plants"]) :text)))))

(emcp-deftest emcp-org-structure
  (let ((e (emcp-test-ok "org_add_entry" :file "org/GTD/tasks.org" :parent_olp ["Errands"]
                         :title "Post office" :todo "TODO" :position "first")))
    (should (equal '("Errands" "Post office") (plist-get e :olp)))
    (should (= 2 (plist-get e :level))))
  (should (string-match-p "\\* Errands\n\\*\\* TODO Post office\n\\*\\* TODO Buy milk"
                          (emcp-test-read "Org/GTD/tasks.org")))
  (emcp-test-ok "org_add_entry" :file "org/new.org" :title "First heading")
  (should (equal "* First heading\n" (emcp-test-read "Org/new.org")))
  (let ((e (emcp-test-ok "org_refile" :file "org/GTD/tasks.org" :olp ["Tasks" "Write report"]
                         :target_file "org/GTD/someday.org" :target_olp ["Someday"])))
    (should (equal '("Someday" "Write report") (plist-get e :olp))))
  (should (string-match-p "\\*\\*\\* TODO Outline" (emcp-test-read "Org/GTD/someday.org")))
  (should-not (string-match-p "Write report" (emcp-test-read "Org/GTD/tasks.org")))
  (let ((r (emcp-test-ok "org_archive" :file "org/GTD/tasks.org" :olp ["Tasks" "Old thing"])))
    (should (equal "org/GTD/tasks.org_archive" (plist-get r :to))))
  (should (string-match-p "Old thing" (emcp-test-read "Org/GTD/tasks.org_archive")))
  (emcp-test-ok "org_delete_entry" :file "org/GTD/tasks.org" :olp ["Errands" "Buy milk"] :line 13)
  (should (= 1 (with-temp-buffer (insert (emcp-test-read "Org/GTD/tasks.org"))
                                 (count-matches "Buy milk" (point-min) (point-max))))))

;;;; History

(emcp-deftest emcp-history
  (emcp-test-ok "org_update_entry" :file "org/GTD/tasks.org" :olp ["Tasks" "Call the bank"] :todo "DONE")
  (sleep-for 1.1)
  (emcp-test-write "Org/ideas.org" "* An idea\n* Another idea from the phone\n")
  (emcp-test-ok "org_capture" :title "Second change")
  (let* ((log (plist-get (emcp-test-ok "history_log" :path "org") :snapshots))
         (messages (mapcar (lambda (s) (plist-get s :message)) log)))
    (should (string-match-p "\\`emcp: org_capture org/GTD/tasks.org" (nth 0 messages)))
    (should (string-match-p "outside emcp" (nth 1 messages)))
    (should (string-match-p "\\`emcp: org_update_entry" (nth 2 messages)))
    (should (member "M org/ideas.org" (plist-get (nth 1 log) :files))))
  ;; Undo the capture; the earlier DONE stays.
  (emcp-test-ok "history_restore")
  (let ((text (emcp-test-read "Org/GTD/tasks.org")))
    (should-not (string-match-p "Second change" text))
    (should (string-match-p "DONE Call the bank" text)))
  (should (string-match-p "Another idea" (emcp-test-read "Org/ideas.org")))
  ;; Restore a file to a snapshot.
  (let* ((log (plist-get (emcp-test-ok "history_log" :path "org/GTD/tasks.org") :snapshots))
         (first (car (last log))))
    (emcp-test-ok "history_restore" :commit (plist-get first :commit) :path "org/GTD/tasks.org")
    (should (string-match-p "TODO Call the bank" (emcp-test-read "Org/GTD/tasks.org"))))
  (should (string-match-p "diff --git" (plist-get (emcp-test-ok "history_diff" :commit
                                                                (plist-get (car (plist-get (emcp-test-ok "history_log") :snapshots)) :commit))
                                                  :diff)))
  ;; The config root is a git repository, so it has no emcp history.
  (should (string-match-p "isn't in a root with history" (emcp-test-err "history_log" :path "config")))
  (should-not (file-exists-p (emcp-test-file "Org/.git"))))

;;;; Roots from the environment and sealed paths

(ert-deftest emcp-env-roots ()
  (let ((process-environment (copy-sequence process-environment)))
    (setenv "EMCP_ROOTS" (concat "org=/srv/notes/Org" path-separator
                                 "bad" path-separator "=x" path-separator
                                 "emacs=/var/lib/emacs-mcp/.emacs.d"))
    (should (equal '(("org" . "/srv/notes/Org") ("emacs" . "/var/lib/emacs-mcp/.emacs.d"))
                   (emcp--env-roots)))
    (setenv "EMCP_SEALED" (concat "org/GTD/archive.org" path-separator "org/*.org_archive"))
    (should (equal '("org/GTD/archive.org" "org/*.org_archive") (emcp--env-list "EMCP_SEALED")))
    (setenv "EMCP_SEALED" nil)
    (should-not (emcp--env-list "EMCP_SEALED"))))

(defun emcp-test--seal ()
  "Seal an archive and the *.org_archive files, with copies Syncthing would make."
  (setq emcp-sealed-paths '("org/GTD/archive.org" "org/*.org_archive"))
  (emcp-test-write "Org/GTD/archive.org"
                   "* DONE Secret thing\n:PROPERTIES:\n:ID:       aaaa-1111\n:END:\nKept away.\n")
  (emcp-test-write "Org/GTD/archive.sync-conflict-20261201-120000-ABCDEFG.org" "* DONE Secret copy\n")
  (emcp-test-write "Org/.stversions/GTD/archive~20261201-120000.org" "* DONE Secret version\n")
  (emcp-test-write "Org/old/tasks.org_archive" "* DONE Secret old task\n"))

(emcp-deftest emcp-sealed-out-of-reach
  (emcp-test--seal)
  (dolist (path '("org/GTD/archive.org" "org/GTD/archive.sync-conflict-20261201-120000-ABCDEFG.org"
                  "org/.stversions/GTD/archive~20261201-120000.org" "org/old/tasks.org_archive"))
    (should (string-match-p "sealed" (emcp-test-err "read_file" :path path))))
  (should (string-match-p "sealed" (emcp-test-err "write_file" :path "org/GTD/archive.org" :content "x")))
  (should (string-match-p "sealed" (emcp-test-err "org_outline" :file "org/GTD/archive.org")))
  ;; A symlink to the archive is sealed as well.
  (make-symbolic-link (emcp-test-file "Org/GTD/archive.org") (emcp-test-file "Org/link.org"))
  (should (string-match-p "sealed" (emcp-test-err "read_file" :path "org/link.org")))
  (delete-file (emcp-test-file "Org/link.org"))
  ;; Listings, searches, TODOs and IDs leave it out.
  (let ((paths (mapcar (lambda (e) (plist-get e :path))
                       (plist-get (emcp-test-ok "list_files" :path "org" :recursive t) :entries))))
    (should (member "org/GTD/tasks.org" paths))
    (should-not (cl-some (lambda (p) (string-match-p "archive\\|org_archive" p)) paths)))
  (should-not (plist-get (emcp-test-ok "search_files" :pattern "Secret") :matches))
  (should-not (plist-get (emcp-test-ok "org_search" :query "Secret") :entries))
  (should-not (member "Secret thing" (emcp-test-titles
                                     (plist-get (emcp-test-ok "org_todos" :state "any") :entries))))
  (should (string-match-p "No entry" (emcp-test-err "org_get_entry" :id "aaaa-1111")))
  (should (string-match-p "sealed" (emcp-test-err "org_refile" :file "org/GTD/tasks.org"
                                                  :olp ["Tasks" "Old thing"]
                                                  :target_file "org/GTD/archive.org")))
  (should (equal '("org/GTD/archive.org" "org/*.org_archive")
                 (plist-get (emcp-test-ok "emacs_status") :sealed))))

(emcp-deftest emcp-sealed-tools
  (let ((names (mapcar (lambda (tl) (plist-get tl :name)) (emcp-test-ok "tools/list"))))
    (should-not (member "read_sealed" names))
    (should-not (member "restore_sealed_entry" names)))
  (emcp-test--seal)
  (let* ((tools (emcp-test-ok "tools/list"))
         (read (cl-find "read_sealed" tools :key (lambda (tl) (plist-get tl :name)) :test #'equal)))
    (should read)
    (should (eq t (plist-get (plist-get read :annotations) :readOnlyHint)))
    (should (member "restore_sealed_entry" (mapcar (lambda (tl) (plist-get tl :name)) tools))))
  (let ((files (mapcar (lambda (e) (plist-get e :path))
                       (plist-get (emcp-test-ok "read_sealed") :files))))
    (should (equal '("org/GTD/archive.org" "org/GTD/archive.sync-conflict-20261201-120000-ABCDEFG.org"
                     "org/old/tasks.org_archive")
                   files)))
  (should (= 3 (length (plist-get (emcp-test-ok "read_sealed" :pattern "Secret") :matches))))
  (should (= 1 (length (plist-get (emcp-test-ok "read_sealed" :pattern "Secret"
                                                :path "org/GTD/archive.org")
                                  :matches))))
  (should (string-match-p "Kept away" (plist-get (emcp-test-ok "read_sealed" :path "org/GTD/archive.org")
                                                 :content)))
  (should (string-match-p "isn't sealed" (emcp-test-err "read_sealed" :path "org/GTD/tasks.org")))
  ;; The seal is back once the call is over.
  (should (string-match-p "sealed" (emcp-test-err "read_file" :path "org/GTD/archive.org")))
  ;; Bring an entry back.
  (should (string-match-p "isn't in a sealed file"
                          (emcp-test-err "restore_sealed_entry" :file "org/GTD/tasks.org"
                                         :olp ["Tasks" "Old thing"] :target_file "org/GTD/someday.org")))
  (should (string-match-p "sealed too"
                          (emcp-test-err "restore_sealed_entry" :id "aaaa-1111"
                                         :target_file "org/old/tasks.org_archive")))
  (emcp-test-ok "restore_sealed_entry" :id "aaaa-1111"
                :target_file "org/GTD/tasks.org" :target_olp ["Tasks"])
  (should-not (string-match-p "Secret thing" (emcp-test-read "Org/GTD/archive.org")))
  (should (equal "Secret thing" (plist-get (emcp-test-ok "org_get_entry" :id "aaaa-1111") :title))))

(emcp-deftest emcp-sealed-archiving-and-history
  (emcp-test--seal)
  (let ((org-archive-location (concat (emcp-test-file "Org/GTD/archive.org") "::")))
    (let ((r (emcp-test-ok "org_archive" :file "org/GTD/tasks.org" :olp ["Tasks" "Old thing"])))
      (should (equal "org/GTD/archive.org" (plist-get r :to)))))
  (should (string-match-p "Old thing" (emcp-test-read "Org/GTD/archive.org")))
  (should-not (string-match-p "Old thing" (emcp-test-read "Org/GTD/tasks.org")))
  (let* ((log (plist-get (emcp-test-ok "history_log" :path "org") :snapshots))
         (files (apply #'append (mapcar (lambda (s) (plist-get s :files)) log))))
    (should (member "M org/GTD/tasks.org" files))
    (should-not (cl-some (lambda (f) (string-match-p "archive" f)) files))
    (let ((diff (plist-get (emcp-test-ok "history_diff" :commit (plist-get (car log) :commit)) :diff)))
      (should (string-match-p "GTD/tasks.org" diff))
      ;; The message names the files, but no part of the archive is shown.
      (should-not (string-match-p "diff --git a/GTD/archive\\|^\\+.*Old thing\\|Secret" diff))))
  (should (string-match-p "sealed" (emcp-test-err "history_diff" :commit "HEAD"
                                                  :path "org/GTD/archive.org"))))

(emcp-deftest emcp-state-is-private
  (let ((user-emacs-directory (emcp-test-file "Config/")))
    (emcp-test-write "Config/emcp/backups/!tmp!archive.org~" "* DONE Secret backup\n")
    (should (string-match-p "emcp's own state"
                            (emcp-test-err "read_file" :path "config/emcp/backups/!tmp!archive.org~")))
    (should-not (cl-some (lambda (e) (string-match-p "emcp" (plist-get e :path)))
                         (plist-get (emcp-test-ok "list_files" :path "config" :recursive t) :entries)))
    (should-not (plist-get (emcp-test-ok "search_files" :pattern "Secret" :path "config") :matches))))

;;;; Sync, roam, config, status

(emcp-deftest emcp-sync-unix-socket
  (let* ((socket (emcp-test-file "gui.sock"))
         (config (emcp-test-write
                  "syncthing/config.xml"
                  (format "<configuration><gui enabled=\"true\" tls=\"false\">
<address>unix://%s</address><apikey>k3y</apikey></gui></configuration>\n" socket)))
         (requests nil)
         (server (make-network-process
                  :name "fake-syncthing" :server t :family 'local :service socket
                  :coding 'binary :noquery t
                  :filter (lambda (proc text)
                            (push text requests)
                            (process-send-string
                             proc (if (string-match-p "X-API-Key: k3y" text)
                                      "HTTP/1.0 200 OK\r\nContent-Type: application/json\r\n\r\n{\"myID\":\"ABC\",\"name\":\"caf\303\251\"}"
                                    "HTTP/1.0 403 Forbidden\r\n\r\nno"))
                            (delete-process proc)))))
    (unwind-protect
        (let ((emcp-sync-syncthing-config config)
              (emcp-sync-syncthing-url nil))
          (let ((ep (emcp-sync--endpoint)))
            (should (equal (cons (concat "unix://" socket) "k3y") ep))
            (let ((status (emcp-sync--get ep "/rest/system/status")))
              (should (equal "ABC" (alist-get 'myID status)))
              (should (equal "café" (alist-get 'name status))))
            (should (string-match-p "\\`GET /rest/system/status HTTP/1.0" (car requests)))
            (should (string-match-p "answered 403"
                                    (cadr (should-error (emcp-sync--get (cons (car ep) "bad") "/x")
                                                        :type 'emcp-error))))))
      (delete-process server))
    (should (string-match-p "didn't answer"
                            (cadr (should-error (emcp-sync--get (cons (concat "unix://" socket) "k") "/x")
                                                :type 'emcp-error))))))

(emcp-deftest emcp-sync-conflicts
  (emcp-test-write "Org/GTD/tasks.sync-conflict-20261128-120000-ABCDEFG.org" "* Tasks\n")
  (let* ((s (emcp-test-ok "sync_status"))
         (c (car (plist-get s :conflicts))))
    (should (equal "org/GTD/tasks.org" (plist-get c :original)))
    (should (equal "ABCDEFG" (plist-get c :from_device)))
    (should (plist-member (plist-get s :syncthing) :available)))
  ;; Conflict copies are not read as Org files.
  (should-not (cl-some (lambda (e) (string-match-p "sync-conflict" (plist-get e :file)))
                       (plist-get (emcp-test-ok "org_todos" :state "any") :entries))))

(emcp-deftest emcp-roam
  (skip-unless (locate-library "org-roam"))
  (setq org-roam-directory (emcp-test-file "Roam")
        org-roam-db-location (emcp-test-file "roam.db")
        emcp-roam--last-sync 0)
  (require 'org-roam)
  (unwind-protect
      (progn
        (let ((node (emcp-test-ok "roam_create_node" :title "Org mode" :tags ["tools"]
                                  :body "Built on [[id:11111111-1111-1111-1111-111111111111][Emacs]].")))
          (should (string-match-p "\\`roam/[0-9]+-org_mode\\.org\\'" (plist-get node :file))))
        (should (equal '("Emacs" "Org mode")
                       (mapcar (lambda (n) (plist-get n :title))
                               (plist-get (emcp-test-ok "roam_search" :tag "tools") :nodes))))
        (let ((emacs (emcp-test-ok "roam_get_node" :title "emacs")))
          (should (string-match-p "An editor" (plist-get emacs :text)))
          (should (equal '("Org mode") (mapcar (lambda (b) (plist-get b :title)) (plist-get emacs :backlinks)))))
        (should (equal '("Emacs") (mapcar (lambda (l) (plist-get l :title))
                                          (plist-get (emcp-test-ok "roam_get_node" :title "Org mode") :links))))
        (should (string-match-p "already exists" (emcp-test-err "roam_create_node" :title "Emacs"))))
    (when (fboundp 'org-roam-db--close) (org-roam-db--close))))

(emcp-deftest emcp-config-and-status
  (let ((st (car (emcp-test-ok "config_status"))))
    (should (equal "config" (plist-get st :root)))
    (should (string-match-p "early.el" (plist-get st :status))))
  (let ((c (emcp-test-ok "config_commit" :root "config" :message "Add early.el")))
    (should (plist-get c :committed)))
  (should (string-match-p "Nothing to commit"
                          (plist-get (emcp-test-ok "config_commit" :root "config" :message "again") :note)))
  (should (string-match-p "isn't a root that is a git" (emcp-test-err "config_pull" :root "org")))
  (emcp-test-write "Config/extra.el" "(defvar emcp-test-loaded 42)\n")
  (emcp-test-ok "emacs_reload" :path "config/extra.el")
  (should (= 42 (symbol-value 'emcp-test-loaded)))
  (let ((s (emcp-test-ok "emacs_status")))
    (should (equal emacs-version (plist-get s :emacs)))
    (should (equal '("org" "roam" "config") (mapcar (lambda (r) (plist-get r :name)) (plist-get s :roots))))))

;;; emcp-test.el ends here
