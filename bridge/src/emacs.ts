import { createConnection, type Socket } from 'node:net';
import { readFileSync } from 'node:fs';

/**
 * Where the Emacs server listens: a unix socket (the default on Linux and
 * macOS), or a TCP server described by Emacs's server file (Windows, or
 * `server-use-tcp`), which holds "HOST:PORT PID" and an auth key.
 */
export type EmacsTarget = { socket: string } | { serverFile: string };

export type EmacsErrorKind = 'unavailable' | 'timeout' | 'lisp' | 'missing' | 'protocol';

export class EmacsError extends Error {
  constructor(
    readonly kind: EmacsErrorKind,
    message: string,
  ) {
    super(message);
    this.name = 'EmacsError';
  }
}

// The emacsclient wire format quotes '&', '-', newline and space.
const QUOTES: Record<string, string> = { '&': '&&', '-': '&-', '\n': '&n', ' ': '&_' };
export const quoteArg = (s: string) => s.replace(/[-&\n ]/g, (c) => QUOTES[c]!);
export const unquoteArg = (s: string) =>
  s.replace(/&(.)/gs, (_m, c: string) => (c === '&' ? '&' : c === '-' ? '-' : c === 'n' ? '\n' : ' '));

/** Collect the printed value and any error from a server reply. */
export function parseReply(raw: string): { print?: string; error?: string; pid?: number } {
  const out: { print?: string; error?: string; pid?: number } = {};
  for (const line of raw.split('\n')) {
    if (!line) continue;
    const space = line.indexOf(' ');
    const command = space < 0 ? line : line.slice(0, space);
    const arg = space < 0 ? '' : line.slice(space + 1);
    if (command === '-print' || command === '-print-nonl') out.print = (out.print ?? '') + unquoteArg(arg);
    else if (command === '-error') out.error = (out.error ?? '') + unquoteArg(arg);
    else if (command === '-emacs-pid') out.pid = Number(arg);
  }
  return out;
}

export function readServerFile(path: string): { host: string; port: number; key: string } {
  const text = readFileSync(path, 'utf8');
  const m = /^([^\s:]+):(\d+)\s+\d+\s*\r?\n(\S+)/.exec(text);
  if (!m) throw new EmacsError('unavailable', `Can't read the Emacs server file ${path}`);
  return { host: m[1]!, port: Number(m[2]), key: m[3]! };
}

/** Talks to an Emacs server the way emacsclient --eval does, one request at a time. */
export class EmacsClient {
  private queue: Promise<unknown> = Promise.resolve();

  constructor(
    readonly target: EmacsTarget,
    readonly timeoutMs = 45_000,
  ) {}

  /** Evaluate EXPR (Lisp source) and resolve with what Emacs printed. */
  eval(expr: string): Promise<string> {
    const run = () => this.evalOnce(expr);
    const result = this.queue.then(run, run);
    this.queue = result.catch(() => undefined);
    return result;
  }

  private evalOnce(expr: string): Promise<string> {
    return new Promise((resolve, reject) => {
      let socket: Socket;
      let auth = '';
      try {
        if ('socket' in this.target) {
          socket = createConnection({ path: this.target.socket });
        } else {
          const { host, port, key } = readServerFile(this.target.serverFile);
          auth = `-auth ${key} `;
          socket = createConnection({ host, port });
        }
      } catch (e) {
        reject(e instanceof EmacsError ? e : new EmacsError('unavailable', String(e)));
        return;
      }
      const chunks: Buffer[] = [];
      let settled = false;
      const finish = (fn: () => void) => {
        if (settled) return;
        settled = true;
        clearTimeout(timer);
        fn();
      };
      const timer = setTimeout(() => {
        socket.destroy();
        finish(() => reject(new EmacsError('timeout', `Emacs did not answer within ${Math.round(this.timeoutMs / 1000)} s`)));
      }, this.timeoutMs);
      // Every argument is followed by a space, including the last.
      socket.on('connect', () => socket.write(`${auth}-dir ${quoteArg('/')} -eval ${quoteArg(expr)} \n`));
      socket.on('data', (d) => chunks.push(typeof d === 'string' ? Buffer.from(d) : d));
      socket.on('error', (e: NodeJS.ErrnoException) => {
        const down = ['ENOENT', 'ECONNREFUSED', 'ECONNRESET', 'EACCES'].includes(e.code ?? '');
        finish(() => reject(new EmacsError(down ? 'unavailable' : 'protocol', `Can't reach Emacs: ${e.message}`)));
      });
      socket.on('close', () => {
        finish(() => {
          const { print, error } = parseReply(Buffer.concat(chunks).toString('utf8'));
          if (error !== undefined) reject(new EmacsError('lisp', error.trim()));
          else if (print === undefined) reject(new EmacsError('protocol', 'Emacs closed the connection without answering'));
          else resolve(print);
        });
      });
    });
  }
}

