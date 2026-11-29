import { DatabaseSync } from 'node:sqlite';
import { createHash } from 'node:crypto';
import { mkdirSync } from 'node:fs';
import { dirname } from 'node:path';

export const sha256 = (value: string) => createHash('sha256').update(value).digest('hex');

/** OAuth clients, codes and tokens, in one SQLite file. Codes and tokens are stored hashed. */
export class Store {
  readonly db: DatabaseSync;

  constructor(path: string) {
    if (path !== ':memory:') mkdirSync(dirname(path), { recursive: true });
    this.db = new DatabaseSync(path);
    this.db.exec(`
      PRAGMA journal_mode = WAL;
      CREATE TABLE IF NOT EXISTS oauth_clients (client_id TEXT PRIMARY KEY, json TEXT NOT NULL);
      CREATE TABLE IF NOT EXISTS oauth_codes (
        code_hash TEXT PRIMARY KEY,
        client_id TEXT NOT NULL,
        challenge TEXT NOT NULL,
        redirect_uri TEXT NOT NULL,
        scopes TEXT NOT NULL,
        resource TEXT,
        expires_at INTEGER NOT NULL
      );
      CREATE TABLE IF NOT EXISTS oauth_tokens (
        token_hash TEXT PRIMARY KEY,
        kind TEXT NOT NULL,
        client_id TEXT NOT NULL,
        scopes TEXT NOT NULL,
        resource TEXT,
        expires_at INTEGER NOT NULL
      );
    `);
  }

  getClient(clientId: string): Record<string, unknown> | undefined {
    const row = this.db.prepare('SELECT json FROM oauth_clients WHERE client_id = ?').get(clientId) as
      | { json: string }
      | undefined;
    return row ? JSON.parse(row.json) : undefined;
  }

  putClient(client: { client_id: string }) {
    this.db
      .prepare('INSERT OR REPLACE INTO oauth_clients (client_id, json) VALUES (?, ?)')
      .run(client.client_id, JSON.stringify(client));
  }

  putCode(code: string, v: { clientId: string; challenge: string; redirectUri: string; scopes: string[]; resource?: string; ttlMs: number }) {
    this.db
      .prepare(
        'INSERT INTO oauth_codes (code_hash, client_id, challenge, redirect_uri, scopes, resource, expires_at) VALUES (?, ?, ?, ?, ?, ?, ?)',
      )
      .run(sha256(code), v.clientId, v.challenge, v.redirectUri, v.scopes.join(' '), v.resource ?? null, Date.now() + v.ttlMs);
  }

  getCode(code: string) {
    const row = this.db.prepare('SELECT * FROM oauth_codes WHERE code_hash = ?').get(sha256(code)) as
      | Record<string, string | number | null>
      | undefined;
    if (!row || Number(row.expires_at) < Date.now()) return undefined;
    return {
      clientId: String(row.client_id),
      challenge: String(row.challenge),
      redirectUri: String(row.redirect_uri),
      scopes: String(row.scopes).split(' ').filter(Boolean),
      resource: row.resource === null ? undefined : String(row.resource),
    };
  }

  deleteCode(code: string) {
    this.db.prepare('DELETE FROM oauth_codes WHERE code_hash = ?').run(sha256(code));
  }

  putToken(token: string, v: { kind: 'access' | 'refresh'; clientId: string; scopes: string[]; resource?: string; ttlMs: number }) {
    this.db
      .prepare(
        'INSERT INTO oauth_tokens (token_hash, kind, client_id, scopes, resource, expires_at) VALUES (?, ?, ?, ?, ?, ?)',
      )
      .run(sha256(token), v.kind, v.clientId, v.scopes.join(' '), v.resource ?? null, Date.now() + v.ttlMs);
  }

  getToken(token: string, kind: 'access' | 'refresh') {
    const row = this.db
      .prepare('SELECT * FROM oauth_tokens WHERE token_hash = ? AND kind = ?')
      .get(sha256(token), kind) as Record<string, string | number | null> | undefined;
    if (!row || Number(row.expires_at) < Date.now()) return undefined;
    return {
      clientId: String(row.client_id),
      scopes: String(row.scopes).split(' ').filter(Boolean),
      resource: row.resource === null ? undefined : String(row.resource),
      expiresAt: Number(row.expires_at),
    };
  }

  deleteToken(token: string) {
    this.db.prepare('DELETE FROM oauth_tokens WHERE token_hash = ?').run(sha256(token));
  }

  pruneExpired() {
    const t = Date.now();
    this.db.prepare('DELETE FROM oauth_codes WHERE expires_at < ?').run(t);
    this.db.prepare('DELETE FROM oauth_tokens WHERE expires_at < ?').run(t);
  }
}
