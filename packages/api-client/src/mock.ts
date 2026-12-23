import {
  type Client,
  type ClientOptions,
  createClient,
  type OpInput,
  type OpName,
  type OpOutput,
  type StreamOpName,
} from "./client.ts";
import { type Fix, KetApiError } from "./errors.ts";
import { type Route, routes } from "./generated.ts";
import { formatSse } from "./sse.ts";

/** What a mock handler sees besides the input. */
export interface MockContext {
  name: OpName;
  method: string;
  path: string;
  headers: Headers;
  requestId: string | null;
}

/** One event a stream handler yields: a plain value is sent as `event: message` (`events.tail` sends `rows`). */
export interface MockSseEvent {
  readonly __sse: true;
  event: string;
  data: unknown;
  id?: string;
}

type Awaitable<T> = T | Promise<T>;
type Frames<T> = Iterable<T | MockSseEvent> | AsyncIterable<T | MockSseEvent>;

/**
 * The answer for one Op: a fixed output, or a function of the input. Throw `mockError(...)` (a `KetApiError`) to
 * answer a problem. Stream Ops answer an (async) iterable of frames.
 */
export type MockHandler<N extends OpName> = N extends StreamOpName
  ? Frames<OpOutput<N>> | ((input: OpInput<N>, ctx: MockContext) => Awaitable<Frames<OpOutput<N>>>)
  : OpOutput<N> | ((input: OpInput<N>, ctx: MockContext) => Awaitable<OpOutput<N>>);

export type MockHandlers = { [N in OpName]?: MockHandler<N> };

export interface MockCall {
  name: OpName;
  input: Record<string, unknown>;
  headers: Headers;
  requestId: string | null;
}

export interface MockServer {
  /** a `fetch` that answers `/api/v1` calls from the handlers */
  fetch: typeof fetch;
  /** every Op call received, in order (batch items too) */
  calls: MockCall[];
  /** the calls of one Op */
  callsOf<N extends OpName>(name: N): Array<MockCall & { input: OpInput<N> }>;
  /** sets or replaces a handler */
  on<N extends OpName>(name: N, handler: MockHandler<N>): MockServer;
  /** forgets the recorded calls */
  reset(): void;
}

export interface MockClient extends Client {
  mock: MockServer;
}

/** A `KetApiError` for a handler to throw: the client sees it exactly as from the server. */
export function mockError(
  code: string,
  message = code,
  init: {
    status?: number;
    details?: Record<string, unknown>;
    retryAfter?: number;
    /** as the server's `Ket.Error.Fixes` sends them (docs/reference/data/errors.json) */
    cause?: string | null;
    fix?: Fix | null;
  } = {},
): KetApiError {
  return new KetApiError({
    code,
    message,
    status: init.status ?? statusFor(code),
    details: init.details,
    retryAfter: init.retryAfter,
    cause: init.cause,
    fix: init.fix,
  });
}

/** An SSE event with its own name and id, for stream handlers. */
export const sseEvent = (event: string, data: unknown, id?: string): MockSseEvent => ({
  __sse: true,
  event,
  data,
  id,
});

const STATUS: Record<string, number> = {
  invalid_input: 400,
  invalid_id: 400,
  unauthenticated: 401,
  forbidden: 403,
  reauth_required: 403,
  not_found: 404,
  conflict: 409,
  confirmation_required: 409,
  migrating: 423,
  rate_limited: 429,
  unavailable: 503,
};
const statusFor = (code: string) => STATUS[code] ?? 500;

// literal segments before params, left to right, like `KetWeb.OpsRouter`. The key ("0" literal, "1" param per
// segment) makes it a total order: a per-segment comparator that ties on other lengths is not transitive, so the
// sort could put `/admin/request-traces/{id}` before `/admin/request-traces/settings` as routes were added
const shape = (segs: string[]) => segs.map((s) => (s.startsWith("{") ? "1" : "0")).join("");
const matchers = Object.entries(routes as Record<string, Route>)
  .map(([name, r]) => {
    const segs = r.path.split("/").filter(Boolean);
    return { name: name as OpName, route: r, segs, key: shape(segs) };
  })
  .sort((a, b) => (a.key < b.key ? -1 : a.key > b.key ? 1 : 0));

function match(method: string, path: string) {
  const parts = path.split("/").filter(Boolean);
  for (const m of matchers) {
    if (m.route.method !== method || m.segs.length !== parts.length) continue;
    const params: Record<string, string> = {};
    let ok = true;
    for (let i = 0; i < parts.length && ok; i++) {
      const seg = m.segs[i] as string;
      const part = parts[i] as string;
      if (seg.startsWith("{")) params[seg.slice(1, -1)] = decodeURIComponent(part);
      else ok = seg === part;
    }
    if (ok) return { ...m, params };
  }
  return null;
}

function decodeQuery(route: Route, sp: URLSearchParams): Record<string, unknown> {
  const out: Record<string, unknown> = {};
  for (const [k, v] of sp) {
    const kind = route.query[k];
    if (kind === "number") out[k] = Number(v);
    else if (kind === "boolean") out[k] = v === "true";
    else if (kind === "json") {
      try {
        out[k] = JSON.parse(v);
      } catch {
        out[k] = v;
      }
    } else out[k] = v;
  }
  return out;
}

