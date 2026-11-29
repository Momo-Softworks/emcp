#!/usr/bin/env node
// stdio mode: for an MCP client on the same machine as Emacs (Claude Code, Claude Desktop).
//   node dist/src/stdio.js [--socket PATH | --server-file PATH | --server-name NAME]
import { parseArgs } from 'node:util';
import { StdioServerTransport } from '@modelcontextprotocol/sdk/server/stdio.js';
import { EmacsClient, Emcp } from './emacs.js';
import { buildMcpServer } from './mcp.js';
import { describeTarget, resolveTarget } from './target.js';

const { values } = parseArgs({
  options: {
    socket: { type: 'string' },
    'server-file': { type: 'string' },
    'server-name': { type: 'string' },
    timeout: { type: 'string' },
  },
});

const target = resolveTarget({
  socket: values.socket ?? process.env.EMACS_SOCKET,
  serverFile: values['server-file'] ?? process.env.EMACS_SERVER_FILE,
  name: values['server-name'],
});
const emcp = new Emcp(new EmacsClient(target, Number(values.timeout ?? 45_000)));
// stdout carries the protocol; everything else goes to stderr.
const log = (m: string) => process.stderr.write(`emcp: ${m}\n`);
log(`using Emacs at ${describeTarget(target)}`);
const server = await buildMcpServer(emcp, log);
await server.connect(new StdioServerTransport());
