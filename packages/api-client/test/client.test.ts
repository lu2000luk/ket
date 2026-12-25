import assert from "node:assert/strict";
import { describe, test } from "node:test";
import { buildRequest, createClient, isKetApiError, KetApiError, routes } from "../src/index.ts";

interface Seen {
  url: string;
  method: string;
  headers: Record<string, string>;
  body: string | undefined;
  credentials: RequestCredentials | undefined;
}

/** A fetch answering each call from `answers` in turn, recording what it was sent. */
function fakeFetch(...answers: Array<Response | Error | (() => Response)>) {
  const seen: Seen[] = [];
  const fn = async (url: string | URL | Request, init: RequestInit = {}) => {
    seen.push({
      url: String(url),
      method: init.method ?? "GET",
      headers: Object.fromEntries(new Headers(init.headers).entries()),
      body: init.body as string | undefined,
      credentials: init.credentials,
    });
    const a = answers.shift();
    if (a === undefined) throw new Error("unexpected request");
    if (a instanceof Error) throw a;
    return typeof a === "function" ? a() : a;
  };
  return { fetch: fn as typeof fetch, seen };
}

const json = (body: unknown, status = 200, headers: Record<string, string> = {}) =>
  new Response(JSON.stringify(body), {
    status,
    headers: { "content-type": "application/json", ...headers },
  });

const problem = (code: string, status: number, extra: Record<string, unknown> = {}) =>
  new Response(
    JSON.stringify({
      type: `urn:ket:error:${code}`,
      title: `${code} happened`,
      status,
      code,
      details: {},
      ...extra,
    }),
    { status, headers: { "content-type": "application/problem+json", "x-request-id": "rid-x" } },
  );

describe("requests", () => {
  test("GET: path params filled and encoded, the rest as query, values typed as the server reads them", async () => {
    const f = fakeFetch(json({ flags: [], next: null }));
    const api = createClient({ baseUrl: "https://ket.test", fetch: f.fetch, apiKey: "ket_sk_x" });
    const out = await api.op("flags.list", { env_id: "env 1", archived: true, limit: 10 });
    assert.deepEqual(out, { flags: [], next: null });
    const s = f.seen[0] as Seen;
    assert.equal(s.method, "GET");
    assert.equal(
      s.url,
      "https://ket.test/api/v1/environments/env%201/flags?archived=true&limit=10",
    );
    assert.equal(s.headers.authorization, "Bearer ket_sk_x");
    assert.equal(s.headers.accept, "application/json");
    assert.equal(s.body, undefined);
  });

  test("arrays and objects in the query are JSON text", () => {
    const r = buildRequest("events.volume", { env_id: "e", event: ["a,b", "c"] });
    assert.equal(
      r.path,
      `/api/v1/environments/e/events/volume?event=${encodeURIComponent('["a,b","c"]')}`,
    );
  });

  test("POST/PATCH: the non-path fields are a JSON body", async () => {
    const f = fakeFetch(json({ key: "k" }));
    const api = createClient({ fetch: f.fetch });
    await api.op("flags.update", { env_id: "e", key: "k", track_exposures: true });
    const s = f.seen[0] as Seen;
    assert.equal(s.method, "PATCH");
    assert.equal(s.url, "/api/v1/environments/e/flags/k");
    assert.deepEqual(JSON.parse(s.body as string), { track_exposures: true });
    assert.equal(s.headers["content-type"], "application/json");
  });

  test("a missing path param fails before any request", async () => {
    const f = fakeFetch();
    const api = createClient({ fetch: f.fetch });
    await assert.rejects(
      api.op("flags.get", { env_id: "e" } as never),
      (e) => isKetApiError(e, "invalid_input") && e.status === 0,
    );
    assert.equal(f.seen.length, 0);
  });

  test("session auth: same-origin credentials by default and x-ket-csrf on writes only", async () => {
    const f = fakeFetch(json({}), json({}));
    const api = createClient({ fetch: f.fetch, csrfToken: () => "csrf-1" });
    await api.op("flags.get", { env_id: "e", key: "k" });
    await api.op("flags.toggle", { env_id: "e", key: "k", enabled: false });
    assert.equal(f.seen[0]?.credentials, "same-origin");
    assert.equal(f.seen[0]?.headers["x-ket-csrf"], undefined);
    assert.equal(f.seen[0]?.headers.authorization, undefined);
    assert.equal(f.seen[1]?.headers["x-ket-csrf"], "csrf-1");
  });

  test("an async api key source, credentials and extra headers", async () => {
    const f = fakeFetch(json({}));
    const api = createClient({
      fetch: f.fetch,
      apiKey: async () => "ket_pat_y",
      credentials: "omit",
      headers: { "user-agent": "t" },
    });
    await api.op("flags.get", { env_id: "e", key: "k" }, { headers: { "x-extra": "1" } });
    assert.equal(f.seen[0]?.headers.authorization, "Bearer ket_pat_y");
    assert.equal(f.seen[0]?.credentials, "omit");
    assert.equal(f.seen[0]?.headers["x-extra"], "1");
  });

  test("request ids: a new one per call, a given one, the answer's in request()", async () => {
    const f = fakeFetch(json({}, 200, { "x-request-id": "srv-1" }), json({}));
    let n = 0;
    const api = createClient({ fetch: f.fetch, requestId: () => `gen-${++n}` });
    const r = await api.request("flags.get", { env_id: "e", key: "k" });
    assert.equal(f.seen[0]?.headers["x-request-id"], "gen-1");
    assert.equal(r.requestId, "srv-1");
    assert.equal(r.status, 200);
    await api.op("flags.get", { env_id: "e", key: "k" }, { requestId: "mine" });
    assert.equal(f.seen[1]?.headers["x-request-id"], "mine");
  });

  test("the default request id is a UUID the server accepts", async () => {
    const f = fakeFetch(json({}));
    await createClient({ fetch: f.fetch }).op("flags.get", { env_id: "e", key: "k" });
    assert.match(f.seen[0]?.headers["x-request-id"] ?? "", /^[A-Za-z0-9._:-]{1,128}$/);
  });

  test("Idempotency-Key", async () => {
    const f = fakeFetch(json({}));
    await createClient({ fetch: f.fetch }).op(
      "flags.create",
      { project_id: "p", key: "k", name: "K", value_type: "boolean" },
      { idempotencyKey: "idem-1" },
    );
    assert.equal(f.seen[0]?.headers["idempotency-key"], "idem-1");
  });

  test("onResponse sees every answer", async () => {
    const events: unknown[] = [];
    const f = fakeFetch(json({}, 200, { "x-request-id": "a" }), problem("not_found", 404));
    const api = createClient({
      fetch: f.fetch,
      onResponse: (e) => events.push([e.op, e.status, e.requestId]),
    });
    await api.op("flags.get", { env_id: "e", key: "k" });
    await assert.rejects(api.op("flags.get", { env_id: "e", key: "k" }));
    assert.deepEqual(events, [
      ["flags.get", 200, "a"],
      ["flags.get", 404, "rid-x"],
    ]);
  });
});

