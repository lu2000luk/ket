Trusted workerd host worker (roadmap #47, 03 §4.2). `src/index.ts` is bundled by `pnpm --filter @ket/host build` into the committed `host.js`, which `runtime/capnp/ket.capnp.eex` embeds and `Ket.Scripts.Runtime.Proc` compiles in (a test fails when `host.js` is stale). Tests: `pnpm --filter @ket/host test` (real workerd against a fake bridge over TCP; the npm `workerd` package, override with `WORKERD=`).

Serves `GET /health`, `POST /prewarm`, `POST /manifest` (key in `ket-version-key`) and `POST /invoke` (03 §4.1), and exports the `Bridge` and `Egress` loopbacks given to every script isolate.

## Bridge wire format (host to Elixir, HTTP/1.1 over the `KET_BRIDGE` service)

Every call: `POST http://bridge/bridge/v1/<op>` or `/bridge/v1/batch`, headers

| header | value |
|---|---|
| `content-type` | `application/json` |
| `ket-invocation` | the `inv_…` id of the invocation (authority: `:ket_inflight`) |
| `ket-deadline-ms` | milliseconds left until the invocation deadline when the call is sent (integer >= 0) |
| `x-request-id` | propagated from the invoke request when present |

- Single: body `{"args": {...}}`; answer 200 `{"ok":true,"data":…}`.
- Batch (1 < n <= 32 ops queued in the same microtask turn; larger queues are split into several batch calls): body `{"ops":[{"op":"user.kv.get","args":{...}}, …]}`; answer 200 `{"results":[{"ok":true,"data":…} | {"ok":false,"error":{"code","message","details"?}}, …]}`, same order and length. A non-2xx answer fails every op of the batch with that error.
- Errors, non-2xx: `application/problem+json` `{"type","title","status","code","detail"?,"details"?}`. The host reads `code` (one of forbidden_capability, deadline_exceeded, rate_limited, invalid_input, not_found, conflict, connector_error, upstream_error, quota_exceeded, unavailable; when missing it is derived from the status: 400/422 invalid_input, 401/403 forbidden_capability, 404 not_found, 408/504 deadline_exceeded, 409 conflict, 429 rate_limited, other unavailable), the message from `detail`, then `title`. A socket failure is `unavailable`.
- Other: `GET /bridge/v1/bundle/<url-encoded version key>` answers `{"mainModule","modules":{name: source}, "limits"?}` (404 = load error, 422 to Elixir). Plain `fetch()` in a script arrives as `POST /bridge/v1/net.fetch` with the original method, headers and body plus `ket-target-url` and `ket-invocation`.
- Op names are validated in the host (`^[a-z][a-z0-9_]*(\.[a-z0-9_]+)*$`).
- After a sync hook returned with floating bridge calls (`pending > 0` in the invoke response), the shim sends `invocation.complete` with `{"args":{"logs":[…],"errors":[{"name","message"}],"bridge":{"calls","us"}}}` when they settled (bounded by 5 s).

Shim-side op arguments (the exact JSON per op, snake_case) are in `runtime/script-api/src/api.ts`; the op catalog is 03 §5.4.
