# ket_sdk (Elixir)

The Ket server SDK for Elixir and Erlang applications (plan 02 §14.1): events as KPK frames, local flag
evaluation, user tokens and crash reports. Hex name `ket_sdk`, OTP app `:ket_sdk`, AGPL-3.0. It depends on
nothing but OTP 28+ (`:json`, `:zstd`, `:httpc`); `Plug` is optional (`KetSdk.Plug`, `KetSdk.Oban`).

## Start it

```elixir
children = [
  {KetSdk,
   key: System.fetch_env!("KET_SECRET_KEY"),      # a ket_sk_ key
   host: "https://ket.example.internal",           # required: there is no default host
   flags: true,                                    # local flag evaluation
   release: "api@1.4.2", environment: "production"}
]
```

Several instances can run side by side with `name: MyApp.Ket`; pass the name as the first argument (events,
flags) or as `name:` (crashes). The default name is `KetSdk`.

## Events

```elixir
KetSdk.capture(%{event: "checkout_started", user_id: "u_42", properties: %{cart_value: 42}})
KetSdk.identify(user_id: "u_42", anonymous_id: "a_9f", set: %{plan: "pro"}, set_once: %{first_seen: DateTime.utc_now()})
KetSdk.alias(user_id: "u_42", previous_id: "legacy_17")
KetSdk.group(user_id: "u_42", group_type: "company", group_key: "acme", properties: %{seats: 12})
KetSdk.flush()      # sends what can be sent now
KetSdk.stats()      # queued, framed, dropped, retries, dropped_values, errors, paused
```

Each call returns `:ok` at once and never raises: the event is checked in the calling process (02 §2.2 limits:
names and ids up to 200 bytes, strings cut at 64 KiB, 512 properties, nesting below 8 levels turned into JSON text,
256 KiB per event) and cast to the batcher. Optional keys: `:anonymous_id`, `:timestamp` (`DateTime` or epoch
ms), `:uuid`, `:session_id`, `:groups`, `:set`, `:set_once`, `:unset`. Property maps keep their order when given
as keyword lists or `[{"key", value}]` lists.

Behaviour (`packages/wire/SDK_SPEC.md` §4, as `@ket/js/node`): a memory queue of `max_queue` (10,000) events
(oldest dropped and counted; the batcher's mailbox is bounded too), a batch at `flush_at` (500) events or
`flush_interval` (1 s), up to 1000 events per frozen KPK frame (zstd from 4 KiB, deflate-raw on an OTP without
`:zstd`), one request in flight with a 10 s timeout, full-jitter backoff (1 s → 5 min, `Retry-After`, 7-day cap)
on 404/405/408/421/429/5xx/network errors, a byte-identical resend with the `RETRY` flag, 413 split, 415
re-encode, `unsupported_wire_version` → JSON, 401/403 pause for 1 h, drops and retries in `SDK_STATS`. Stopping the
supervisor drains the queue for up to `shutdown_timeout` (30 s). `before_send: fn event -> event | nil end` runs
last for redaction.

## Flags

```elixir
ctx = %{user: %{appId: "u_42", props: %{plan: "pro"}}, app: %{version: "2.4.1"}}

KetSdk.Flags.ready(KetSdk)                                  # waits for the first rules (init_timeout, 2 s)
KetSdk.Flags.enabled?(KetSdk, ctx, "new-checkout", false)   # logs $flag_exposure
KetSdk.Flags.get_string(KetSdk, ctx, "banner", "none")
KetSdk.Flags.get_number / get_int / get_enum / get_json(KetSdk, ctx, key, default)
KetSdk.Flags.peek(KetSdk, ctx, key, default)               # no exposure
KetSdk.Flags.evaluate(KetSdk, ctx, key, default, type: "integer")   # %KetSdk.Flags.Eval.Result{} with reason etc.
{:ok, boot} = KetSdk.Flags.bootstrap(KetSdk, ctx)           # the browser SDK's `bootstrap` blob (05 §6.5)
```

The evaluator (`KetSdk.Flags.Eval`, `KIR`, `Hash`, `Semver`) is the server's own code, copied, and passes
`packages/flag-vectors`. Rules come from `GET /f/v1/rules` and stay current through `GET /f/v1/stream` (`put`,
`patch`, resync on a base mismatch, reconnect with backoff, polling every 30 s after 3 failures or when the server
does not stream; `stream: false` polls only). `rules_path: "flags.json"` evaluates offline from a `ket flags
export` file. Server-locality flags are fetched from `POST /f/v1/evaluate` in one call per context
(`remote_timeout`, 50 ms) and cached for `server_flag_ttl` (30 s). Before the first rules every getter returns the
default (`ERROR` / `NOT_READY`). Exposures are deduplicated per (unit, flag, variant) for an hour; evaluation
counts go out once a minute as `$flag_eval_summary`.

## User tokens

```elixir
secret = %{env: "env_…", kid: "kid_…", secret: "ket_idsec_…"}   # the env identity secret
KetSdk.mint_user_token(secret, "u_42", ttl_s: 3600)             # compact JWS HS256 (01 §4.7)
```

## Crashes

On by default (`crashes: false` turns them off). A `:logger` handler reports crashed processes (GenServer,
`gen_statem`, Task, `proc_lib` crash reports, and errors logged with `crash_reason` metadata such as a Plug
adapter's request crash) to `POST /i/v1/envelope` as `ket.crash` items (06 §2.2), with the process's user
(`KetSdk.set_user("u_42")`), the flags it read (`$active_flags`), its Logger `request_id`, and `release`,
`environment`, `client`. By hand:

```elixir
try do
  charge!(order)
rescue
  e -> KetSdk.capture_exception(e, stacktrace: __STACKTRACE__, tags: %{order: order.id})
end

KetSdk.capture_message("payment provider degraded", level: :warning)
```

At most `crash_rate` (10) crashes a minute and 30 queued envelopes; the rest are counted and reported in a
`client_report`. `sample_rate`, `ignore: [MyApp.Expected, ~r/timeout/]`, `in_app: [:my_app]` and
`before_send_crash` tune it.

With Plug, `plug KetSdk.Plug` in the endpoint adds the request (method, URL without query, headers without
credentials) to crashes of that request; in a `Plug.ErrorHandler` call `KetSdk.Plug.report(conn, error)`.
Exceptions with a `Plug.Exception` status under 500 are not reported. `KetSdk.Oban.attach()` reports failed Oban
jobs.

## HTTP

`adapter: KetSdk.HTTP.Httpc` (default, OTP `:httpc`, TLS verified against the OS store) or any module
implementing `KetSdk.HTTP` (`request/2`, optionally `stream/3` and `cancel/2`), as `Module` or `{Module, arg}`.

## Tests

The tests read `packages/wire/vectors` and `packages/flag-vectors` in place and need no network or Ket server. On
Windows (Git Bash, Docker), from the repo root:

```sh
packages/sdk-elixir/dmix deps.get
MIX_ENV=test packages/sdk-elixir/dmix test
packages/sdk-elixir/dmix format --check-formatted
```

Elsewhere: `cd packages/sdk-elixir && mix deps.get && mix test`.