describe("errors", () => {
  test("a problem answer becomes a KetApiError with the Ket.Error fields", async () => {
    const f = fakeFetch(
      problem("invalid_input", 400, {
        details: { errors: [{ path: "#/key", message: "required" }] },
        request_id: "rid-body",
      }),
    );
    const api = createClient({ fetch: f.fetch });
    const e = await api.op("flags.get", { env_id: "e", key: "k" }).catch((x) => x);
    assert.ok(e instanceof KetApiError);
    assert.equal(e.code, "invalid_input");
    assert.equal(e.status, 400);
    assert.equal(e.message, "invalid_input happened");
    assert.equal(e.type, "urn:ket:error:invalid_input");
    assert.equal(e.requestId, "rid-body");
    assert.equal(e.op, "flags.get");
    assert.deepEqual(e.details, { errors: [{ path: "#/key", message: "required" }] });
    assert.equal(e.toProblem().code, "invalid_input");
  });

  test("a non-JSON error answer maps its status to a code; retry-after is read", async () => {
    const f = fakeFetch(
      new Response("busy", { status: 429, headers: { "retry-after": "7", "x-request-id": "r" } }),
    );
    const e = await createClient({ fetch: f.fetch })
      .op("flags.get", { env_id: "e", key: "k" })
      .catch((x) => x);
    assert.ok(isKetApiError(e, "rate_limited"));
    assert.equal(e.retryAfter, 7);
    assert.equal(e.requestId, "r");
  });

  test("a failure says why and how to fix it: from the problem, for no answer, and for a proxy's answer", async () => {
    const get = (f: { fetch: typeof fetch }, baseUrl?: string) =>
      createClient({ fetch: f.fetch, baseUrl })
        .op("flags.get", { env_id: "e", key: "k" })
        .then(
          () => assert.fail("no error"),
          (x) => x as KetApiError,
        );
    const problem = { code: "forbidden", title: "no", cause: "c", fix: { text: "f" } };
    const e = await get(fakeFetch(json(problem, 403)));
    assert.deepEqual([e.cause, e.fix, e.unreachable], ["c", { text: "f" }, false]);

    const down = await get(fakeFetch(new TypeError("Failed to fetch")), "https://ket.example.com");
    assert.equal(down.message, "Ket cannot be reached at https://ket.example.com");
    assert.match(down.cause ?? "", /Ket is stopped/);
    assert.match(down.fix?.command ?? "", /docker compose/);
    assert.ok(down.unreachable);

    const proxy = await get(fakeFetch(new Response("<html>", { status: 502 })));
    assert.match(proxy.message, /Ket does not answer \(HTTP 502\)/);
    assert.ok(proxy.unreachable);
    // Ket's own 503 is an answer
    assert.equal(
      (await get(fakeFetch(json({ code: "unavailable", title: "x" }, 503)))).unreachable,
      false,
    );
  });

  test("network failures are network_error with status 0; aborts stay aborts", async () => {
    const f = fakeFetch(new TypeError("fetch failed"));
    const e = await createClient({ fetch: f.fetch })
      .op("flags.get", { env_id: "e", key: "k" })
      .catch((x) => x);
    assert.ok(isKetApiError(e, "network_error"));
    assert.equal(e.status, 0);

    const ac = new AbortController();
    ac.abort();
    const aborting = (async (_u: unknown, init: RequestInit) => {
      init.signal?.throwIfAborted();
      return json({});
    }) as typeof fetch;
    await assert.rejects(
      createClient({ fetch: aborting }).op(
        "flags.get",
        { env_id: "e", key: "k" },
        { signal: ac.signal },
      ),
      (x: Error) => x.name === "AbortError",
    );
  });

  test("GET retries on 5xx, 429 and network errors; writes and 4xx never retry", async () => {
    const f = fakeFetch(new TypeError("down"), problem("unavailable", 503), json({ ok: 1 }));
    const api = createClient({ fetch: f.fetch, retry: { attempts: 2, baseMs: 0 } });
    assert.deepEqual(await api.op("flags.get", { env_id: "e", key: "k" }), { ok: 1 });
    assert.equal(f.seen.length, 3);

    const g = fakeFetch(problem("not_found", 404));
    const api2 = createClient({ fetch: g.fetch, retry: { attempts: 2, baseMs: 0 } });
    await assert.rejects(api2.op("flags.get", { env_id: "e", key: "k" }));
    assert.equal(g.seen.length, 1);

    const h = fakeFetch(problem("unavailable", 503));
    const api3 = createClient({ fetch: h.fetch, retry: { attempts: 2, baseMs: 0 } });
    await assert.rejects(api3.op("flags.toggle", { env_id: "e", key: "k", enabled: true }));
    assert.equal(h.seen.length, 1);
  });

  test("a . or .. path param is refused, a non-JSON 2xx is a KetApiError", async () => {
    assert.throws(
      () => buildRequest("flags.list", { env_id: ".." }),
      (e) => isKetApiError(e, "invalid_input"),
    );
    const f = fakeFetch(new Response("<html>proxy</html>", { status: 200 }));
    await assert.rejects(createClient({ fetch: f.fetch }).op("flags.list", { env_id: "e" }), (e) =>
      isKetApiError(e, "internal"),
    );
  });

  test("an unknown op name", () => {
    assert.throws(
      () => buildRequest("nope.nope"),
      (e) => isKetApiError(e, "not_found"),
    );
  });
});

