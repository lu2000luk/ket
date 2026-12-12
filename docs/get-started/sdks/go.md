# Go (`ket.dev/go`)

The Go server SDK: events, local flag evaluation, user tokens, crash reports and `net/http` middleware. It needs
Go 1.26 and has one dependency (zstd compression). The module path may still change before the first release.

```sh
go get ket.dev/go
```

```go
client, err := ket.New("ket_sk_…", ket.Options{Host: "https://ket.example.com"})
if err != nil {
	log.Fatal(err)
}
defer client.Shutdown(context.Background()) // drains the queue (30 s at most)

client.Capture(ket.Capture{Event: "order_paid", DistinctID: "u_42", Properties: map[string]any{"total": 42.5}})
client.Identify(ket.Identify{DistinctID: "u_42", AnonymousID: anonID, Set: map[string]any{"plan": "pro"}})
client.Group(ket.Group{DistinctID: "u_42", GroupType: "company", GroupKey: "acme"})
```

## Flags

```go
_ = client.Flags.Ready(ctx) // waits for the first rules, 2 s at most
user := ket.EvalContext{User: &ket.User{AppID: "u_42", Props: map[string]any{"plan": "pro"}}}

if client.Flags.Bool(ctx, user, "new-checkout", false) {
	// the new checkout
}
limit := client.Flags.Int(ctx, user, "upload-limit", 10)
```

Rules are downloaded once and kept current over a stream; every read is evaluated in memory. `String`, `Number`,
`Enum`, `JSON` and `Evaluate` (value, variant and reason) read the other types. `Options.RulesPath` evaluates
from a rules file with no network.

## Crashes and middleware

```go
http.ListenAndServe(":8080", client.Middleware(mux, func(r *http.Request) ket.Identity {
	return ket.Identity{DistinctID: userID(r), SessionID: r.Header.Get("X-Ket-Session")}
}))
```

The middleware reports handler panics with the request and the user, and ties events and flag reads in the
request to that user. `client.CaptureException(ctx, err, ket.CrashOptions{})` reports an error by hand;
`defer client.Recover(ctx)` reports a goroutine's panic.

## User tokens

`ket.MintUserToken(ket.IdentitySecret{Env: "env_…", Kid: "…", Secret: "…"}, "u_42", ket.MintOptions{TTL: time.Hour})`
mints the [user token](README.md#user-tokens) for the browser SDK.

The OpenFeature provider is `ket.dev/go/openfeature`, a separate module. More in the
[package README](../../../packages/sdk-go/README.md).
