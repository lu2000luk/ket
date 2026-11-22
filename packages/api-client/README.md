# @ket/api

Typed client for the Ket app API (`/api/v1`, 08 §2.6 / §3.1). Every Op of the server's registry is a typed call
by its name (the OpenAPI `operationId`); types and the route table are generated from
`server/priv/openapi/ket.json`.

```ts
import { createClient, isKetApiError } from "@ket/api";

// a server or script: a secret key (or a member token: ket_pat_, ket_sat_)
const api = createClient({ baseUrl: "https://ket.example.com", apiKey: process.env.KET_KEY });
// the dashboard: same origin, the ket_session cookie, x-ket-csrf on writes
const web = createClient({ csrfToken: () => session.csrf });

const flag = await api.op("flags.get", { env_id: "env_…", key: "checkout" });
try {
  await api.op("flags.toggle", { env_id: "env_…", key: "checkout", enabled: true }, { idempotencyKey: "t-1" });
} catch (e) {
  if (isKetApiError(e, "forbidden")) console.log(e.details.permission, e.requestId);
}
```

- **Calls**: `op(name, input, {signal, requestId, idempotencyKey, headers})` resolves to the output;
  `request(...)` adds `status`, `requestId`, `headers`. Path params, query (GET/DELETE; arrays and objects as JSON
  text) and the JSON body are split from the one input object.
- **Errors**: every failure is a `KetApiError` shaped like the server's `%Ket.Error{}`: `code`, `message`,
  `status`, `details`, plus `requestId`, `type` (`urn:ket:error:<code>`), `retryAfter`, `op`. No answer:
  `network_error` with status 0. Aborts stay `AbortError`s.
- **Request ids**: a new `x-request-id` per call (`crypto.randomUUID()`, or `requestId: () => string`); the answer's
  id is on results and errors; `onResponse` sees every answer.
- **Retries** (opt in): `retry: {attempts, baseMs}` retries GETs on network errors, 5xx and 429 (`retry-after`).
- **Paging**: list Ops take `limit`/`after` and return their items plus `next`: `pages()`, `items()`, `all({max})`.
- **Batch**: `batch([{name, input}, ...])` (≤ 50) resolves to `{ok: true, output} | {ok: false, error}` per call.
- **Streams**: `stream("events.tail", input)` yields `{event, data, id}`; `sse(path, {query, reconnect})` for the
  edge streams (`/f/v1/stream`, `/c/v1/stream`); `reconnect: true` resends `Last-Event-ID` and honours `retry:`.
- **TanStack Query** (`@ket/api/query`): `opQuery`, `opInfiniteQuery`, `opMutation` option builders with
  `[opName, input]` keys, and `invalidates(name, input)` / `invalidatesKinds(kinds, envId)` predicates.
- **Route facts**: `routes[name]` has method, path, params, `page`, `stream`, `permission`, `scope`, `risk`,
  `confirm`, `dryRun`, `deprecated` (the `x-ket-*` extensions), e.g. to hide buttons a member cannot use.

## Tests in other packages: `@ket/api/mock`

```ts
import { createMockClient, mockError, sseEvent } from "@ket/api/mock";

const api = createMockClient({
  "flags.get": (input) => ({ key: input.key, enabled: true }),
  "flags.list": { flags: [], next: null },
  "events.tail": [sseEvent("rows", { rows: [], dropped: 0, sampled_out: 0, seq: 0 })],
});
api.mock.on("flags.toggle", () => { throw mockError("forbidden", "missing permission flags:write"); });
await code_under_test(api);
api.mock.callsOf("flags.get"); // [{ input, headers, requestId }]
```

The mock is a real client over a `fetch` that routes requests like the server's `KetWeb.OpsRouter` (so URL
building, query decoding, errors and SSE are exercised); an Op without a handler answers `501 not_implemented`.
`createMockServer(handlers).fetch` gives just the `fetch`.

## Regenerating

After the server's Ops change: `cd server && MIX_ENV=test mix openapi.spec.json --spec KetWeb.ApiSpec --pretty
priv/openapi/ket.json`, then `pnpm --filter @ket/api generate`. `pnpm --filter @ket/api check` (CI job `openapi`)
and the package tests fail while `src/generated.ts` is stale.
