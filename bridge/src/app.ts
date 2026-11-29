import express, { type Request, type Response } from 'express';
import { mcpAuthRouter, getOAuthProtectedResourceMetadataUrl } from '@modelcontextprotocol/sdk/server/auth/router.js';
import { requireBearerAuth } from '@modelcontextprotocol/sdk/server/auth/middleware/bearerAuth.js';
import { StreamableHTTPServerTransport } from '@modelcontextprotocol/sdk/server/streamableHttp.js';
import { OwnerAuthProvider, SCOPES } from './auth.js';
import type { Store } from './db.js';
import type { Emcp } from './emacs.js';
import { buildMcpServer } from './mcp.js';

export interface AppConfig {
  publicUrl: URL;
  ownerPasswordHash: string;
  store: Store;
  emcp: Emcp;
  log?: (msg: string) => void;
  /** Largest MCP request body; write_file contents travel in it. */
  bodyLimit?: string;
}

export function createApp(cfg: AppConfig) {
  const log = cfg.log ?? ((m: string) => console.log(m));
  const app = express();
  app.set('trust proxy', 'loopback');
  app.disable('x-powered-by');

  const provider = new OwnerAuthProvider(cfg.store, cfg.ownerPasswordHash);
  const mcpUrl = new URL('/mcp', cfg.publicUrl);

  app.get('/health', async (_req, res) => {
    res.json({ ok: true, emacs: await cfg.emcp.alive() });
  });

  // ---- OAuth for the MCP client (claude.ai) ------------------------------
  app.use(
    mcpAuthRouter({
      provider,
      issuerUrl: cfg.publicUrl,
      resourceServerUrl: mcpUrl,
      scopesSupported: SCOPES,
      resourceName: 'Emacs',
    }),
  );
  app.post('/oauth/login', express.urlencoded({ extended: false, limit: '10kb' }), provider.handleLogin);

  // ---- MCP ---------------------------------------------------------------
  const bearer = requireBearerAuth({
    verifier: provider,
    resourceMetadataUrl: getOAuthProtectedResourceMetadataUrl(mcpUrl),
  });
  app.post('/mcp', bearer, express.json({ limit: cfg.bodyLimit ?? '20mb' }), async (req, res) => {
    const server = await buildMcpServer(cfg.emcp, log);
    const transport = new StreamableHTTPServerTransport({ sessionIdGenerator: undefined, enableJsonResponse: true });
    res.on('close', () => {
      void transport.close();
      void server.close();
    });
    try {
      await server.connect(transport);
      await transport.handleRequest(req, res, req.body);
    } catch (error) {
      log(`MCP request failed: ${(error as Error).stack ?? error}`);
      if (!res.headersSent) {
        res.status(500).json({ jsonrpc: '2.0', error: { code: -32603, message: 'Internal server error' }, id: null });
      }
    }
  });
  const notAllowed = (_req: Request, res: Response) => {
    res.status(405).set('Allow', 'POST').json({ jsonrpc: '2.0', error: { code: -32000, message: 'Method not allowed' }, id: null });
  };
  app.get('/mcp', bearer, notAllowed);
  app.delete('/mcp', bearer, notAllowed);

  return app;
}
