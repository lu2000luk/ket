import { CLIENT_ERRORS, type Fix, KetApiError } from "./errors.ts";
import { type Ops, type Route, routes, type Schemas } from "./generated.ts";
import { parseSse } from "./sse.ts";

export type OpName = keyof Ops & string;
export type OpInput<N extends OpName> = Ops[N]["input"];
export type OpOutput<N extends OpName> = Ops[N]["output"];
/** List Ops (`limit`/`after` in, an items array plus `next` out). */
export type PagedOpName = { [K in OpName]: Ops[K] extends { page: string } ? K : never }[OpName];
/** Ops that answer `text/event-stream` (`events.tail`). */
export type StreamOpName = { [K in OpName]: Ops[K] extends { stream: true } ? K : never }[OpName];
/** The item type of a list Op's page. */
export type PageItem<N extends OpName> = Ops[N] extends { page: infer P extends string }
  ? OpOutput<N> extends { [K in P]?: infer A }
    ? NonNullable<A> extends Array<infer T>
      ? T
      : never
    : never
  : never;

type Maybe<T> = T | null | undefined;
type Source<T> = T | (() => T | Promise<T>);

export interface ClientOptions {
  /** the Ket instance (`https://ket.example.com`); default `""`, the page's own origin (the dashboard) */
  baseUrl?: string;
  /** `Authorization: Bearer <key>`: a `ket_sk_` key or a member token (`ket_pat_`, `ket_sat_`, ...) */
  apiKey?: Source<Maybe<string>>;
  /** fetch credentials; default `same-origin`, which sends the `ket_session` cookie of a dashboard session */
  credentials?: RequestCredentials;
  /** the session's CSRF token (from `/api/v1/me`), sent as `x-ket-csrf` on every non-GET call */
  csrfToken?: Source<Maybe<string>>;
  /** extra headers on every request */
  headers?: Record<string, string>;
  fetch?: typeof fetch;
  /** a new `x-request-id` per call; default `crypto.randomUUID()` */
  requestId?: () => string;
  /**
   * GET retries on network errors, 5xx and 429 (after `retry-after` when given, else `baseMs * 2^n`); default none
   */
  retry?: { attempts?: number; baseMs?: number };
  /** called after every answer (also errors), e.g. for logging request ids */
  onResponse?: (event: ResponseEvent) => void;
  /**
   * An Op call answered `403 reauth_required` (sudo mode for `sensitive` Ops, dashboard sessions only): re-enter
   * the password (`POST /api/v1/session/reauth`) and resolve true to retry the call once.
   */
  onReauthRequired?: (error: KetApiError) => boolean | Promise<boolean>;
}

/** One environment of `/api/v1/me`. */
export interface MeEnvironment {
  id: string;
  slug: string;
  name: string;
  kind: string;
}

/** `GET /api/v1/me`: the calling member, what it can open, and the realtime socket token. */
export interface Me {
  member: { id: string; email: string; name: string | null };
  orgs: Array<{
    id: string;
    slug: string;
    name: string;
    role: string;
    permissions: string[];
    projects: Array<{
      id: string;
      slug: string;
      name: string;
      timezone?: string;
      role: string | null;
      permissions: string[];
      environments: MeEnvironment[];
    }>;
  }>;
  /** 1 h token for `/socket`; fetch `/me` again for a fresh one */
  socket_token: string;
  features: Record<string, unknown>;
  /** dashboard session only: send as `x-ket-csrf` */
  csrf_token?: string;
  session?: { id: string; expires_at: string; sudo_until: string | null };
  /** member token only: the key that called */
  credential?: { key_id: string; kind: string };
}

/** `GET /api/v1/instance` (public). */
export interface Instance {
  version: string;
  auth_methods: string[];
  setup_required: boolean;
  source_url: string | null;
}

