// The dashboard's only way to the server (08 §2.6): Ops by name on /api/v1, plus the session/bootstrap routes.
// shortcut: hand-written stand-in for the generated @ket/api client (#106); `op()` keeps its signature
// (`api.op(name, input)`), so swapping the import in src/lib/api/index.ts is the whole migration.
import { OPS, type OpName } from "./ops.gen";

export type { OpName };

export class ApiError extends Error {
  constructor(
    readonly status: number,
    readonly code: string,
    message: string,
    readonly details: Record<string, unknown> = {},
  ) {
    super(message);
    this.name = "ApiError";
  }
}

export type OpInput = Record<string, unknown>;
export interface RequestOpts {
  signal?: AbortSignal;
}

export interface Api {
  op<T = unknown>(name: OpName, input?: OpInput, opts?: RequestOpts): Promise<T>;
  request<T = unknown>(
    method: string,
    path: string,
    body?: unknown,
    opts?: RequestOpts,
  ): Promise<T>;
  setCsrf(token: string | null): void;
}

export interface ApiOptions {
  base?: string;
  fetch?: typeof fetch;
  /** Any call answered 401 (except the sign-in and `/me` probes, whose callers decide). */
  onUnauthenticated?: () => void;
  /** A call answered `403 reauth_required` (08 §2.8 sudo mode): resolve true after re-auth to retry once. */
  onReauthRequired?: () => Promise<boolean>;
}

const QUIET_401 = new Set(["/session", "/me", "/session/reauth"]);
// a wrong current password or a missing second factor is a 401 too, but the session is still alive
const NOT_SESSION_LOSS = new Set(["invalid_credentials", "totp_required"]);

export function createApi(opts: ApiOptions = {}): Api {
  const base = opts.base ?? "/api/v1";
  const f = opts.fetch ?? ((input, init) => globalThis.fetch(input, init));
  // 08 §2.8: kept in memory only, never in storage
  let csrf: string | null = null;

  async function send<T>(
    method: string,
    path: string,
    body: unknown,
    ro?: RequestOpts,
  ): Promise<T> {
    const headers: Record<string, string> = { accept: "application/json" };
    if (body !== undefined) headers["content-type"] = "application/json";
    if (method !== "GET" && csrf) headers["x-ket-csrf"] = csrf;
    const res = await f(base + path, {
      method,
      headers,
      body: body === undefined ? undefined : JSON.stringify(body),
      credentials: "same-origin",
      signal: ro?.signal,
    });
    if (res.status === 204) return undefined as T;
    const text = await res.text();
    let json: unknown;
    try {
      json = text ? JSON.parse(text) : undefined;
    } catch {
      json = undefined;
    }
    if (res.ok) return json as T;
    const p = (json ?? {}) as { code?: string; title?: string; details?: Record<string, unknown> };
    throw new ApiError(
      res.status,
      p.code ?? `http_${res.status}`,
      p.title ?? res.statusText,
      p.details,
    );
  }

  async function request<T>(
    method: string,
    path: string,
    body?: unknown,
    ro?: RequestOpts,
  ): Promise<T> {
    try {
      return await send<T>(method, path, body, ro);
    } catch (e) {
      if (!(e instanceof ApiError)) throw e;
      const bare = path.split("?")[0];
      if (e.status === 401 && !QUIET_401.has(bare) && !NOT_SESSION_LOSS.has(e.code))
        opts.onUnauthenticated?.();
      if (e.code === "reauth_required" && opts.onReauthRequired && (await opts.onReauthRequired()))
        return send<T>(method, path, body, ro);
      throw e;
    }
  }

  return {
    request,
    op<T>(name: OpName, input: OpInput = {}, ro?: RequestOpts) {
      const [method, template] = OPS[name];
      const rest: OpInput = { ...input };
      let missing: string | undefined;
      const path = template.replace(/\{(\w+)\}/g, (_m, k: string) => {
        const v = rest[k];
        delete rest[k];
        if (v === undefined || v === null || v === "") missing ??= k;
        return encodeURIComponent(String(v));
      });
      if (missing)
        return Promise.reject(
          new ApiError(400, "invalid_input", `${name}: ${missing} is required`),
        );
      if (method !== "GET" && method !== "DELETE") return request<T>(method, path, rest, ro);
      const q = new URLSearchParams();
      for (const [k, v] of Object.entries(rest)) {
        if (v === undefined || v === null) continue;
        // shortcut: arrays/objects go as JSON text; follow #106's query encoding once it is published
        q.set(k, typeof v === "object" ? JSON.stringify(v) : String(v));
      }
      const qs = q.toString();
      return request<T>(method, qs ? `${path}?${qs}` : path, undefined, ro);
    },
    setCsrf(token) {
      csrf = token;
    },
  };
}

export function isOpName(name: string): name is OpName {
  return Object.hasOwn(OPS, name);
}

/** Path parameters an Op needs (`{env_id}` etc.), in template order. */
export function opPathParams(name: OpName): string[] {
  return [...OPS[name][1].matchAll(/\{(\w+)\}/g)].map((m) => m[1]);
}
