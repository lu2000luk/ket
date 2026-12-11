# Elixir (`ket_sdk`)

The Elixir and Erlang server SDK: events, local flag evaluation, user tokens and crash reports from the logger,
Plug and Oban. It needs OTP 28 and depends on nothing else; Plug is optional.

```elixir
# mix.exs
{:ket_sdk, "~> 0.1"}
```

Start it in your supervision tree:

```elixir
children = [
  {KetSdk,
   key: System.fetch_env!("KET_SECRET_KEY"),
   host: "https://ket.example.com",
   flags: true,
   release: "api@1.4.2",
   environment: "production"}
]
```

## Events

```elixir
KetSdk.capture(%{event: "checkout_started", user_id: "u_42", properties: %{cart_value: 42}})
KetSdk.identify(user_id: "u_42", anonymous_id: "a_9f", set: %{plan: "pro"})
KetSdk.group(user_id: "u_42", group_type: "company", group_key: "acme")
```

Every call returns `:ok` at once and never raises; events are checked in the calling process and batched in the
background.

## Flags

```elixir
ctx = %{user: %{appId: "u_42", props: %{plan: "pro"}}}

KetSdk.Flags.ready(KetSdk)
KetSdk.Flags.enabled?(KetSdk, ctx, "new-checkout", false)
KetSdk.Flags.get_string(KetSdk, ctx, "banner", "none")
```

The evaluator is the server's own code, so local results match what Ket computes.

## Crashes

On by default: a `:logger` handler reports crashed processes (GenServers, Tasks, Plug request crashes) with the
user set by `KetSdk.set_user/1` and the flags the process read. Report by hand with
`KetSdk.capture_exception(e, stacktrace: __STACKTRACE__)`. Add `plug KetSdk.Plug` to the endpoint for the request
details, and call `KetSdk.Oban.attach()` to report failed Oban jobs.

More in the [package README](../../../packages/sdk-elixir/README.md), with user tokens and every option.