/** One Op of `GET /api/v1/ops` (public): what a UI needs to gate buttons and fill a command palette. */
export interface CatalogEntry {
  name: string;
  summary: string;
  permission: string;
  scope: "org" | "project" | "environment";
  risk: string;
  confirm: string;
  dry_run: boolean;
  sensitive: boolean;
  toolset: string;
  method: string;
  /** `/api/v1/...` with `:param` segments */
  path: string;
  deprecated: boolean;
}

export interface ResponseEvent {
  op: string;
  status: number;
  requestId: string | null;
  durationMs: number;
}

export interface CallOptions {
  signal?: AbortSignal;
  /** this call's `x-request-id` (default: a new one) */
  requestId?: string;
  /** `Idempotency-Key` for a write: a retry with the same key replays the first answer (24 h) */
  idempotencyKey?: string;
  headers?: Record<string, string>;
}

export interface CallResult<T> {
  data: T;
  status: number;
  requestId: string | null;
  headers: Headers;
}

export interface StreamOptions extends CallOptions {
  /** reconnect after the connection drops (not after an `error` event), resending `Last-Event-ID` */
  reconnect?: boolean;
  /** ms before a reconnect when the server sent no `retry:`; default 2000 */
  retryMs?: number;
  /** give up after this many reconnects in a row; default unlimited */
  maxReconnects?: number;
  lastEventId?: string;
}

/** One event of a stream; `data` is the parsed JSON (the raw text when it is not JSON). */
export interface StreamEvent<T = unknown> {
  event: string;
  data: T;
  id: string | null;
}

export interface SseRequest extends StreamOptions {
  method?: "GET" | "POST";
  query?: Record<string, unknown>;
  body?: unknown;
}

export type BatchCall = { [N in OpName]: { name: N; input: OpInput<N> } }[OpName];
export type BatchItem<N extends OpName> =
  | { ok: true; output: OpOutput<N> }
  | { ok: false; error: KetApiError };
export type BatchResults<C extends readonly BatchCall[]> = {
  -readonly [I in keyof C]: C[I] extends { name: infer N extends OpName } ? BatchItem<N> : never;
};

const sleep = (ms: number, signal?: AbortSignal) =>
  new Promise<void>((resolve, reject) => {
    if (signal?.aborted) return reject(signal.reason);
    const t = setTimeout(resolve, ms);
    signal?.addEventListener(
      "abort",
      () => {
        clearTimeout(t);
        reject(signal.reason);
      },
      { once: true },
    );
  });

const resolve = async <T>(s: Source<T> | undefined): Promise<T | undefined> =>
  typeof s === "function" ? (s as () => T | Promise<T>)() : s;

const isAbort = (e: unknown) =>
  e instanceof Error && (e.name === "AbortError" || e.name === "TimeoutError");

/** A query value as the server reads it: text as is, numbers and booleans as text, the rest as JSON text. */
export function queryValue(v: unknown): string {
  if (typeof v === "string") return v;
  if (typeof v === "number" || typeof v === "boolean" || typeof v === "bigint") return String(v);
  return JSON.stringify(v);
}

function queryString(q: Record<string, unknown>): string {
  const sp = new URLSearchParams();
  for (const [k, v] of Object.entries(q))
    if (v !== undefined && v !== null) sp.set(k, queryValue(v));
  const s = sp.toString();
  return s ? `?${s}` : "";
}

/** The method, URL path (with the query) and JSON body of a call to Op `name`. */
export function buildRequest(
  name: string,
  input: Record<string, unknown> = {},
): { route: Route; method: string; path: string; body: string | undefined } {
  const route = (routes as Record<string, Route | undefined>)[name];
  if (!route)
    throw new KetApiError({
      code: "not_found",
      message: `unknown op ${name}`,
      status: 0,
      op: name,
    });
  const rest: Record<string, unknown> = { ...input };
  let path = route.path;
  for (const p of route.pathParams) {
    const v = rest[p];
    // `.`/`..` would be normalized by fetch into another route
    if (v === undefined || v === null || v === "" || v === "." || v === "..")
      throw new KetApiError({
        code: "invalid_input",
        message: `${name}: ${p} is required (and not . or ..)`,
        status: 0,
        details: { errors: [{ path: `#/${p}`, message: "required" }] },
        op: name,
      });
    delete rest[p];
    path = path.replace(`{${p}}`, encodeURIComponent(String(v)));
  }
  if (route.method === "GET" || route.method === "DELETE")
    return { route, method: route.method, path: path + queryString(rest), body: undefined };
  return { route, method: route.method, path, body: JSON.stringify(rest) };
}

