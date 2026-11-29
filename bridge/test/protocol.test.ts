import { test } from 'node:test';
import assert from 'node:assert/strict';
import { createServer, type Server } from 'node:net';
import { mkdtempSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { EmacsClient, EmacsError, Emcp, parseReply, quoteArg, unquoteArg, readServerFile } from '../src/emacs.js';

const socketDir = () => mkdtempSync(join(process.env.EMCP_TEST_SOCKET_DIR ?? tmpdir(), 'p-'));

/** A stand-in for the Emacs server: answers each request with REPLY(request). */
async function fakeEmacs(listenOn: string | number, reply: (request: string) => string | null): Promise<Server> {
  const server = createServer((sock) => {
    let buf = '';
    sock.on('data', (d) => {
      buf += d.toString('utf8');
      if (!buf.endsWith('\n')) return;
      const out = reply(buf);
      if (out === null) return; // never answer
      sock.end(out);
    });
  });
  await new Promise<void>((r) => server.listen(listenOn as never, r));
  return server;
}

test('arguments are quoted the way emacsclient does', () => {
  const s = '(foo "a b" -1 &x\nnext)';
  assert.equal(quoteArg(s), '(foo&_"a&_b"&_&-1&_&&x&nnext)');
  assert.equal(unquoteArg(quoteArg(s)), s);
  assert.equal(unquoteArg('&-x&_&&&n'), '-x &\n');
});

test('replies are parsed across -print-nonl chunks', () => {
  const r = parseReply('-emacs-pid 42\n-print "abc&_\n-print-nonl def"&n\n');
  assert.equal(r.pid, 42);
  assert.equal(r.print, '"abc def"\n');
  assert.equal(parseReply('-emacs-pid 1\n-error Wrong&_type&_argument&n\n').error, 'Wrong type argument\n');
});

test('the client sends a well-formed request and returns the printed value', async () => {
  const dir = socketDir();
  const path = join(dir, 's');
  let seen = '';
  const server = await fakeEmacs(path, (req) => {
    seen = req;
    return '-emacs-pid 7\n-print "ok"&n\n';
  });
  try {
    const client = new EmacsClient({ socket: path });
    assert.equal(await client.eval('(+ 1 2)'), '"ok"\n');
    assert.equal(seen, '-dir / -eval (+&_1&_2) \n');
  } finally {
    server.close();
    rmSync(dir, { recursive: true, force: true });
  }
});

test('lisp errors, timeouts and a missing server are told apart', async () => {
  const dir = socketDir();
  const path = join(dir, 's');
  const server = await fakeEmacs(path, (req) =>
    req.includes('hang') ? null : "-emacs-pid 7\n-error Symbol's&_function&_definition&_is&_void:&_emcp&-dispatch&n\n",
  );
  try {
    const client = new EmacsClient({ socket: path }, 300);
    await assert.rejects(client.eval('(hang)'), (e: EmacsError) => e.kind === 'timeout');
    await assert.rejects(new Emcp(client).call('org_todos'), (e: EmacsError) => e.kind === 'missing');
    await assert.rejects(new EmacsClient({ socket: join(dir, 'nope') }).eval('1'), (e: EmacsError) => e.kind === 'unavailable');
    assert.deepEqual(await new Emcp(client).call('bad name"'), { ok: false, error: 'Invalid tool name "bad name\\""' });
  } finally {
    server.close();
    rmSync(dir, { recursive: true, force: true });
  }
});

test('calls are serialized, and a TCP server file with an auth key works', async () => {
  const dir = socketDir();
  let active = 0;
  let maxActive = 0;
  const requests: string[] = [];
  const server = createServer((sock) => {
    active++;
    maxActive = Math.max(maxActive, active);
    sock.on('data', (d) => {
      requests.push(d.toString());
      const payload = Buffer.from(JSON.stringify({ ok: true, result: requests.length })).toString('base64');
      setTimeout(() => {
        active--;
        sock.end(`-emacs-pid 1\n-print "${payload}"&n\n`);
      }, 20);
    });
  });
  await new Promise<void>((r) => server.listen(0, '127.0.0.1', r));
  const port = (server.address() as { port: number }).port;
  const file = join(dir, 'server');
  writeFileSync(file, `127.0.0.1:${port} 4242\nSECRETKEY123`);
  try {
    assert.deepEqual(readServerFile(file), { host: '127.0.0.1', port, key: 'SECRETKEY123' });
    const emcp = new Emcp(new EmacsClient({ serverFile: file }));
    const replies = await Promise.all([1, 2, 3].map(() => emcp.call('org_todos', { state: 'open' })));
    assert.deepEqual(replies.map((r) => r.result), [1, 2, 3]);
    assert.equal(maxActive, 1);
    assert.match(requests[0]!, /^-auth SECRETKEY123 -dir \/ -eval \(emcp&-dispatch&_"org_todos"&_"[A-Za-z0-9+/=]+"\) \n$/);
    const b64 = /"([A-Za-z0-9+/=]+)"\) \n$/.exec(requests[0]!)![1]!;
    assert.deepEqual(JSON.parse(Buffer.from(b64, 'base64').toString()), { state: 'open' });
  } finally {
    server.close();
    rmSync(dir, { recursive: true, force: true });
  }
});
