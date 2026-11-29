# Setting up emcp on Willey-Server (for Claude Code running as swilley)

You are setting up a claude.ai connector that lets Claude work in a headless
Emacs on this server. Another Claude Code session, running as the
unprivileged `claude` user, built and tested everything; it can't edit the
system config or reconfigure, which is why this falls to you. Read
`/home/claude/Projects/emcp/README.md` and
`/home/claude/Projects/emcp/deploy/guix-service.scm` before starting.

What gets set up:
- the user `emacs-mcp` (uid/gid 1002), home `/var/lib/emacs-mcp`
- `emacs-mcp-emacs`: headless Momomacs with the emcp package, socket
  `/var/lib/emacs-mcp/run/server`
- `syncthing-emacs-mcp`: that user's own Syncthing (GUI `127.0.0.1:8385`),
  which receives Samuel's Org and Roam folders from his Syncthing on this
  machine (`syncthing-swilley`)
- `emacs-mcp`: the MCP bridge in Docker on `127.0.0.1:8111`, behind nginx at
  `https://emacs.thewilley.family/mcp`, set up the same way as ont-sync
  (`nutrition.thewilley.family`)

## Ground rules

- **Ask Samuel before** pushing to GitHub, and before `guix system
  reconfigure`. Show him the config diff first.
- **Don't edit anything under `/home/claude`.** The system config references
  `/home/claude/Projects/emcp` (copied into the store at reconfigure time),
  so if something in it is wrong, stop and tell Samuel what and why. He'll
  pass it to the claude session.
- **No secrets in the chat.** The sign-in password should never appear in
  the conversation. A password hash is fine to handle.
- **sudo.** Check `sudo -n true`. If sudo needs a password, you can't answer
  it: put the root commands in a script and ask Samuel to run it in his own
  terminal with `sudo sh SCRIPT`.

## 0. Look first (read-only)

1. Find the system config and see how ont-sync was added (`grep -rn ont-sync`
   in the config directory). Note which modules are imported, how
   `certificate-configuration`s and the nginx server blocks are added, and
   the exact command Samuel uses to reconfigure (a script? flags? channels?).
   If it's unclear, ask him.
2. Check public DNS: `dig +short emacs.thewilley.family @1.1.1.1` (run it
   through `guix shell bind:utils` if `dig` isn't installed), and compare with
   `nutrition.thewilley.family`. The LAN resolver (AdGuard) answers every
   `*.thewilley.family` name, so only the public answer tells you anything.
   If the public record is missing, ask Samuel to add it the same way as
   nutrition's. claude.ai and certbot both need it.
3. Check Samuel's Syncthing for his Org and Roam folders:
   `syncthing cli config folders list`, then
   `syncthing cli config folders ID label get` and `... path get` for each ID.
   Note the IDs of the folders holding `~/Documents/Org` and `~/Documents/Roam`
   (or wherever he keeps them). If they aren't in Syncthing at all, ask him;
   he may need to share them from his laptop first.
4. Confirm the pieces exist:
   `git -C /home/claude/Projects/Momomacs log --oneline origin/main..emcp`
   should list 4 commits, and
   `ls /home/claude/Projects/emcp/bridge/dist/src/cli.js` should succeed.

## 1. Push the Momomacs branch (required)

On its first start, the server clones Momomacs from GitHub on the branch
`emcp`. The 4 commits there are needed for this to work at all: a manifest
that current Guix can build, and a settings fix so `emacs-no-x` gets through
init.

1. Find Samuel's own Momomacs clone (try `~/.emacs.d`, `~/.config/emacs`,
   `~/Projects/Momomacs`).
2. Run `git fetch /home/claude/Projects/Momomacs emcp:emcp`.
3. Summarize `git log -p main..emcp` for Samuel.
4. With his OK, run `git push -u origin emcp`.

If this machine can't push to `github.com/Momo-Softworks/Momomacs`
(`ssh -T git@github.com`), give Samuel the commands to run from a machine
that can:

```sh
git fetch ssh://willey-server/home/claude/Projects/Momomacs emcp:emcp
git push -u origin emcp
```

Publishing the emcp package itself (`chubbymomo/emcp.el`) is only needed for
laptops. Ask whether he wants it; skip it otherwise.

## 2. The sign-in password

Ask Samuel to run this in his own terminal, so the password stays out of the
chat, and paste only the hash it prints:

```sh
guix shell node -- node /home/claude/Projects/emcp/bridge/dist/src/cli.js hash-password
```

Then create `/docker/emacs-mcp/emacs-mcp.env`, owned by root with mode 600,
like `/docker/ont-sync/ont-sync.env`. Keep the single quotes; without them
docker compose reads each `$` in the hash as a variable:

