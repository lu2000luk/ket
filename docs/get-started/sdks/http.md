# Any language over HTTP

Every SDK is a thin layer over a few JSON endpoints, so a language without an SDK (Python, PHP, Ruby, Rust, …)
talks to Ket directly. Send the key as `Authorization: Bearer <key>`: a public key from browsers and apps, a
secret key from servers.

## Events

```sh
curl -X POST https://ket.example.com/i/v1/batch \
  -H "Authorization: Bearer ket_sk_…" -H "Content-Type: application/json" \
  -d '{
    "batch_id": "019aa0f1-2c3d-7a11-9b22-334455667788",
    "events": [
      {"event": "order_paid", "uuid": "019aa0f1-2c3d-7a11-9b22-334455667789",
       "app_user_id": "u_42", "properties": {"total": 42.5}, "set": {"plan": "pro"}}
    ]
  }'
```

- `POST /i/v1/e` takes one event, `POST /i/v1/batch` a list in `events` (`GET /i/v1/capabilities` gives the most it
  takes).
- Each event needs `app_user_id` or `anonymous_id`. `ts` (RFC 3339 or epoch milliseconds) defaults to the time
  Ket receives it; `set`, `set_once` and `unset` change user properties, `groups` links groups.
- `uuid` makes an event idempotent: a retry with the same uuid is stored once. Without it, `batch_id` derives one
  per event; without both, a retry can duplicate events.
- The body may be compressed with `Content-Encoding: gzip`, `deflate` or `zstd`.
- The answer is `200 {"accepted": n, "rejected": [{"index": 3, "code": "name_too_long"}], …}`. Retry `429` and
  `503` after `Retry-After`; on `413` split the batch.

## Flags

```sh
curl -X POST https://ket.example.com/f/v1/evaluate \
  -H "Authorization: Bearer ket_sk_…" -H "Content-Type: application/json" \
  -d '{"context": {"user": {"appId": "u_42", "props": {"plan": "pro"}}}, "keys": ["new-checkout"]}'
```

The answer is `{"version": …, "flags": {"new-checkout": {"value": true, "variant": "on", "reason": "TARGETING_MATCH", …}}}`.
With a public key only client-visible flags are answered. OpenFeature clients can use the OFREP endpoints under
`/ofrep/` instead.

## More

- User data and computed values: `GET /c/v1/users/{app_user_id}/kv?keys=…` and `GET /c/v1/values/{key}`.
- Traces and logs: OTLP/HTTP at `/otlp/v1/traces` and `/otlp/v1/logs` ([OpenTelemetry](opentelemetry.md)).
- Everything else, from creating flags to deploying scripts, is the REST API under `/api/v1`
  ([API reference](../../reference/api/README.md)), authenticated with a personal or service account token.