export class Client {
  readonly options: ClientOptions;

  constructor(options: ClientOptions = {}) {
    this.options = options;
  }

  /** Calls Op `name` and resolves to its output; rejects with a `KetApiError`. */
  async op<N extends OpName>(name: N, input: OpInput<N>, opts?: CallOptions): Promise<OpOutput<N>> {
    return (await this.request(name, input, opts)).data;
  }

  /** `op/3` plus the status, request id and headers of the answer. */
  async request<N extends OpName>(
    name: N,
    input: OpInput<N>,
    opts: CallOptions = {},
  ): Promise<CallResult<OpOutput<N>>> {
    const req = buildRequest(name, input as Record<string, unknown>);
    let res: Response;
    try {
      res = await this.send(name, req.method, req.path, req.body, opts, "application/json");
    } catch (e) {
      const reauth = this.options.onReauthRequired;
      if (!(isKetApiError(e) && e.code === "reauth_required" && reauth && (await reauth(e))))
        throw e;
      res = await this.send(name, req.method, req.path, req.body, opts, "application/json");
    }
    return {
      data: (await readJson(res)) as OpOutput<N>,
      status: res.status,
      requestId: res.headers.get("x-request-id"),
      headers: res.headers,
    };
  }

  /**
   * `POST /api/v1/batch`: up to 50 calls in one request, each authorized and audited on its own, not atomic.
   * Resolves to one result per call, in order; a failed call is `{ok: false, error}`, never a rejection.
   */
  async batch<const C extends readonly BatchCall[]>(
    calls: C,
    opts: CallOptions = {},
  ): Promise<BatchResults<C>> {
    const body = JSON.stringify({ ops: calls.map((c) => ({ name: c.name, input: c.input })) });
    const res = await this.send(
      "api.batch",
      "POST",
      "/api/v1/batch",
      body,
      opts,
      "application/json",
    );
    const out = (await readJson(res)) as Schemas["BatchOutput"];
    const requestId = res.headers.get("x-request-id");
    return out.results.map((r, i) =>
      r.ok
        ? { ok: true, output: r.output }
        : {
            ok: false,
            error: KetApiError.fromProblem(r.error, r.error?.status ?? 500, {
              requestId,
              op: calls[i]?.name ?? null,
            }),
          },
    ) as BatchResults<C>;
  }

  /** `GET /api/v1/me` with the session cookie or a member token (`ket_pat_`). */
  async me(opts: CallOptions = {}): Promise<Me> {
    const res = await this.send("api.me", "GET", "/api/v1/me", undefined, opts, "application/json");
    return (await readJson(res)) as Me;
  }

  /** `GET /api/v1/instance`: version, sign-in methods, `setup_required`, the AGPL source link. */
  async instance(opts: CallOptions = {}): Promise<Instance> {
    const res = await this.send(
      "api.instance",
      "GET",
      "/api/v1/instance",
      undefined,
      opts,
      "application/json",
    );
    return (await readJson(res)) as Instance;
  }

  /** `GET /api/v1/ops`: every Op of the server with its permission, scope, risk and sudo facts. */
  async catalog(opts: CallOptions = {}): Promise<CatalogEntry[]> {
    const res = await this.send(
      "api.ops",
      "GET",
      "/api/v1/ops",
      undefined,
      opts,
      "application/json",
    );
    return ((await readJson(res)) as { items: CatalogEntry[] }).items;
  }

