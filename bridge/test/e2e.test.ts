// End-to-end: a real Emacs daemon with emcp, the HTTP bridge with OAuth, and stdio mode.
// Needs emacs (and git) on PATH; skipped otherwise.
import { test, before, after } from 'node:test';
import assert from 'node:assert/strict';
import { spawn, spawnSync, type ChildProcess } from 'node:child_process';
import { createHash, randomBytes } from 'node:crypto';
import { existsSync, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import type { AddressInfo } from 'node:net';
import type { Server } from 'node:http';
import { tmpdir } from 'node:os';
import { dirname, join, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';
import { createApp } from '../src/app.js';
import { hashPassword } from '../src/auth.js';
import { Store } from '../src/db.js';
import { EmacsClient, Emcp } from '../src/emacs.js';

const here = dirname(fileURLToPath(import.meta.url));
const bridgeDir = resolve(here, '..', '..');
const repo = resolve(bridgeDir, '..');
const haveEmacs = spawnSync('emacs', ['--version']).status === 0;
const PASSWORD = 'correct horse battery staple';

let root = '';
let socketDir = '';
let socket = '';
let daemon: ChildProcess | undefined;
let server: Server;
let base = '';
let emcp: Emcp;

before(async () => {
  if (!haveEmacs) return;
  root = mkdtempSync(join(tmpdir(), 'emcp-e2e-'));
  socketDir = mkdtempSync(join(process.env.EMCP_TEST_SOCKET_DIR ?? tmpdir(), 'e-'));
  socket = join(socketDir, 'server');
  mkdirSync(join(root, 'Org', 'GTD'), { recursive: true });
  mkdirSync(join(root, 'Roam'), { recursive: true });
  mkdirSync(join(root, 'home'), { recursive: true });
  writeFileSync(join(root, 'Org', 'GTD', 'tasks.org'), '* Tasks\n** TODO Call the bank :phone:\n** DONE Done already\n');
  daemon = spawn('emacs', ['-Q', `--fg-daemon=${socket}`, '-L', repo, '-l', join(repo, 'test', 'daemon-init.el')], {
    env: { ...process.env, HOME: join(root, 'home'), EMCP_TEST_ROOT: root },
    stdio: 'ignore',
  });
  for (let i = 0; i < 100 && !existsSync(socket); i++) await new Promise((r) => setTimeout(r, 100));
  emcp = new Emcp(new EmacsClient({ socket }), 0);
  for (let i = 0; i < 50 && !(await emcp.alive()); i++) await new Promise((r) => setTimeout(r, 100));

  const store = new Store(':memory:');
  const probe = createApp({ publicUrl: new URL('http://127.0.0.1/'), ownerPasswordHash: hashPassword(PASSWORD), store, emcp, log: () => {} });
  server = probe.listen(0, '127.0.0.1');
  await new Promise((r) => server.once('listening', r));
  const port = (server.address() as AddressInfo).port;
  server.close();
  base = `http://127.0.0.1:${port}`;
  const app = createApp({ publicUrl: new URL(base + '/'), ownerPasswordHash: hashPassword(PASSWORD), store, emcp, log: () => {} });
  server = app.listen(port, '127.0.0.1');
  await new Promise((r) => server.once('listening', r));
});

after(async () => {
  if (!haveEmacs) return;
  server?.close();
  await new EmacsClient({ socket }).eval('(kill-emacs)').catch(() => undefined);
  daemon?.kill();
  rmSync(root, { recursive: true, force: true });
  rmSync(socketDir, { recursive: true, force: true });
});

let accessToken = '';
let rpcId = 1;
async function rpc(method: string, params: Record<string, unknown> = {}) {
  const res = await fetch(base + '/mcp', {
    method: 'POST',
    headers: {
      Authorization: `Bearer ${accessToken}`,
      'Content-Type': 'application/json',
      Accept: 'application/json, text/event-stream',
      'MCP-Protocol-Version': '2025-06-18',
    },
    body: JSON.stringify({ jsonrpc: '2.0', id: rpcId++, method, params }),
  });
  assert.equal(res.status, 200, await res.clone().text());
  return (await res.json()) as any;
}
const call = async (name: string, args: Record<string, unknown> = {}) => {
  const r = await rpc('tools/call', { name, arguments: args });
  const text = r.result.content[0].text as string;
  return { isError: Boolean(r.result.isError), text, data: (() => { try { return JSON.parse(text); } catch { return undefined; } })() };
};

test('health reports whether Emacs answers', { skip: !haveEmacs }, async () => {
  assert.deepEqual(await (await fetch(base + '/health')).json(), { ok: true, emacs: true });
});

test('MCP requires OAuth; register, sign in with PKCE, refresh', { skip: !haveEmacs }, async () => {
  const anon = await fetch(base + '/mcp', { method: 'POST', headers: { 'Content-Type': 'application/json' }, body: '{}' });
  assert.equal(anon.status, 401);
  assert.match(anon.headers.get('www-authenticate') ?? '', /resource_metadata=/);

  const redirectUri = 'https://claude.ai/api/mcp/auth_callback';
  const reg = await (await fetch(base + '/register', {
    method: 'POST',
    headers: { 'Content-Type': 'application/json' },
    body: JSON.stringify({ client_name: 'Claude', redirect_uris: [redirectUri], token_endpoint_auth_method: 'none', grant_types: ['authorization_code', 'refresh_token'], response_types: ['code'] }),
  })).json();
  const verifier = randomBytes(32).toString('base64url');
  const challenge = createHash('sha256').update(verifier).digest('base64url');
  const authUrl = new URL(base + '/authorize');
  for (const [k, v] of Object.entries({ response_type: 'code', client_id: reg.client_id, redirect_uri: redirectUri, code_challenge: challenge, code_challenge_method: 'S256', state: 's1' })) authUrl.searchParams.set(k, v);
  const page = await (await fetch(authUrl)).text();
  assert.match(page, /Connect to your Emacs/);
  const requestId = /name="request" value="([^"]+)"/.exec(page)![1]!;
  assert.equal((await fetch(base + '/oauth/login', { method: 'POST', body: new URLSearchParams({ request: requestId, password: 'wrong' }), redirect: 'manual' })).status, 401);
  const ok = await fetch(base + '/oauth/login', { method: 'POST', body: new URLSearchParams({ request: requestId, password: PASSWORD }), redirect: 'manual' });
  assert.equal(ok.status, 302);
  const code = new URL(ok.headers.get('location')!).searchParams.get('code')!;
  const tokens = await (await fetch(base + '/token', { method: 'POST', body: new URLSearchParams({ grant_type: 'authorization_code', code, client_id: reg.client_id, code_verifier: verifier, redirect_uri: redirectUri }) })).json();
  assert.ok(tokens.access_token && tokens.refresh_token);
  const refreshed = await (await fetch(base + '/token', { method: 'POST', body: new URLSearchParams({ grant_type: 'refresh_token', refresh_token: tokens.refresh_token, client_id: reg.client_id }) })).json();
  assert.ok(refreshed.access_token);
  accessToken = refreshed.access_token;
});

