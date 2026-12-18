# emcp

Let Claude (or any MCP client) work in a running Emacs through structured
tools: Org TODOs and the agenda, capture with your own templates, entry
editing and refiling, org-roam notes, files, an undo history, and sync status.

```
claude.ai / Claude app ──HTTPS + OAuth──▶ emcp bridge ──Emacs server socket──▶ Emacs + emcp
Claude Code / Desktop  ──stdio──────────▶ emcp bridge ─┘
```

emcp is an ordinary Emacs package (`emcp*.el`). Emacs doesn't speak MCP, so a
small Node bridge (`bridge/`) connects to the Emacs server the way
`emacsclient` does, asks emcp for its tool list and forwards calls. The tools
live in elisp, so a new tool is a few lines in your config:

```elisp
(emcp-define-tool word_count
  "Count the words in a file."
  :read-only t
  :params ((path :required t :doc "ROOT/RELATIVE-PATH of the file."))
  (with-temp-buffer
    (insert-file-contents (emcp-resolve path t))
    (list :words (count-words (point-min) (point-max)))))
```

## What the tools can do

| Area | Tools |
|---|---|
| Org, read | `org_todos`, `org_agenda`, `org_outline`, `org_get_entry`, `org_search` |
| Org, write | `org_capture`, `org_add_entry`, `org_update_entry`, `org_toggle_checkbox`, `org_refile`, `org_archive`, `org_delete_entry` |
| org-roam | `roam_search`, `roam_get_node`, `roam_create_node` |
| Files | `list_files`, `read_file`, `search_files`, `write_file`, `edit_file`, `move_file`, `delete_file` |
| Undo, sync | `history_log`, `history_diff`, `history_restore`, `sync_status` |
| Sealed paths | `read_sealed`, `restore_sealed_entry`, only when `emcp-sealed-paths` is set |
| Emacs, config | `emacs_status`, `emacs_reload`, `config_status`, `config_pull`, `config_commit`; `emacs_restart` and `eval_elisp` only when enabled |

Changes go through Org's own commands, so a repeating TODO marked DONE moves
to its next date, logging follows your settings, and `org_capture` files
entries where your capture template would.

## Safety

- **Roots.** Tools only touch the directories in `emcp-roots`, addressed as
  `ROOT/RELATIVE-PATH`. `..`, absolute paths and symlinks out of a root are
  refused. A service manager can set the roots with `EMCP_ROOTS`
  (`NAME=DIR:NAME=DIR`) instead of Lisp.
- **Sealed paths.** `emcp-sealed-paths` (or `EMCP_SEALED`, colon-separated)
  names files and directories inside the roots that the tools leave alone,
  such as an archive of finished tasks: they are missing from listings,
  searches, TODOs, the agenda and history diffs, and naming one is an error.
  Wildcards work, with `*` matching across directories
  (`org/*.org_archive`), and Syncthing's conflict and version copies of a
  sealed file are sealed too. `org_archive` can still file entries into one.
  Only `read_sealed` and `restore_sealed_entry` open them, and their
  descriptions tell clients to use them only when you ask; set them to ask
  for approval in your client too.
- **No prompts, no hangs.** Every prompting function errors during a call, and
  each call has a timeout (`emcp-call-timeout`), so a client can't leave Emacs
  waiting for input.
- **Undo.** Each root that isn't its own git repository gets a private history
  repository in `emcp-history-directory` (outside the root, so sync doesn't
  copy it). Changes made elsewhere are snapshotted before each write and each
  tool's change after it. `history_restore` with no arguments undoes the last
  emcp change and keeps later edits.
- **Sync hygiene.** With `emcp-mode` on, lock, backup and auto-save files for
  root files go to `~/.emacs.d/emcp/` instead of next to the file, and root
  buffers revert when their files change on disk. No tool serves that
  directory, even when a root contains it.
- **Syncthing's API.** `sync_status` reads the GUI address and API key from
  Syncthing's config.xml (`EMCP_SYNCTHING_CONFIG`). The address may be a
  Unix socket, given as its absolute file name (`/path/gui.sock`; Syncthing
  2 rejects `unix://`), so a GUI kept in a private directory needs no
  secret API key.
- **Off by default.** `eval_elisp` (`emcp-allow-eval`) and `emacs_restart`
  (`emcp-allow-restart`). Note that a root containing your Emacs config lets
  the tools write code that runs on the next start; only add one where that's
  acceptable.
- **The HTTP bridge** requires OAuth 2.1 with PKCE and a password page (the
  same single-owner setup as ont-sync). Tools carry read-only and
  destructive annotations, so clients can ask before destructive ones.

## Use it in your Emacs

```elisp
(use-package emcp
  :ensure (emcp :host github :repo "chubbymomo/emcp.el")
  :custom (emcp-roots '(("org" . "~/Documents/Org")
                        ("roam" . "~/Documents/Roam")))
  :config (emcp-mode 1))
```

In Momomacs, set `(setq momo-emcp-enable t)` in your personal `early.el`
instead; the module fills in the roots from the Momomacs paths.

Then, for Claude Code on the same machine:

```sh
cd bridge && npm ci && npm run build
claude mcp add emacs -- node "$PWD/dist/src/stdio.js"
```

The bridge finds the server socket where Emacs puts it by default; pass
`--socket PATH` (or `--server-file PATH` for a TCP server, which is what
Emacs uses on Windows) if yours is elsewhere.

## Run it as a server for claude.ai

`deploy/` has everything for a headless Momomacs running as its own user on
Guix System, with Syncthing carrying the Org files to your other devices:

1. **Momomacs.** The server installs Momomacs from the branch named in
   `deploy/guix-service.scm`: `emcp` until that branch is merged, because
   main's Guix manifest lists `emacs-which-key` (gone from current Guix) and
   main's settings.el stops a headless `emacs-no-x` init at `scroll-bar-mode`.
2. **DNS.** Point `emacs.thewilley.family` at the server.
3. **Secrets.** Create `/docker/emacs-mcp/emacs-mcp.env` (root, mode 600)
   from `deploy/emacs-mcp.env.example`, with a hash from
   `node bridge/dist/src/cli.js hash-password`, kept in single quotes.
4. **System config.** Append `%emcp-services` from `deploy/guix-service.scm`,
   add the certificate and the server block in `deploy/nginx-emacs.conf`, then
   reconfigure. The first start of `emacs-mcp-emacs` downloads Momomacs' Guix
   profile and takes a while (`sudo herd status emacs-mcp-emacs`,
   `/var/log/emacs-mcp-emacs.log`).
5. **Sync.** Run `sudo sh deploy/syncthing-pair.sh DEVICE_ID` with the ID of
   your own Syncthing on the server, then share the Org and Roam folders with
   the device it prints.
6. **Claude.** Settings → Connectors → Add custom connector →
   `https://emacs.thewilley.family/mcp`, and sign in with the password.

On every device that syncs these folders, add this to `.stignore`, so stray
editor files aren't synced even where emcp isn't running:

```
.#*
#*#
*~
```

## Development

```sh
# elisp
emacs -Q --batch -L . -l test/emcp-test.el -f ert-run-tests-batch-and-exit
# bridge: unit tests, plus end-to-end tests against a real daemon when emacs is on PATH
cd bridge && npm ci && npm test
# call a tool by hand
node bridge/dist/src/cli.js call --socket /path/to/server org_todos '{"state": "open"}'
```

The protocol between bridge and Emacs is one expression,
`(emcp-dispatch "TOOL" "BASE64-JSON")`, returning base64 JSON
`{"ok": true, "result": ...}` or `{"ok": false, "error": "..."}`.