  /** The pages of a list Op, following `next` until the last page. */
  async *pages<N extends PagedOpName>(
    name: N,
    input: OpInput<N>,
    opts?: CallOptions,
  ): AsyncGenerator<OpOutput<N>> {
    let after = (input as { after?: string }).after;
    for (;;) {
      const page = await this.op(
        name,
        { ...input, ...(after ? { after } : {}) } as OpInput<N>,
        opts,
      );
      yield page;
      const next = (page as { next?: string | null }).next;
      // a server repeating a cursor would loop forever
      if (!next || next === after) return;
      after = next;
    }
  }

  /** The items of every page of a list Op. */
  async *items<N extends PagedOpName>(
    name: N,
    input: OpInput<N>,
    opts?: CallOptions,
  ): AsyncGenerator<PageItem<N>> {
    const key = (routes[name] as Route).page as string;
    for await (const page of this.pages(name, input, opts))
      yield* ((page as Record<string, unknown>)[key] ?? []) as PageItem<N>[];
  }

  /** Every item of a list Op (at most `max`, default 10,000, so a runaway list cannot exhaust memory). */
  async all<N extends PagedOpName>(
    name: N,
    input: OpInput<N>,
    opts: CallOptions & { max?: number } = {},
  ): Promise<PageItem<N>[]> {
    const max = opts.max ?? 10_000;
    const out: PageItem<N>[] = [];
    for await (const item of this.items(name, input, opts)) {
      out.push(item);
      if (out.length >= max) break;
    }
    return out;
  }

  /** The events of a streaming Op (`events.tail`); an `error` event rejects with its `KetApiError`. */
  stream<N extends StreamOpName>(
    name: N,
    input: OpInput<N>,
    opts: StreamOptions = {},
  ): AsyncGenerator<StreamEvent<OpOutput<N>>> {
    const req = buildRequest(name, input as Record<string, unknown>);
    return this.events(name, req.method, req.path, req.body, opts) as AsyncGenerator<
      StreamEvent<OpOutput<N>>
    >;
  }

  /**
   * Any `text/event-stream` route with this client's credentials, e.g. the edge streams `GET /f/v1/stream` and
   * `GET /c/v1/stream?keys=a,b`.
   */
  sse<T = unknown>(path: string, req: SseRequest = {}): AsyncGenerator<StreamEvent<T>> {
    const body = req.body === undefined ? undefined : JSON.stringify(req.body);
    return this.events(
      path,
      req.method ?? "GET",
      path + queryString(req.query ?? {}),
      body,
      req,
    ) as AsyncGenerator<StreamEvent<T>>;
  }

  private async *events(
    op: string,
    method: string,
    path: string,
    body: string | undefined,
    opts: StreamOptions,
  ): AsyncGenerator<StreamEvent> {
    let lastId = opts.lastEventId ?? null;
    let retryMs = opts.retryMs ?? 2000;
    let reconnects = 0;
    for (;;) {
      const headers = { ...opts.headers, ...(lastId ? { "last-event-id": lastId } : {}) };
      let res: Response;
      try {
        res = await this.send(op, method, path, body, { ...opts, headers }, "text/event-stream");
      } catch (e) {
        if (!opts.reconnect || !isKetApiError(e) || e.status !== 0) throw e;
        if (++reconnects > (opts.maxReconnects ?? Number.POSITIVE_INFINITY)) throw e;
        await sleep(retryMs, opts.signal);
        continue;
      }
      if (!res.body) return;
      try {
        for await (const m of parseSse(res.body)) {
          reconnects = 0;
          lastId = m.id;
          if (m.retry !== null) retryMs = m.retry;
          const data = parseData(m.data);
          if (m.event === "error") throw errorEvent(data, res, op);
          yield { event: m.event, data, id: m.id };
        }
      } catch (e) {
        if (opts.signal?.aborted || isKetApiError(e) || !opts.reconnect) throw e;
      }
      if (!opts.reconnect || opts.signal?.aborted) return;
      if (++reconnects > (opts.maxReconnects ?? Number.POSITIVE_INFINITY)) return;
      await sleep(retryMs, opts.signal);
    }
  }

