import { existsSync } from 'node:fs';
import { tmpdir, userInfo } from 'node:os';
import { join } from 'node:path';
import type { EmacsTarget } from './emacs.js';

/**
 * Work out where the Emacs server is, from explicit settings or Emacs's
 * own defaults: $XDG_RUNTIME_DIR/emacs/server, then $TMPDIR/emacsUID/server
 * for sockets, and ~/.emacs.d/server/server for a TCP server file.
 */
export function resolveTarget(opts: { socket?: string; serverFile?: string; name?: string }): EmacsTarget {
  if (opts.socket) return { socket: opts.socket };
  if (opts.serverFile) return { serverFile: opts.serverFile };
  const name = opts.name ?? 'server';
  const candidates: EmacsTarget[] = [];
  if (process.platform !== 'win32') {
    if (process.env.XDG_RUNTIME_DIR) candidates.push({ socket: join(process.env.XDG_RUNTIME_DIR, 'emacs', name) });
    candidates.push({ socket: join(process.env.TMPDIR || tmpdir(), `emacs${userInfo().uid}`, name) });
    candidates.push({ socket: join('/tmp', `emacs${userInfo().uid}`, name) });
  }
  const home = process.env.HOME || process.env.APPDATA || userInfo().homedir;
  candidates.push({ serverFile: join(home, '.emacs.d', 'server', name) });
  if (process.env.APPDATA) candidates.push({ serverFile: join(process.env.APPDATA, '.emacs.d', 'server', name) });
  candidates.push({ serverFile: join(home, '.config', 'emacs', 'server', name) });
  return candidates.find((t) => existsSync('socket' in t ? t.socket : t.serverFile)) ?? candidates[0]!;
}

export function describeTarget(t: EmacsTarget): string {
  return 'socket' in t ? `socket ${t.socket}` : `server file ${t.serverFile}`;
}