test('tools come from Emacs and calls reach it', { skip: !haveEmacs }, async () => {
  const init = await rpc('initialize', { protocolVersion: '2025-06-18', capabilities: {}, clientInfo: { name: 'test', version: '1' } });
  assert.equal(init.result.serverInfo.name, 'emacs');
  assert.match(init.result.instructions, /ROOT\/RELATIVE-PATH/);
  const tools = (await rpc('tools/list')).result.tools as { name: string; inputSchema: any; annotations: any }[];
  const names = tools.map((t) => t.name);
  for (const n of ['org_todos', 'org_capture', 'org_update_entry', 'write_file', 'history_restore', 'sync_status']) assert.ok(names.includes(n), n);
  assert.ok(!names.includes('eval_elisp'));
  const capture = tools.find((t) => t.name === 'org_capture')!;
  assert.deepEqual(capture.inputSchema.required, ['title']);
  assert.equal(tools.find((t) => t.name === 'delete_file')!.annotations.destructiveHint, true);

  const todos = await call('org_todos');
  assert.equal(todos.isError, false);
  assert.deepEqual(todos.data.entries.map((e: any) => e.title), ['Call the bank']);

  const captured = await call('org_capture', { title: 'Écrire à Zoë — “quotes” & ampersands', tags: ['home'] });
  assert.equal(captured.data.todo, 'TODO');
  assert.deepEqual(captured.data.olp, ['Tasks', 'Écrire à Zoë — “quotes” & ampersands']);
  assert.match(readFileSync(join(root, 'Org', 'GTD', 'tasks.org'), 'utf8'), /\*\* TODO Écrire à Zoë — “quotes” & ampersands +:home:/);

  const big = 'line\n'.repeat(50_000);
  assert.equal((await call('write_file', { path: 'org/big.txt', content: big })).isError, false);
  assert.equal(readFileSync(join(root, 'Org', 'big.txt'), 'utf8'), big);

  const bad = await call('read_file', { path: '../etc/passwd' });
  assert.equal(bad.isError, true);
  assert.match(bad.text, /Unknown root|leaves its root/);
  const unknown = await call('no_such_tool');
  assert.equal(unknown.isError, true);

  const log = await call('history_log');
  assert.match(log.data.snapshots[0].message, /^emcp: write_file org\/big.txt/);
});

test('stdio mode serves the same tools', { skip: !haveEmacs }, async () => {
  const child = spawn(process.execPath, [join(bridgeDir, 'dist', 'src', 'stdio.js'), '--socket', socket], { stdio: ['pipe', 'pipe', 'pipe'] });
  const lines: any[] = [];
  let buf = '';
  child.stdout.on('data', (d) => {
    buf += d.toString();
    let i;
    while ((i = buf.indexOf('\n')) >= 0) {
      lines.push(JSON.parse(buf.slice(0, i)));
      buf = buf.slice(i + 1);
    }
  });
  const send = (msg: object) => child.stdin.write(JSON.stringify(msg) + '\n');
  const waitFor = async (id: number) => {
    for (let i = 0; i < 100; i++) {
      const hit = lines.find((l) => l.id === id);
      if (hit) return hit;
      await new Promise((r) => setTimeout(r, 50));
    }
    throw new Error(`no reply to ${id}`);
  };
  try {
    send({ jsonrpc: '2.0', id: 1, method: 'initialize', params: { protocolVersion: '2025-06-18', capabilities: {}, clientInfo: { name: 't', version: '1' } } });
    assert.equal((await waitFor(1)).result.serverInfo.name, 'emacs');
    send({ jsonrpc: '2.0', method: 'notifications/initialized' });
    send({ jsonrpc: '2.0', id: 2, method: 'tools/call', params: { name: 'org_todos', arguments: { state: 'done' } } });
    const reply = await waitFor(2);
    assert.deepEqual(JSON.parse(reply.result.content[0].text).entries.map((e: any) => e.title), ['Done already']);
  } finally {
    child.kill();
  }
});
