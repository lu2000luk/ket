# @ket/cloudflare-tail

A Cloudflare [Tail Worker](https://developers.cloudflare.com/workers/observability/logs/tail-workers/) that sends the
outcome, `console.*` lines and uncaught exceptions of other Workers to Ket (docs/plan/28-cloudflare-observability.md
§19). Use it when an account has neither the OTLP export nor Logpush; it also works for user Workers of a dispatch
namespace. Setup, with or without the Cloudflare API: `docs/guides/cloudflare.md`.

`src/tail_worker.ts` is one file without dependencies. `pnpm --filter @ket/cloudflare-tail build` compiles it to
`server/priv/cloudflare/tail_worker.js`, the script Ket uploads and shows in `cloudflare_tail.guide`; commit both.

One run gives one OTLP resource (the Worker) with a record per log line, an `exception` record per uncaught exception
and a `cloudflare.invocation` record with the outcome. The query of the URL is not sent. Bindings: `KET_URL` (Ket's
`/otlp/v1/logs`) and the secret `KET_KEY` (the key of the destination).

`UPDATE=1 pnpm --filter @ket/cloudflare-tail test` rewrites the request that the server's tests decode.
