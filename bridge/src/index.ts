// HTTP mode: an OAuth-protected MCP endpoint for claude.ai and other remote clients.
import { join } from 'node:path';
import { createApp } from './app.js';
import { Store } from './db.js';
import { EmacsClient, Emcp } from './emacs.js';
import { describeTarget, resolveTarget } from './target.js';

function required(name: string): string {
  const v = process.env[name];
  if (!v) {
    console.error(`${name} is not set; see README.md`);
    process.exit(1);
  }
  return v;
}

const publicUrl = new URL(required('PUBLIC_URL'));
const target = resolveTarget({
  socket: process.env.EMACS_SOCKET || undefined,
  serverFile: process.env.EMACS_SERVER_FILE || undefined,
});
const emcp = new Emcp(new EmacsClient(target, Number(process.env.EMACS_TIMEOUT_MS ?? 45_000)));
const store = new Store(join(process.env.DATA_DIR ?? './data', 'emcp-bridge.sqlite'));

const app = createApp({ publicUrl, ownerPasswordHash: required('OWNER_PASSWORD_HASH'), store, emcp });
setInterval(() => store.pruneExpired(), 60 * 60 * 1000).unref();

const port = Number(process.env.PORT ?? 8111);
const host = process.env.HOST ?? '127.0.0.1';
app.listen(port, host, async () => {
  console.log(`emcp bridge on http://${host}:${port}, public ${publicUrl.href}, Emacs at ${describeTarget(target)}`);
  try {
    const info = await emcp.info();
    console.log(`Emacs ${info.emacs} with emcp ${info.version}; roots: ${info.roots.map((r) => r.name).join(', ')}`);
  } catch (e) {
    console.log(`Emacs not reachable yet: ${(e as Error).message}`);
  }
});
