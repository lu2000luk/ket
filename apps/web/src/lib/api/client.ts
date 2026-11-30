// The dashboard's only way to the server (08 §2.6): Ops by name through the generated @ket/api client (#106),
// plus the session/bootstrap routes (`request`, KetWeb.Session). `ops.gen.ts` stays for the palette's summaries.
import {
  createClient,
  KetApiError,
  type KetApiErrorInit,
  type StreamEvent,
  type StreamOptions,
} from "@ket/api";
import { OPS, type OpName } from "./ops.gen";

export type { OpName, StreamEvent };

/** A failed call: @ket/api's `KetApiError` (code, status, details, requestId) with the shell's positional form. */
export class ApiError extends KetApiError {
  constructor(
    status: number,
    code: string,
    message: string,
    details: Record<string, unknown> = {},
    extra: Partial<KetApiErrorInit> = {},
  ) {
    super({ ...extra, status, code, message, details });
  }

  static from(e: KetApiError): ApiError {
    return new ApiError(e.status, e.code, e.message, e.details, {
      requestId: e.requestId,
      type: e.type,
      retryAfter: e.retryAfter,
      op: e.op,
    });
  }
}

export type OpInput = Record<string, unknown>;
export interface RequestOpts {
  signal?: AbortSignal;
}
/** A `text/event-stream` read below `/api/v1` (reconnects resend `Last-Event-ID`). */
export type SseOpts = Pick<
  StreamOptions,
  "signal" | "reconnect" | "maxReconnects" | "retryMs" | "lastEventId"
>;

export interface Api {
  op<T = unknown>(name: OpName, input?: OpInput, opts?: RequestOpts): Promise<T>;
  request<T = unknown>(
    method: string,
    path: string,
    body?: unknown,
    opts?: RequestOpts,
  ): Promise<T>;
  /** The events of an SSE route below `/api/v1`; an `error` event (or a refused connect) throws an ApiError. */
  sse<T = unknown>(path: string, opts?: SseOpts): AsyncGenerator<StreamEvent<T>>;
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

/**
 * An `invalid_input` error with the failing fields in its message (`invalid input for git_refs.list: limit: 500 is
 * larger than the maximum 200`), so a dashboard bug names its field in the toast. Dev builds only (`guarded`).
 */
export function withFieldErrors(e: ApiError): ApiError {
  const errors = e.details?.errors;
  if (e.code !== "invalid_input" || !Array.isArray(errors) || errors.length === 0) return e;
  const fields = errors
    .map((x: { path?: unknown; message?: unknown }) =>
      [String(x.path ?? "").replace(/^\//, ""), String(x.message ?? "")].filter(Boolean).join(": "),
    )
    .join("; ");
  return new ApiError(e.status, e.code, `${e.message}: ${fields}`, e.details, {
    requestId: e.requestId,
    type: e.type,
    retryAfter: e.retryAfter,
    op: e.op,
  });
}

const asApiError = (e: unknown) =>
  e instanceof KetApiError && !(e instanceof ApiError) ? ApiError.from(e) : e;

export function createApi(opts: ApiOptions = {}): Api {
  const base = opts.base ?? "/api/v1";
  const f = opts.fetch ?? ((input, init) => globalThis.fetch(input, init));
  // 08 §2.8: kept in memory only, never in storage
  let csrf: string | null = null;
  const client = createClient({ fetch: f, csrfToken: () => csrf });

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

  /** One call with the shell's 401 and sudo handling (08 §2.8); `bare` is the path the 401 rule looks at. */
  async function guarded<T>(bare: string, call: () => Promise<T>): Promise<T> {
    try {
      return await call();
    } catch (raw) {
      const e = asApiError(raw);
      if (!(e instanceof ApiError)) throw e;
      if (e.status === 401 && !QUIET_401.has(bare) && !NOT_SESSION_LOSS.has(e.code))
        opts.onUnauthenticated?.();
      if (e.code === "reauth_required" && opts.onReauthRequired && (await opts.onReauthRequired()))
        return call().catch((r) => {
          throw asApiError(r);
        });
      throw import.meta.env.DEV ? withFieldErrors(e) : e;
    }
  }

  const request = <T>(method: string, path: string, body?: unknown, ro?: RequestOpts) =>
    guarded(path.split("?")[0], () => send<T>(method, path, body, ro));

  return {
    request,
    op<T>(name: OpName, input: OpInput = {}, ro?: RequestOpts) {
      // the generated client builds the URL (path params, JSON query values) and maps problems to errors
      return guarded(name, () => client.op(name as never, input as never, ro) as Promise<T>);
    },
    async *sse<T>(path: string, so: SseOpts = {}) {
      // @ket/api's sse() helper: Last-Event-ID reconnects, `error` events as errors
      try {
        yield* client.sse<T>(base + path, so);
      } catch (raw) {
        const e = asApiError(raw);
        if (e instanceof ApiError && e.status === 401) opts.onUnauthenticated?.();
        throw e;
      }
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
