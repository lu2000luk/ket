defmodule KetSdk do
  @moduledoc """
  The Ket server SDK for Elixir (02 §14.1): events as KPK frames (zstd through OTP's `:zstd`), a supervised
  batcher with the queue and retry rules of `packages/wire/SDK_SPEC.md` §4, user tokens, local flag
  evaluation (`KetSdk.Flags`), crash reporting through a `:logger` handler (`KetSdk.Crash`), and, when the
  application has them, `KetSdk.Plug` (request context) and `KetSdk.Oban` (failed jobs).

      children = [
        {KetSdk, key: "ket_sk_…", host: "https://ket.example.internal", flags: true}
      ]

  Options: `:key` (a `ket_sk_` key, required), `:host` (required: there is no default host), `:name` (default
  `KetSdk`; pass it as the first argument of every call), `:flush_at` (500, at most 1000), `:flush_interval`
  (1000 ms), `:max_queue` (10,000 events; past it the oldest are dropped and counted), `:timeout` (10 s per
  request), `:shutdown_timeout` (30 s: how long stopping waits to deliver what is queued), `:before_send`
  (`fn event -> event | nil end`, runs last), `:adapter` (`KetSdk.HTTP`), and for flags `:flags` (start the
  local evaluator), `:rules_path`, `:stream`, `:poll_interval`, `:init_timeout`, `:server_flag_ttl`,
  `:remote_timeout`, and for crashes `:crashes` (false: none), `:capture_logger`, `:release`, `:environment`,
  `:client`, `:crash_rate`, `:sample_rate`, `:ignore`, `:in_app`, `:before_send_crash` (see `KetSdk.Crash`).

  Every capture call returns `:ok` at once and never raises: bad events are dropped and counted (see `stats/1`).
  """
  use Supervisor

  @type name :: atom()
  @type ids :: %{
          optional(:user_id) => String.t(),
          optional(:distinct_id) => String.t(),
          optional(:anonymous_id) => String.t(),
          optional(:timestamp) => DateTime.t() | non_neg_integer(),
          optional(:uuid) => String.t(),
          optional(:session_id) => String.t(),
          optional(:groups) => %{String.t() => String.t()}
        }

  def child_spec(opts) do
    %{
      id: Keyword.get(opts, :name, __MODULE__),
      start: {__MODULE__, :start_link, [opts]},
      type: :supervisor
    }
  end

  @spec start_link(keyword()) :: Supervisor.on_start()
  def start_link(opts) do
    opts = Keyword.put_new(opts, :name, __MODULE__)

    if not (is_binary(opts[:key]) and String.starts_with?(opts[:key], "ket_sk_")),
      do: raise(ArgumentError, "a ket_sk_ server key is required")

    if not (is_binary(opts[:host]) and opts[:host] != ""),
      do: raise(ArgumentError, "host is required")

    Supervisor.start_link(__MODULE__, opts, name: Module.concat(opts[:name], "Supervisor"))
  end

  @impl true
  def init(opts) do
    flags = if opts[:flags] || opts[:rules_path], do: [{KetSdk.Flags, opts}], else: []
    crash = if Keyword.get(opts, :crashes, true), do: [{KetSdk.Crash, opts}], else: []
    Supervisor.init([KetSdk.Client.child_spec(opts) | flags ++ crash], strategy: :one_for_one)
  end

  @doc """
  Queues an event: `%{event: "signup", user_id: "u_42", properties: %{plan: "pro"}}` plus the `t:ids/0` keys,
  `:set`, `:set_once` and `:unset`. At least one of `:user_id` (or `:distinct_id`) and `:anonymous_id`.
  `:consent` is the user's recorded consent, `%{analytics: true, marketing: false}` (06 §5.3.3): sent as the event's
  bitmask; without it the edge keeps analytics only.
  """
  @spec capture(name(), map() | keyword()) :: :ok
  def capture(name \\ __MODULE__, input) do
    KetSdk.Client.enqueue(name, fn ->
      i = Map.new(input)
      extra = Map.take(i, [:set, :set_once, :unset])
      {i[:event], i, i[:properties], extra}
    end)
  end

  @purposes [
    analytics: 0x01,
    marketing: 0x02,
    personalization: 0x04,
    replay: 0x08,
    ai_logging: 0x10
  ]

  @doc """
  `$consent`: records a user's decision (the proof row of `consent_records.list`, 06 §5.3.2), e.g. from your own
  settings page: `%{user_id: "u_42", purposes: %{analytics: true, marketing: false}}` plus `:policy_version` and
  `:source` (`"api"` by default). Pass the same purposes as `:consent` on later events.
  """
  @spec set_consent(name(), map() | keyword()) :: :ok
  def set_consent(name \\ __MODULE__, input) do
    KetSdk.Client.enqueue(name, fn ->
      i = Map.new(input)
      p = Map.new(i[:purposes] || %{}, fn {k, v} -> {to_string(k), v == true} end)

      props =
        %{
          "purposes" =>
            Map.new(@purposes, fn {k, _} ->
              {Atom.to_string(k), if(p[Atom.to_string(k)], do: "granted", else: "denied")}
            end),
          "source" => i[:source] || "api"
        }
        |> then(&if(v = i[:policy_version], do: Map.put(&1, "policy_version", v), else: &1))

      {"$consent", Map.put(i, :consent, p), props, %{}}
    end)
  end

  @doc "The KPK bitmask of a recorded state: PRESENT plus the granted purposes (atom or string keys)."
  @spec consent_bits(map()) :: non_neg_integer()
  def consent_bits(purposes) do
    p = Map.new(purposes, fn {k, v} -> {to_string(k), v == true} end)

    Enum.reduce(@purposes, 0x4000, fn {k, bit}, b ->
      if p[Atom.to_string(k)], do: Bitwise.bor(b, bit), else: b
    end)
  end

  @doc "`$identify`: links `:anonymous_id` (if given) to `:user_id`, with `:set` / `:set_once` person properties."
  @spec identify(name(), map() | keyword()) :: :ok
  def identify(name \\ __MODULE__, input) do
    KetSdk.Client.enqueue(name, fn ->
      i = Map.new(input)
      {"$identify", i, %{}, Map.take(i, [:set, :set_once])}
    end)
  end

  @doc "`$create_alias`: `:user_id` becomes an alias of `:previous_id`."
  @spec alias(name(), map() | keyword()) :: :ok
  def alias(name \\ __MODULE__, input) do
    KetSdk.Client.enqueue(name, fn ->
      i = Map.new(input)
      {"$create_alias", i, [{"$previous_id", i[:previous_id]}], %{}}
    end)
  end

  @doc "`$groupidentify` for `:group_type` / `:group_key`, `:properties` as the group's `set`."
  @spec group(name(), map() | keyword()) :: :ok
  def group(name \\ __MODULE__, input) do
    KetSdk.Client.enqueue(name, fn ->
      i = Map.new(input)
      props = [{"$group_type", i[:group_type]}, {"$group_key", i[:group_key]}]
      {"$groupidentify", i, props, if(i[:properties], do: %{set: i[:properties]}, else: %{})}
    end)
  end

  @doc "Sends what can be sent now; returns when the queue is empty or waiting out a backoff."
  @spec flush(name(), timeout()) :: :ok | {:error, term()}
  def flush(name \\ __MODULE__, timeout \\ 30_000) do
    GenServer.call(name, :flush, timeout)
  catch
    :exit, reason -> {:error, reason}
  end

  @doc "Queue counters: `queued`, `framed`, `dropped`, `retries`, `dropped_values`, `errors`, `paused`."
  @spec stats(name()) :: map()
  def stats(name \\ __MODULE__), do: GenServer.call(name, :stats)

  @doc """
  Reports an exception as a handled crash (`KetSdk.Crash`). Opts: `:name` (the instance), `:stacktrace` (pass `__STACKTRACE__`), `:kind`
  (`:error`), `:level`, `:user_id`, `:anonymous_id`, `:tags`, `:extra`, `:request`, `:fingerprint`. Never raises.
  """
  @spec capture_exception(term(), keyword()) :: :ok
  def capture_exception(exception, opts \\ []) do
    {name, opts} = Keyword.pop(opts, :name, __MODULE__)
    {stack, opts} = Keyword.pop(opts, :stacktrace, [])
    {kind, opts} = Keyword.pop(opts, :kind, :error)
    KetSdk.Crash.report(name, kind, exception, stack, Keyword.put(opts, :mechanism, "manual"))
  end

  @doc "Reports a message as a crash item (level `info` unless `:level`); the opts of `capture_exception/2`."
  @spec capture_message(String.t(), keyword()) :: :ok
  def capture_message(message, opts \\ []) do
    {name, opts} = Keyword.pop(opts, :name, __MODULE__)
    KetSdk.Crash.message(name, message, opts)
  end

  @doc "The user of this process's crash reports (Logger metadata `:ket_user_id`, `:ket_anonymous_id`)."
  @spec set_user(String.t() | nil, String.t() | nil) :: :ok
  def set_user(user_id, anonymous_id \\ nil),
    do: Logger.metadata(ket_user_id: user_id, ket_anonymous_id: anonymous_id)

  @doc "A Ket user token for `app_user_id` (`KetSdk.Token.mint/3`)."
  @spec mint_user_token(KetSdk.Token.secret(), String.t(), keyword()) :: String.t()
  defdelegate mint_user_token(secret, app_user_id, opts \\ []), to: KetSdk.Token, as: :mint
end
