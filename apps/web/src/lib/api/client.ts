// The dashboard's only way to the server (08 §2.6): Ops by name through the generated @ket/api client (cookie
// session, `x-ket-csrf` on writes), plus the session/bootstrap routes of KetWeb.Session, which are not Ops.
import { Client, KetApiError } from "@ket/api";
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

  // 401 → onUnauthenticated (except the session probes), 403 reauth_required → re-auth dialog, then one retry
  async function guarded<T>(bare: string, call: () => Promise<T>): Promise<T> {
    try {
      return await call();
    } catch (e) {
      if (!(e instanceof ApiError)) throw e;
      if (e.status === 401 && !QUIET_401.has(bare)) opts.onUnauthenticated?.();
      if (e.code === "reauth_required" && opts.onReauthRequired && (await opts.onReauthRequired()))
        return call();
      throw e;
    }
  }

  const client = new Client({
    baseUrl: base.replace(/\/api\/v1$/, ""),
    fetch: f,
    credentials: "same-origin",
    csrfToken: () => csrf,
  });

  async function op<T>(name: OpName, input: OpInput = {}, ro?: RequestOpts): Promise<T> {
    try {
      // the generated client builds the path, query and body from the Op's route table
      return (await client.op(name as never, input as never, { signal: ro?.signal })) as T;
    } catch (e) {
      if (!(e instanceof KetApiError)) throw e;
      throw new ApiError(e.status || 400, e.code, e.message, e.details);
    }
  }

  return {
    request: <T>(method: string, path: string, body?: unknown, ro?: RequestOpts) =>
      guarded(path.split("?")[0], () => send<T>(method, path, body, ro)),
    op: <T>(name: OpName, input?: OpInput, ro?: RequestOpts) =>
      guarded(name, () => op<T>(name, input, ro)),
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