describe("paging", () => {
  test("pages() follows next; items() and all() flatten", async () => {
    const pages = () => [
      json({ flags: [{ key: "a" }, { key: "b" }], next: "c1" }),
      json({ flags: [{ key: "c" }], next: null }),
    ];
    const f = fakeFetch(...pages());
    const api = createClient({ fetch: f.fetch });
    const seen = [];
    for await (const p of api.pages("flags.list", { env_id: "e", limit: 2 })) seen.push(p.next);
    assert.deepEqual(seen, ["c1", null]);
    assert.match(f.seen[1]?.url ?? "", /after=c1/);

    const g = fakeFetch(...pages());
    const all = await createClient({ fetch: g.fetch }).all("flags.list", { env_id: "e" });
    assert.deepEqual(
      all.map((x) => x.key),
      ["a", "b", "c"],
    );

    const h = fakeFetch(...pages());
    const capped = await createClient({ fetch: h.fetch }).all(
      "flags.list",
      { env_id: "e" },
      { max: 1 },
    );
    assert.equal(capped.length, 1);
    assert.equal(h.seen.length, 1);
  });

  test("pages() stops when the server repeats a cursor", async () => {
    const f = fakeFetch(json({ flags: [], next: "c1" }), json({ flags: [], next: "c1" }));
    const seen = [];
    for await (const p of createClient({ fetch: f.fetch }).pages("flags.list", { env_id: "e" }))
      seen.push(p.next);
    assert.deepEqual(seen, ["c1", "c1"]);
    assert.equal(f.seen.length, 2);
  });

  test("the route table names each list Op's items field", () => {
    assert.equal(routes["flags.list"].page, "flags");
    assert.equal(routes["cohorts.list"].page, "cohorts");
    assert.equal(routes["flags.get"].page, null);
  });
});

