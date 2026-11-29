// node dist/src/cli.js hash-password
// node dist/src/cli.js call [--socket PATH | --server-file PATH] TOOL ['{"json": "args"}']
import { parseArgs } from 'node:util';
import { createInterface } from 'node:readline/promises';
import { hashPassword } from './auth.js';
import { EmacsClient, Emcp } from './emacs.js';
import { resolveTarget } from './target.js';

const { values, positionals } = parseArgs({
  allowPositionals: true,
  options: { socket: { type: 'string' }, 'server-file': { type: 'string' } },
});
const [command, ...rest] = positionals;

if (command === 'hash-password') {
  const rl = createInterface({ input: process.stdin, output: process.stderr });
  const pw = await rl.question('Password for the Claude sign-in page: ');
  rl.close();
  if (pw.length < 12) {
    console.error('Use at least 12 characters.');
    process.exit(1);
  }
  console.log(hashPassword(pw));
} else if (command === 'call' && rest[0]) {
  const target = resolveTarget({
    socket: values.socket ?? process.env.EMACS_SOCKET,
    serverFile: values['server-file'] ?? process.env.EMACS_SERVER_FILE,
  });
  const emcp = new Emcp(new EmacsClient(target));
  try {
    const reply = await emcp.call(rest[0], rest[1] ? JSON.parse(rest[1]) : {});
    console.log(JSON.stringify(reply, null, 2));
    process.exit(reply.ok ? 0 : 2);
  } catch (e) {
    console.error((e as Error).message);
    process.exit(3);
  }
} else {
  console.error("usage: node dist/src/cli.js hash-password\n       node dist/src/cli.js call [--socket PATH] TOOL ['{...}']");
  process.exit(1);
}