  /** One HTTP exchange with auth, request id and retries; rejects with a `KetApiError` unless 2xx. */
  private async send(
    op: string,
    method: string,
    path: string,
    body: string | undefined,
    opts: CallOptions,
    accept: string,
  ): Promise<Response> {
    const o = this.options;
    const doFetch = o.fetch ?? globalThis.fetch;
    const requestId = opts.requestId ?? (o.requestId ?? (() => globalThis.crypto.randomUUID()))();
    // 21 §6.5: the active span's traceparent (registered by @ket/otel or @ket/js tracing), so Ket's request trace
    // joins the caller's
    const trace = (globalThis as Record<symbol, unknown>)[Symbol.for("ket.trace.headers")];
    const headers: Record<string, string> = {
      accept,
      ...(typeof trace === "function"
        ? (trace() as Record<string, string> | undefined)
        : undefined),
      ...o.headers,
      "x-request-id": requestId,
    };
    if (body !== undefined) headers["content-type"] = "application/json";
    const key = await resolve(o.apiKey);
    if (key) headers.authorization = `Bearer ${key}`;
    if (method !== "GET") {
      const csrf = await resolve(o.csrfToken);
      if (csrf) headers["x-ket-csrf"] = csrf;
    }
    if (opts.idempotencyKey) headers["idempotency-key"] = opts.idempotencyKey;
    Object.assign(headers, opts.headers);

    const attempts = method === "GET" ? (o.retry?.attempts ?? 0) : 0;
    for (let attempt = 0; ; attempt++) {
      const started = Date.now();
      let res: Response;
      try {
        res = await doFetch(`${o.baseUrl ?? ""}${path}`, {
          method,
          headers,
          body,
          credentials: o.credentials ?? "same-origin",
          signal: opts.signal,
        });
      } catch (e) {
        if (isAbort(e) || opts.signal?.aborted) throw e;
        const err = KetApiError.fromNetwork(e, o.baseUrl ?? "", { requestId, op });
        if (attempt >= attempts) throw err;
        await sleep((o.retry?.baseMs ?? 200) * 2 ** attempt, opts.signal);
        continue;
      }
      o.onResponse?.({
        op,
        status: res.status,
        requestId: res.headers.get("x-request-id") ?? requestId,
        durationMs: Date.now() - started,
      });
      if (res.ok || res.status === 304) return res;
      const err = await KetApiError.fromResponse(res, op);
      if (attempt >= attempts || !(res.status >= 500 || res.status === 429)) throw err;
      const wait = err.retryAfter ? err.retryAfter * 1000 : (o.retry?.baseMs ?? 200) * 2 ** attempt;
      await sleep(wait, opts.signal);
    }
  }
}

async function readJson(res: Response): Promise<unknown> {
  const text = await res.text();
  if (text === "") return undefined;
  try {
    return JSON.parse(text);
  } catch {
    // e.g. an HTML page from a proxy answering 200
    throw new KetApiError({
      ...CLIENT_ERRORS.not_ket,
      code: "internal",
      message: "the response is not JSON",
      status: res.status,
      requestId: res.headers.get("x-request-id"),
    });
  }
}

function parseData(text: string): unknown {
  try {
    return JSON.parse(text);
  } catch {
    return text;
  }
}

function errorEvent(data: unknown, res: Response, op: string): KetApiError {
  const d = (data && typeof data === "object" ? data : {}) as Record<string, unknown>;
  return new KetApiError({
    code: typeof d.code === "string" ? d.code : "internal",
    message: typeof d.message === "string" ? d.message : "the stream failed",
    status: typeof d.status === "number" ? d.status : 500,
    details:
      d.details && typeof d.details === "object" ? (d.details as Record<string, unknown>) : {},
    cause: typeof d.cause === "string" ? d.cause : null,
    fix: (d.fix as Fix | undefined) ?? null,
    requestId: res.headers.get("x-request-id"),
    op,
  });
}

const isKetApiError = (e: unknown): e is KetApiError => e instanceof KetApiError;

/** A client for the app API (`/api/v1`) of a Ket instance. */
export const createClient = (options: ClientOptions = {}): Client => new Client(options);