const problem = (e: KetApiError, requestId: string | null) =>
  new Response(
    JSON.stringify({ ...e.toProblem(), ...(requestId ? { request_id: requestId } : {}) }),
    {
      status: e.status || 500,
      headers: {
        "content-type": "application/problem+json",
        ...(requestId ? { "x-request-id": requestId } : {}),
        ...(e.retryAfter ? { "retry-after": String(e.retryAfter) } : {}),
      },
    },
  );

const asError = (e: unknown) =>
  e instanceof KetApiError
    ? e
    : new KetApiError({
        code: "internal",
        message: e instanceof Error ? e.message : String(e),
        status: 500,
      });

/**
 * A mock `/api/v1` server: a `fetch` that routes each request to its Op exactly as the real router does (path
 * params, query or JSON body, batch), runs the handler and answers JSON, problem+json or SSE. An Op without a
 * handler answers `501 not_implemented`.
 */
export function createMockServer(handlers: MockHandlers = {}): MockServer {
  const table = new Map<string, unknown>(Object.entries(handlers));
  const calls: MockCall[] = [];

  const run = async (name: OpName, input: Record<string, unknown>, ctx: MockContext) => {
    calls.push({ name, input, headers: ctx.headers, requestId: ctx.requestId });
    if (!table.has(name))
      throw new KetApiError({
        code: "not_implemented",
        message: `no mock handler for ${name}`,
        status: 501,
      });
    const h = table.get(name);
    return typeof h === "function" ? await h(input, ctx) : h;
  };

  const mockFetch = async (url: string | URL | Request, init: RequestInit = {}) => {
    const req = new Request(
      url instanceof Request ? url : new URL(String(url), "http://mock.invalid"),
      init,
    );
    const u = new URL(req.url);
    const requestId = req.headers.get("x-request-id");
    const text = req.method === "GET" || req.method === "HEAD" ? "" : await req.text();
    const json = text ? JSON.parse(text) : {};
    const base = { method: req.method, path: u.pathname, headers: req.headers, requestId };
    const ok = (data: unknown) =>
      new Response(data === undefined ? "" : JSON.stringify(data), {
        status: 200,
        headers: {
          "content-type": "application/json",
          ...(requestId ? { "x-request-id": requestId } : {}),
        },
      });

    if (req.method === "POST" && u.pathname === "/api/v1/batch") {
      const results = [];
      for (const c of (json.ops ?? []) as Array<{
        name: OpName;
        input?: Record<string, unknown>;
      }>) {
        try {
          if (!(c.name in routes)) throw mockError("not_found", `unknown op ${c.name}`);
          results.push({
            ok: true,
            output: await run(c.name, c.input ?? {}, { ...base, name: c.name }),
          });
        } catch (e) {
          results.push({ ok: false, error: { ...asError(e).toProblem(), request_id: requestId } });
        }
      }
      return ok({ results });
    }

    const m = match(req.method, u.pathname);
    if (!m) return problem(mockError("not_found", "no such route"), requestId);
    const input = {
      ...(m.route.body ? json : decodeQuery(m.route, u.searchParams)),
      ...m.params,
    };
    try {
      const out = await run(m.name, input, { ...base, name: m.name });
      if (!m.route.stream) return ok(out);
      return new Response(sseBody(out as Frames<unknown>), {
        status: 200,
        headers: {
          "content-type": "text/event-stream",
          ...(requestId ? { "x-request-id": requestId } : {}),
        },
      });
    } catch (e) {
      return problem(asError(e), requestId);
    }
  };

  const server: MockServer = {
    fetch: mockFetch as typeof fetch,
    calls,
    callsOf: (name) => calls.filter((c) => c.name === name) as never,
    on(name, handler) {
      table.set(name, handler);
      return server;
    },
    reset() {
      calls.length = 0;
    },
  };
  return server;
}

function sseBody(frames: Frames<unknown>): ReadableStream<Uint8Array> {
  const enc = new TextEncoder();
  return new ReadableStream({
    async start(controller) {
      try {
        for await (const f of frames as AsyncIterable<unknown>) {
          const e = f as Partial<MockSseEvent>;
          controller.enqueue(
            enc.encode(
              e?.__sse ? formatSse(e.event as string, e.data, e.id) : formatSse("message", f),
            ),
          );
        }
        controller.close();
      } catch (err) {
        const ke = asError(err);
        controller.enqueue(enc.encode(formatSse("error", { code: ke.code, message: ke.message })));
        controller.close();
      }
    },
  });
}

/**
 * A real `Client` wired to a mock server: for other packages' tests. `client.mock` records the calls and takes
 * more handlers.
 *
 * ```ts
 * const api = createMockClient({ "flags.get": (input) => ({ key: input.key, enabled: true }) });
 * await api.op("flags.get", { env_id: "env_1", key: "checkout" });
 * api.mock.callsOf("flags.get"); // [{ input: { env_id: "env_1", key: "checkout" }, ... }]
 * ```
 */
export function createMockClient(
  handlers: MockHandlers = {},
  options: Omit<ClientOptions, "fetch"> = {},
): MockClient {
  const mock = createMockServer(handlers);
  const client = createClient({ baseUrl: "http://mock.invalid", ...options, fetch: mock.fetch });
  return Object.assign(client, { mock });
}
