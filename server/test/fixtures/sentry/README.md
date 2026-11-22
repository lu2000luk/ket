# Sentry SDK request fixtures

Each `<name>.body` is a raw request body exactly as a real Sentry SDK sent it (still gzipped when the
SDK gzipped it; `*.body` is `binary` in `.gitattributes`). `<name>.json` holds the request method,
path, query, the relevant headers and a note. All were recorded on 2026-11-21 by
`scripts/sentry-compat/record.mjs`. It runs a capture listener on 127.0.0.1 and answers
`200 {"id":"<event_id>"}`. The DSN is `http://ket_pk_AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA@127.0.0.1:<port>/i/v1/sentry/7`,
so it has a non-hex Ket key and a path prefix. Every SDK accepted both and POSTed to
`/i/v1/sentry/api/7/envelope/`. Five fixtures are hand-built (see below); the rest are recordings.

| Fixture | SDK | Version | Auth | Encoding |
| --- | --- | --- | --- | --- |
| node-exception, node-message, node-large | `@sentry/node` | 11.11.0 | query `sentry_key` | none; gzip for node-large (body > 32 KiB) |
| node-session, node-sessions | `@sentry/node` | 11.11.0 | query | none (sent by the SDK on its own) |
| browser-exception | `@sentry/browser` | 11.11.0 | query | none |
| python-exception, python-message | `sentry-sdk` (PyPI) | 2.74.0 | `X-Sentry-Auth` | gzip (no `brotli` installed) |
| go-exception, go-message | `github.com/getsentry/sentry-go` | v0.50.0 | `X-Sentry-Auth` | none |
| dotnet-exception | `Sentry` (NuGet) | 6.12.1 | `X-Sentry-Auth` | gzip |

`browser-exception` ran `BrowserClient` with `makeFetchTransport` under Node 24, not in a browser.
Its user-agent is `node` and it has no browser contexts. Only `linkedErrorsIntegration` was enabled,
so the error cause is sent too.

`server_name` is set to `recorder` in every SDK. Stack frames hold absolute paths from the recording
machine: `record.mjs` replaces the local user name (and its 8.3 short form) with `x`s of the same length,
so every item `length` stays right, and re-gzips a gzipped body. Those bodies are therefore the SDK's
envelope bytes, not its exact gzip stream.

## Hand-built

`cocoa-exception` (`sentry.cocoa` 8.40.0 shape: a Mach exception, threads, `macho` debug images, a
`view_hierarchy` attachment) and `android-exception` (`sentry.java.android` 7.20.0 shape: a chained
Java exception, a `proguard` debug image, a `client_report` item) were written by hand from the
Sentry envelope and event payload docs (develop.sentry.dev), because neither SDK can run on this
machine (no macOS, no Android device). The same SDK shapes cover sessions and attachments:
`cocoa-session` (the `crashed` session update sent on the next launch), `android-session` (a clean
`exited` session) and `android-attachment` (a handled `NullPointerException` with a 1x1 PNG `screenshot.png`
and a text `app.log` attachment; item lengths computed, not typed). Their `.json` notes say so.

## Re-recording

From `scripts/sentry-compat` (needs the mise toolchain plus Python, Go and .NET 10). Each command
overwrites only its own family's fixtures:

```sh
npm ci && node record.mjs                       # node-*, browser-*
python -m venv "$TEMP/ket-sentry-py" && "$TEMP/ket-sentry-py/Scripts/python" -m pip install -r python/requirements.txt
node record.mjs --family python -- "$TEMP/ket-sentry-py/Scripts/python" -I python/send.py
(cd go && go build -buildvcs=false -o "$TEMP/ket-sentry-go.exe" .)
node record.mjs --family go -- "$TEMP/ket-sentry-go.exe"
(cd dotnet && dotnet build -c Release -o "$TEMP/ket-sentry-dotnet")
node record.mjs --family dotnet -- "$TEMP/ket-sentry-dotnet/SentryCompat.exe"
```

The listener keeps only the first envelope of each SDK-initiated item type (`session`,
`sessions`), because the SDK repeats them on every flush.

The live counterpart is the `sentry-sdk` CI job: `smoke.mjs` sends real events with `@sentry/node`, and with
`python/send.py`, `go/` and `dotnet/` (`node smoke.mjs --sdk <name> -- <cmd...>`; each prints `event_id=<hex>` lines),
to a composed Ket and waits for every id in `ket.crash_occurrences`. Toolchains for those three: `scripts/sentry-compat/mise.toml`.
