import { randomBytes, randomUUID, scryptSync, timingSafeEqual } from 'node:crypto';
import type { Request, Response } from 'express';
import type { AuthorizationParams, OAuthServerProvider } from '@modelcontextprotocol/sdk/server/auth/provider.js';
import type { OAuthRegisteredClientsStore } from '@modelcontextprotocol/sdk/server/auth/clients.js';
import type { AuthInfo } from '@modelcontextprotocol/sdk/server/auth/types.js';
import type {
  OAuthClientInformationFull,
  OAuthTokenRevocationRequest,
  OAuthTokens,
} from '@modelcontextprotocol/sdk/shared/auth.js';
import { InvalidGrantError, InvalidTokenError } from '@modelcontextprotocol/sdk/server/auth/errors.js';
import type { Store } from './db.js';

const ACCESS_TTL_MS = 60 * 60 * 1000;
const REFRESH_TTL_MS = 90 * 24 * 60 * 60 * 1000;
const CODE_TTL_MS = 5 * 60 * 1000;
const PENDING_TTL_MS = 10 * 60 * 1000;
const MAX_FAILURES = 5;
const LOCKOUT_MS = 15 * 60 * 1000;

export const SCOPES = ['emacs.read', 'emacs.write'];

const token = () => randomBytes(32).toString('base64url');

/** "scrypt$<salt>$<hash>" for OWNER_PASSWORD_HASH; see `npm run hash-password`. */
export function hashPassword(password: string): string {
  const salt = randomBytes(16).toString('base64url');
  return `scrypt$${salt}$${scryptSync(password, salt, 32).toString('base64url')}`;
}

export function verifyPassword(password: string, stored: string): boolean {
  const [scheme, salt, hash] = stored.split('$');
  if (scheme !== 'scrypt' || !salt || !hash) return false;
  const expected = Buffer.from(hash, 'base64url');
  const actual = scryptSync(password, salt, expected.length);
  return timingSafeEqual(actual, expected);
}

/** Constant-time comparison for bearer secrets of any length. */
export function secretEquals(a: string, b: string): boolean {
  const x = Buffer.from(a);
  const y = Buffer.from(b);
  return x.length === y.length && timingSafeEqual(x, y);
}

interface Pending {
  client: OAuthClientInformationFull;
  params: AuthorizationParams;
  expiresAt: number;
}

/**
 * A single-owner OAuth 2.1 authorization server for the MCP endpoint:
 * dynamic client registration (claude.ai registers itself), authorization
 * code with PKCE (validated by the SDK), a password page as the only login,
 * rotating refresh tokens. Codes and tokens are stored hashed.
 */
export class OwnerAuthProvider implements OAuthServerProvider {
  private readonly pending = new Map<string, Pending>();
  private readonly failures = new Map<string, { count: number; since: number }>();

  constructor(
    private readonly store: Store,
    private readonly passwordHash: string,
    private readonly loginPath = '/oauth/login',
  ) {}

  get clientsStore(): OAuthRegisteredClientsStore {
    return {
      getClient: (clientId) => this.store.getClient(clientId) as OAuthClientInformationFull | undefined,
      registerClient: (client) => {
        const full = {
          ...client,
          client_id: (client as Partial<OAuthClientInformationFull>).client_id ?? randomUUID(),
          client_id_issued_at: Math.floor(Date.now() / 1000),
        } as OAuthClientInformationFull;
        this.store.putClient(full);
        return full;
      },
    };
  }

  async authorize(client: OAuthClientInformationFull, params: AuthorizationParams, res: Response): Promise<void> {
    const id = token();
    this.pending.set(id, { client, params, expiresAt: Date.now() + PENDING_TTL_MS });
    res.status(200).type('html').send(loginPage(id, client.client_name ?? 'An MCP client', this.loginPath));
  }

  /** POST handler for the login form. */
  handleLogin = (req: Request, res: Response) => {
    const ip = req.ip ?? 'unknown';
    const id = String(req.body?.request ?? '');
    const pending = this.pending.get(id);
    if (!pending || pending.expiresAt < Date.now()) {
      this.pending.delete(id);
      res.status(400).type('html').send(messagePage('This sign-in link expired. Start the connection again from Claude.'));
      return;
    }
    const f = this.failures.get(ip);
    if (f && f.count >= MAX_FAILURES && Date.now() - f.since < LOCKOUT_MS) {
      res.status(429).type('html').send(messagePage('Too many wrong passwords. Try again in 15 minutes.'));
      return;
    }
    if (!verifyPassword(String(req.body?.password ?? ''), this.passwordHash)) {
      const entry = f && Date.now() - f.since < LOCKOUT_MS ? f : { count: 0, since: Date.now() };
      entry.count++;
      this.failures.set(ip, entry);
      res.status(401).type('html').send(loginPage(id, pending.client.client_name ?? 'An MCP client', this.loginPath, true));
      return;
    }
    this.failures.delete(ip);
    this.pending.delete(id);
    const code = token();
    this.store.putCode(code, {
      clientId: pending.client.client_id,
      challenge: pending.params.codeChallenge,
      redirectUri: pending.params.redirectUri,
      scopes: pending.params.scopes?.length ? pending.params.scopes : SCOPES,
      resource: pending.params.resource?.href,
      ttlMs: CODE_TTL_MS,
    });
    const target = new URL(pending.params.redirectUri);
    target.searchParams.set('code', code);
    if (pending.params.state !== undefined) target.searchParams.set('state', pending.params.state);
    res.redirect(302, target.href);
  };