describe("batch", () => {
  test("one request, results in order, failures as KetApiError values", async () => {
    const f = fakeFetch(
      json(
        {
          results: [
            { ok: true, output: { key: "a" } },
            {
              ok: false,
              error: {
                type: "urn:ket:error:not_found",
                title: "nope",
                status: 404,
                code: "not_found",
              },
            },
          ],
        },
        200,
        { "x-request-id": "b-1" },
      ),
    );
    const api = createClient({ fetch: f.fetch });
    const [a, b] = await api.batch([
      { name: "flags.get", input: { env_id: "e", key: "a" } },
      { name: "flags.get", input: { env_id: "e", key: "b" } },
    ]);
    assert.equal(f.seen[0]?.url, "/api/v1/batch");
    assert.deepEqual(JSON.parse(f.seen[0]?.body as string).ops[1], {
      name: "flags.get",
      input: { env_id: "e", key: "b" },
    });
    assert.ok(a.ok && a.output.key === "a");
    assert.ok(!b.ok && b.error.code === "not_found" && b.error.requestId === "b-1");
    assert.equal(!b.ok && b.error.op, "flags.get");
  });
});

const sse = (text: string, headers: Record<string, string> = {}) =>
  new Response(text, { headers: { "content-type": "text/event-stream", ...headers } });

describe("streams", () => {
  test("stream() parses the frames of events.tail", async () => {
    const f = fakeFetch(
      sse(
        'retry: 10\n\nevent: rows\ndata: {"rows":[],"dropped":0,"sampled_out":0,"seq":0}\n\n: ping\n\nevent: rows\nid: 2\ndata: {"rows":[],"seq":1}\n\n',
      ),
    );
    const api = createClient({ fetch: f.fetch, apiKey: "ket_sk_x" });
    const got = [];
    for await (const e of api.stream("events.tail", { env_id: "e", event: ["checkout"] }))
      got.push(e);
    assert.equal(f.seen[0]?.headers.accept, "text/event-stream");
    assert.match(f.seen[0]?.url ?? "", /events\/tail\?event=/);
    assert.deepEqual(
      got.map((e) => [e.event, e.data.seq, e.id]),
      [
        ["rows", 0, null],
        ["rows", 1, "2"],
      ],
    );
  });

  test("an error event rejects with its code; a refused stream rejects like any call", async () => {
    const f = fakeFetch(sse('event: error\ndata: {"code":"forbidden","message":"gone"}\n\n'));
    const it = createClient({ fetch: f.fetch }).stream("events.tail", { env_id: "e" });
    await assert.rejects(it.next(), (e) => isKetApiError(e, "forbidden"));

    const g = fakeFetch(problem("tail_limit", 429));
    const it2 = createClient({ fetch: g.fetch }).stream("events.tail", { env_id: "e" });
    await assert.rejects(it2.next(), (e) => isKetApiError(e, "tail_limit"));
  });

  test("reconnect resends Last-Event-ID after the connection drops", async () => {
    const f = fakeFetch(
      sse("retry: 0\nid: 5\nevent: change\ndata: 1\n\n"),
      new TypeError("reset"),
      sse("id: 6\nevent: change\ndata: 2\n\n"),
    );
    const api = createClient({ fetch: f.fetch });
    const got = [];
    for await (const e of api.sse("/c/v1/stream", {
      query: { keys: "a,b" },
      reconnect: true,
      retryMs: 0,
    })) {
      got.push(e.data);
      if (got.length === 2) break;
    }
    assert.deepEqual(got, [1, 2]);
    assert.equal(f.seen[0]?.url, "/c/v1/stream?keys=a%2Cb");
    assert.equal(f.seen[1]?.headers["last-event-id"], "5");
    assert.equal(f.seen[2]?.headers["last-event-id"], "5");
  });

  test("maxReconnects bounds the retries", async () => {
    const f = fakeFetch(new TypeError("a"), new TypeError("b"));
    const it = createClient({ fetch: f.fetch }).sse("/f/v1/stream", {
      reconnect: true,
      retryMs: 0,
      maxReconnects: 1,
    });
    await assert.rejects(it.next(), (e) => isKetApiError(e, "network_error"));
    assert.equal(f.seen.length, 2);
  });
});