export interface ToolReply {
  ok: boolean;
  result?: unknown;
  error?: string;
}

export interface McpTool {
  name: string;
  title?: string;
  description?: string;
  inputSchema: { type: 'object'; [k: string]: unknown };
  annotations?: Record<string, unknown>;
}

export interface ServerInfo {
  name: string;
  version: string;
  emacs: string;
  instructions?: string;
  roots: { name: string; directory: string }[];
}

const TOOL_NAME = /^[A-Za-z0-9_][A-Za-z0-9_/.-]*$/;

/** The emcp package's dispatch protocol on top of an EmacsClient. */
export class Emcp {
  private cache = new Map<string, { at: number; value: unknown }>();

  constructor(
    readonly client: EmacsClient,
    readonly cacheMs = 15_000,
  ) {}

  /** Run TOOL with ARGS in Emacs. Rejects only when Emacs can't be reached or emcp isn't loaded. */
  async call(tool: string, args: unknown = {}): Promise<ToolReply> {
    if (!TOOL_NAME.test(tool)) return { ok: false, error: `Invalid tool name ${JSON.stringify(tool)}` };
    const b64 = Buffer.from(JSON.stringify(args ?? {}), 'utf8').toString('base64');
    let printed: string;
    try {
      printed = await this.withRetry(() => this.client.eval(`(emcp-dispatch "${tool}" "${b64}")`));
    } catch (e) {
      if (e instanceof EmacsError && e.kind === 'lisp' && /emcp-dispatch/.test(e.message)) {
        throw new EmacsError('missing', 'Emacs is running, but the emcp package is not loaded in it');
      }
      throw e;
    }
    const m = /"([A-Za-z0-9+/=]*)"/.exec(printed);
    if (!m) throw new EmacsError('protocol', `Unexpected reply from Emacs: ${printed.slice(0, 200)}`);
    return JSON.parse(Buffer.from(m[1]!, 'base64').toString('utf8')) as ToolReply;
  }

  async tools(): Promise<McpTool[]> {
    return this.cached('tools/list') as Promise<McpTool[]>;
  }

  async info(): Promise<ServerInfo> {
    return this.cached('server/info') as Promise<ServerInfo>;
  }

  /** True when Emacs answers and has emcp loaded. */
  async alive(): Promise<boolean> {
    try {
      await this.info();
      return true;
    } catch {
      return false;
    }
  }

  private async cached(tool: string): Promise<unknown> {
    const hit = this.cache.get(tool);
    if (hit && Date.now() - hit.at < this.cacheMs) return hit.value;
    const reply = await this.call(tool);
    if (!reply.ok) throw new EmacsError('lisp', reply.error ?? `${tool} failed`);
    this.cache.set(tool, { at: Date.now(), value: reply.result });
    return reply.result;
  }

  /** Retry briefly while Emacs is starting (socket not there yet). */
  private async withRetry<T>(fn: () => Promise<T>, attempts = 3): Promise<T> {
    for (let i = 1; ; i++) {
      try {
        return await fn();
      } catch (e) {
        if (!(e instanceof EmacsError) || e.kind !== 'unavailable' || i >= attempts) throw e;
        await new Promise((r) => setTimeout(r, 1000));
      }
    }
  }
}