  async challengeForAuthorizationCode(_client: OAuthClientInformationFull, code: string): Promise<string> {
    const stored = this.store.getCode(code);
    if (!stored) throw new InvalidGrantError('Invalid or expired authorization code');
    return stored.challenge;
  }

  async exchangeAuthorizationCode(
    client: OAuthClientInformationFull,
    code: string,
    _verifier?: string,
    redirectUri?: string,
  ): Promise<OAuthTokens> {
    const stored = this.store.getCode(code);
    this.store.deleteCode(code);
    if (!stored || stored.clientId !== client.client_id) throw new InvalidGrantError('Invalid authorization code');
    if (redirectUri && redirectUri !== stored.redirectUri) throw new InvalidGrantError('redirect_uri mismatch');
    return this.issue(client.client_id, stored.scopes, stored.resource);
  }

  async exchangeRefreshToken(client: OAuthClientInformationFull, refreshToken: string): Promise<OAuthTokens> {
    const stored = this.store.getToken(refreshToken, 'refresh');
    if (!stored || stored.clientId !== client.client_id) throw new InvalidGrantError('Invalid refresh token');
    this.store.deleteToken(refreshToken);
    return this.issue(client.client_id, stored.scopes, stored.resource);
  }

  async verifyAccessToken(accessToken: string): Promise<AuthInfo> {
    const stored = this.store.getToken(accessToken, 'access');
    if (!stored) throw new InvalidTokenError('Invalid or expired access token');
    return {
      token: accessToken,
      clientId: stored.clientId,
      scopes: stored.scopes,
      expiresAt: Math.floor(stored.expiresAt / 1000),
      resource: stored.resource ? new URL(stored.resource) : undefined,
    };
  }

  async revokeToken(_client: OAuthClientInformationFull, request: OAuthTokenRevocationRequest): Promise<void> {
    this.store.deleteToken(request.token);
  }

  private issue(clientId: string, scopes: string[], resource?: string): OAuthTokens {
    const access = token();
    const refresh = token();
    this.store.putToken(access, { kind: 'access', clientId, scopes, resource, ttlMs: ACCESS_TTL_MS });
    this.store.putToken(refresh, { kind: 'refresh', clientId, scopes, resource, ttlMs: REFRESH_TTL_MS });
    return {
      access_token: access,
      token_type: 'bearer',
      expires_in: ACCESS_TTL_MS / 1000,
      refresh_token: refresh,
      scope: scopes.join(' '),
    };
  }
}

const escapeHtml = (s: string) =>
  s.replace(/[&<>"']/g, (c) => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;' })[c]!);

const STYLE = `body{font-family:system-ui,sans-serif;max-width:26rem;margin:4rem auto;padding:0 1rem;color:#222}
h1{font-size:1.3rem}input{width:100%;padding:.6rem;font-size:1rem;box-sizing:border-box;margin:.5rem 0}
button{padding:.6rem 1.2rem;font-size:1rem}.err{color:#b00020}`;

function loginPage(requestId: string, clientName: string, action: string, failed = false): string {
  return `<!doctype html><html><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">
<title>Emacs sign-in</title><style>${STYLE}</style></head><body>
<h1>Connect to your Emacs</h1>
<p><strong>${escapeHtml(clientName)}</strong> wants to read and edit your Org files, notes and other files in your Emacs.</p>
${failed ? '<p class="err">Wrong password.</p>' : ''}
<form method="post" action="${escapeHtml(action)}">
<input type="hidden" name="request" value="${escapeHtml(requestId)}">
<label>Password<input type="password" name="password" autocomplete="current-password" autofocus required></label>
<button type="submit">Allow</button></form></body></html>`;
}

function messagePage(message: string): string {
  return `<!doctype html><html><head><meta charset="utf-8"><title>Emacs</title><style>${STYLE}</style></head><body><p>${escapeHtml(message)}</p></body></html>`;
}