describe("session, catalog and sudo (#106)", () => {
  test("me, instance and catalog read the non-Op routes with the client's credentials", async () => {
    const me = {
      member: { id: "mem_1", email: "a@b.c", name: null },
      orgs: [],
      socket_token: "t",
      features: {},
    };
    const f = fakeFetch(
      json(me),
      json({ version: "1", auth_methods: ["password"], setup_required: false, source_url: null }),
      json({ items: [{ name: "keys.create", sensitive: true }] }),
    );
    const api = createClient({ baseUrl: "https://ket.test", fetch: f.fetch, apiKey: "ket_pat_x" });
    assert.deepEqual(await api.me(), me);
    assert.equal((await api.instance()).version, "1");
    assert.equal((await api.catalog())[0]?.sensitive, true);
    assert.deepEqual(
      f.seen.map((s) => s.url),
      [
        "https://ket.test/api/v1/me",
        "https://ket.test/api/v1/instance",
        "https://ket.test/api/v1/ops",
      ],
    );
    assert.equal(f.seen[0]?.headers.authorization, "Bearer ket_pat_x");
  });

  test("reauth_required: onReauthRequired true retries once, false rethrows", async () => {
    const f = fakeFetch(problem("reauth_required", 403), json({ value: "s3cret" }));
    let asked = 0;
    const api = createClient({
      fetch: f.fetch,
      onReauthRequired: () => {
        asked++;
        return true;
      },
    });
    const out = await api.op("secrets.reveal", {
      project_id: "prj_1",
      name: "STRIPE",
      env_id: "env_1",
    } as never);
    assert.deepEqual(out, { value: "s3cret" });
    assert.equal(asked, 1);
    assert.equal(f.seen.length, 2);

    const g = fakeFetch(problem("reauth_required", 403));
    const no = createClient({ fetch: g.fetch, onReauthRequired: () => false });
    await assert.rejects(
      no.op("secrets.reveal", { project_id: "prj_1", name: "STRIPE", env_id: "env_1" } as never),
      (e) => isKetApiError(e) && e.code === "reauth_required",
    );
  });

  test("the route table carries the sudo, secret and error facts", () => {
    assert.equal(routes["keys.create"].sensitive, true);
    assert.equal(routes["secrets.reveal"].secretOutput, true);
    assert.equal(routes["flags.list"].sensitive, false);
    assert.ok(routes["keys.create"].errors.includes("reauth_required"));
    assert.ok(routes["socket_tokens.create"]);
    assert.ok(routes["users.kv_incr"]);
  });
});

describe("trace context (21 §6.5)", () => {
  test("the registered provider's traceparent rides on every call", async () => {
    const key = Symbol.for("ket.trace.headers");
    const g = globalThis as Record<symbol, unknown>;
    const tp = "00-4bf92f3577b34da6a3ce929d0e0e4736-00f067aa0ba902b7-01";
    g[key] = () => ({ traceparent: tp, tracestate: "k=v" });
    try {
      const f = fakeFetch(json({ flags: [], next: null }));
      await createClient({ fetch: f.fetch }).op("flags.list", { env_id: "e" });
      assert.equal(f.seen[0]?.headers.traceparent, tp);
      assert.equal(f.seen[0]?.headers.tracestate, "k=v");
    } finally {
      delete g[key];
    }
    const f = fakeFetch(json({ flags: [], next: null }));
    await createClient({ fetch: f.fetch }).op("flags.list", { env_id: "e" });
    assert.equal(f.seen[0]?.headers.traceparent, undefined);
  });
});