```
PUBLIC_URL=https://emacs.thewilley.family/
OWNER_PASSWORD_HASH='scrypt$...$...'
```

## 3. System config

Mirror how ont-sync went in:

1. Bring in `deploy/guix-service.scm`: paste it, or copy it next to the
   config and `load` it. Add any of the modules its header lists that the
   config doesn't import yet.
2. Add `%emcp-services` to the services.
3. Add the `certificate-configuration` for `emacs.thewilley.family` (at the
   bottom of that file) next to the other certificates.
4. Add the server block in `deploy/nginx-emacs.conf` the way nutrition's
   block is added.
5. Watch the certificate order. nginx won't start with a server block whose
   certificate files don't exist yet. Do whatever was done for nutrition: for
   example, reconfigure with only the certificate first, obtain it, then add
   the server block and reconfigure again.
6. Run `guix system build` on the config (it doesn't activate anything) and
   fix any errors.
7. Show Samuel the diff. With his OK, reconfigure the way he normally does.
   Commit the config if it's in git and that's his habit.

## 4. Check the services

The first start of `emacs-mcp-emacs` downloads Momomacs' Guix profile, about
1.1 GB, and takes around 10 minutes. Elpaca also clones a few packages from
GitHub.

```sh
sudo herd status emacs-mcp-emacs syncthing-emacs-mcp emacs-mcp
sudo tail -n 50 /var/log/emacs-mcp-emacs.log      # ends with "Momomacs loaded in N seconds"
sudo docker logs emacs-mcp-app-1 2>&1 | tail      # "Emacs 31.1 with emcp 0.1.0; roots: org, roam, config, emacs"
wget -qO- https://emacs.thewilley.family/health   # {"ok":true,"emacs":true}
```

To call a tool directly:

```sh
sudo -u emacs-mcp env HOME=/var/lib/emacs-mcp guix shell node -- \
  node /home/claude/Projects/emcp/bridge/dist/src/cli.js call \
  --socket /var/lib/emacs-mcp/run/server emacs_status
```

`emacs_status` reports any init warnings. One about a missing
`lexical-binding` cookie in a Guix `subdirs.el` is harmless.

## 5. Sync the Org and Roam folders

1. Get Samuel's device ID: `syncthing cli show system | grep myID`.
2. Run the pairing script. It prints the new instance's device ID (call it
   EMCP_ID) and its GUI password; the GUI is only reachable from this
   machine.

   ```sh
   sudo sh /home/claude/Projects/emcp/deploy/syncthing-pair.sh SAMUEL_ID swilley
   ```

3. On the emacs-mcp side, add the folders explicitly, with the same folder IDs
   as on Samuel's side and the paths Momomacs expects. That makes the result
   independent of the folders' labels. The script's `st` function shows how to
   run its CLI: `sudo -u emacs-mcp env HOME=/var/lib/emacs-mcp BIN cli
   --gui-address=127.0.0.1:8385 --gui-apikey=KEY ...`, where KEY comes from
   `/var/lib/emacs-mcp/.local/state/syncthing/config.xml`.

   ```
   ... config folders add --id ORG_FOLDER_ID --label Org --path ~/Documents/Org
   ... config folders ORG_FOLDER_ID devices add --device-id SAMUEL_ID
   (same for Roam, with ~/Documents/Roam)
   ```

4. On Samuel's side, add the device and share both folders with it:

   ```sh
   syncthing cli config devices add --device-id EMCP_ID --name emacs-mcp
   syncthing cli config folders ORG_FOLDER_ID devices add --device-id EMCP_ID
   syncthing cli config folders ROAM_FOLDER_ID devices add --device-id EMCP_ID
   ```

5. After a minute, check that the files arrived
   (`sudo ls /var/lib/emacs-mcp/Documents/Org`) and that the `sync_status`
   tool shows both folders idle with Samuel's device connected.
6. Add these lines to `.stignore` in both folders, on Samuel's side and on the
   emacs-mcp side (each device keeps its own `.stignore`):

   ```
   .#*
   #*#
   *~
   ```

   Tell Samuel to add the same lines on his laptops and phone.

## 6. Hand back to Samuel

He adds the connector himself: claude.ai → Settings → Connectors → Add
custom connector → `https://emacs.thewilley.family/mcp`, then signs in with
his password. He may want destructive tools (`delete_file`,
`history_restore`, `org_delete_entry`, `emacs_restart`) set to "ask".

Finish with a short report:
- what was done
- anything skipped and why
- the emacs-mcp Syncthing device ID
- where to look if something breaks: the two logs and `herd status`
