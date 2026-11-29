import { Server } from '@modelcontextprotocol/sdk/server/index.js';
import { CallToolRequestSchema, ListToolsRequestSchema, type CallToolResult } from '@modelcontextprotocol/sdk/types.js';
import { EmacsError, type Emcp } from './emacs.js';

export const VERSION = '0.1.0';

const FALLBACK_INSTRUCTIONS =
  'This server works in a live Emacs through the emcp package. Files are addressed as ROOT/RELATIVE-PATH; emacs_status lists the roots.';

function explain(e: unknown): string {
  if (e instanceof EmacsError) {
    if (e.kind === 'unavailable') return `Emacs isn't reachable right now (it may be restarting): ${e.message}`;
    return e.message;
  }
  return e instanceof Error ? e.message : String(e);
}

/**
 * An MCP server whose tools are whatever the emcp package in Emacs
 * registers. Tool schemas and annotations pass through unchanged.
 */
export async function buildMcpServer(emcp: Emcp, log: (msg: string) => void = () => {}): Promise<Server> {
  const info = await emcp.info().catch(() => undefined);
  const server = new Server(
    { name: 'emacs', title: 'Emacs', version: VERSION },
    { capabilities: { tools: {} }, instructions: info?.instructions ?? FALLBACK_INSTRUCTIONS },
  );

  server.setRequestHandler(ListToolsRequestSchema, async () => {
    try {
      return { tools: await emcp.tools() };
    } catch (e) {
      log(`tools/list failed: ${explain(e)}`);
      throw new Error(explain(e));
    }
  });

  server.setRequestHandler(CallToolRequestSchema, async (req): Promise<CallToolResult> => {
    const { name, arguments: args } = req.params;
    const started = Date.now();
    try {
      const reply = await emcp.call(name, args ?? {});
      log(`${name} ${reply.ok ? 'ok' : 'error'} ${Date.now() - started} ms`);
      if (!reply.ok) return { isError: true, content: [{ type: 'text', text: reply.error ?? 'The tool failed' }] };
      const text = typeof reply.result === 'string' ? reply.result : JSON.stringify(reply.result);
      return { content: [{ type: 'text', text }] };
    } catch (e) {
      log(`${name} failed: ${explain(e)}`);
      return { isError: true, content: [{ type: 'text', text: explain(e) }] };
    }
  });

  return server;
}
