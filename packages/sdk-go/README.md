# Ket Go SDK

Server SDK for Go (plan 02 §14.1 row "Go"). Module path `ket.dev/go`: the plan marks it "TBD", so it can change
before the first release. Go 1.26.4 (pinned in `mise.toml` and `go.mod`). One runtime dependency:
`github.com/klauspost/compress` v1.20.5 (zstd, BSD-3-Clause).

| Package | What it does |
|---|---|
| `ket.dev/go` | The client: event capture, user tokens, local flag evaluation, crash reports, `net/http` middleware |
| `ket.dev/go/wire` | The KPK v1 encoder (`packages/wire/SPEC.md`, canonical encoding of `SDK_SPEC.md` §3) |
| `ket.dev/go/flags` | The flag evaluator: murmur3 bucketing, SemVer, KIR, the §4.4 algorithm (plan 05) |
| `ket.dev/go/openfeature` | OpenFeature provider; a separate module, so the core does not depend on `open-feature/go-sdk` |

## Events

```go
client, err := ket.New("ket_sk_…", ket.Options{Host: "https://ket.example.com"})
if err != nil { … }
defer client.Shutdown(context.Background()) // drains the queue (up to 30 s or until ctx ends)

client.Capture(ket.Capture{Event: "order_paid", DistinctID: "user_42", Properties: map[string]any{"total": 99.5}})
client.Identify(ket.Identify{DistinctID: "user_42", AnonymousID: anonID, Set: map[string]any{"plan": "pro"}})
client.Alias(ket.Alias{DistinctID: "user_42", PreviousID: "legacy_7"})
client.Group(ket.Group{DistinctID: "user_42", GroupType: "company", GroupKey: "acme", Properties: map[string]any{"seats": 12}})
_ = client.Flush(ctx) // sends now; returns when the queue is empty or waiting out a backoff
```

Events wait in memory (10,000 at most; the oldest are dropped and counted) and go out as zstd KPK frames of up
to 1000 events, at 500 events or every second, one request at a time, with the retry rules of `SDK_SPEC.md` §4
(backoff with jitter and `Retry-After`, 413 split, 415 re-encode, JSON fallback, 1 h pause on 401/403, 7-day cap).
Options: `FlushAt`, `FlushInterval`, `MaxQueue`, `Timeout`, `BeforeSend` (redact or drop), `Logf`, and
`Transport` / `Clock` for tests. Property maps are sent in sorted key order; use `ket.Props` through
`BeforeSend` or the `wire` package when the order matters.

## User tokens

```go
token, err := ket.MintUserToken(ket.IdentitySecret{Env: "env_…", Kid: "kid_…", Secret: "ket_idsec_…"}, "user_42",
	ket.MintOptions{TTL: time.Hour})
```

or `client.MintUserToken("user_42", ket.MintOptions{})` with `Options.IdentitySecret`. Hand the token to the
user's browser or app SDK so Ket marks their events `identity_verified`.

## Flags

`New` downloads the rules (`GET /f/v1/rules`) and follows `GET /f/v1/stream`; after three stream failures it polls
the rules every 30 s. Evaluation is local and synchronous. Server-locality flags are asked of Ket
(`POST /f/v1/evaluate`, 50 ms timeout) and cached per context for 30 s.

```go
_ = client.Flags.Ready(ctx) // waits for the first rules, up to InitTimeout (2 s)
user := ket.EvalContext{User: &ket.User{AppID: "user_42", Props: map[string]any{"plan": "pro"}}}
if client.Flags.Bool(ctx, user, "new-checkout", false) { … }
size := client.Flags.Enum(ctx, user, "size", "small")
limit := client.Flags.Int(ctx, user, "upload-limit", 10)
details := client.Flags.Evaluate(ctx, user, "new-checkout", false, flags.TypeBoolean) // value, variant, reason, …
```

Also `String`, `Number` and `JSON`. Before the first rules every read returns its default with errorCode
`NOT_READY`. Reads log `$flag_exposure` events (once per unit, flag and variant per hour). `Options.RulesPath`
loads a rules file (`ket flags export`) and uses no network for flags; `DisableFlags` turns flags off.

## Crashes and middleware

```go
http.ListenAndServe(":8080", client.Middleware(mux, func(r *http.Request) ket.Identity {
	return ket.Identity{DistinctID: userID(r), SessionID: r.Header.Get("X-Ket-Session")}
}))

go func() {
	defer client.Recover(ctx) // reports a panic and stops it
	work()
}()

client.CaptureException(ctx, err, ket.CrashOptions{Tags: map[string]string{"job": "sync"}})
```

The middleware puts a `ket.Request` in the request context: `client.CaptureCtx(r.Context(), …)` fills in its
user and session, flag reads with that context are recorded, and a handler panic is sent as a fatal crash
(`POST /i/v1/envelope`, one `ket.crash` item) with the stack, the `errors.Unwrap`/`errors.Join` chain, the request
method and path, the user, the session and `$active_flags`, then answered with 500 (or the connection is aborted
when the handler had already written). `Options.Release` and `Options.Environment` label crashes;
`CrashBeforeSend` (redact or drop the `ket.crash` JSON), `CrashSampleRate` and `IgnoreErrors` filter them. Up to
30 envelopes wait for sending, retried with the event queue's backoff (1 h pause on 401/403); crashes dropped by
these rules or the cap are counted in a `client_report` item of the next envelope.

A flag read whose context cannot be encoded as JSON (a NaN or infinite number, a func) returns the default with
`ErrInvalidContext`.

## OpenFeature

```go
import ketof "ket.dev/go/openfeature"

_ = openfeature.SetProviderAndWait(ketof.New(client))
```

`targetingKey` is the app user id, `anonymousId` the anonymous id, and the keys `group`, `device`, `app`, `ctx`,
`client`, `env` map to the Ket context; other keys are user properties.

Not built: `ai.Config()` (the AI proxy does not exist yet).

## Tests

```sh
cd packages/sdk-go && go vet ./... && go test ./...
go test -race ./...           # needs cgo; on Windows a MinGW gcc (e.g. msys2 ucrt64) on PATH
cd openfeature && go test ./...
```

The tests read the golden vectors in place: `packages/wire/vectors` (every encode vector byte for byte; decode
and reject vectors need a decoder, which SDKs do not have) and `packages/flag-vectors` (`hash.json`, `kex.json`,
`flags.json`; server-only cases skipped). The client tests use a fake transport and clock, no network.
