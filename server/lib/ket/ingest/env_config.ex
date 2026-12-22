defmodule Ket.Ingest.EnvConfig do
  @moduledoc """
  The env snapshot enrichment reads (02 §6.5 steps 3, 5, 6, 8, 10; §3.4, §3.5, §13). From `environments.settings`
  (set with the `ingest.update_settings` Op):

    * `store_ip` (`none` default, `full`, `truncated`), `bot_policy` (`tag` default, `drop`);
    * governance (02 §13): `blocked_events` (names dropped at the edge), `event_allowlist` / `property_allowlist`
      (when set, other names are dropped and other non-`$` property keys removed), `pii_props` (key → `hash` |
      `drop`, merged over the project's PII-tagged property definitions), `strict_schema` (names neither verified
      in `Ket.Events` nor built-in are stored with `$unverified: true`);
    * `otel`: the raw `"otel"` settings of the OTLP receiver (`Ket.Otel.Settings.effective/1` reads them)
    * `forward`: what the env's enabled forward rules need from the receiver (`Ket.Otel.Forward`, 21 §5.2): `signals`
      (those a rule takes; [] without rules), `raw` (one forwards without the PII policy), `pulled` (one forwards pulled telemetry)
    * `tracing`: the raw `"tracing"` settings of SDK tracing (`Ket.Otel.Tracing.effective/1` reads them, 21 §6.1)
    * `key_settings` (key id → `allowed_origins`, `rate`, `burst`): a publishable key's browser origins (02 §6.2)
      and a key's own rate limit (02 §6.3).
    * `primary_source` (shown by `settings/1`, read by insights, not ingest): which collector's events insights
      count by default (12 §9.4, `Ket.Integrations.Imports.primary_source/1`).

  Plus the project's enabled event send permissions, compiled (`event_rules`, `Ket.Ingest.EventRules`; a change
  broadcasts like a definition change).

  Plus the privacy settings (`Ket.Compliance.Privacy`: `ip_mode`, which is `store_ip`, `geo_precision`, `ua_mode`,
  06 §5.4.1), the compiled PII policy (`Ket.Compliance.PII.Policy`, 06 §5.4.2), `retention_days` (the `events`
  policy) and `retention` (every kind's days, `Ket.Compliance.Retention`, 06 §5.5), the project's client
  slugs, the env's key -> client bindings, the project's live
  `device_type` registry keys (01 §4.8) and the env's PII hashing key: `HMAC-SHA256(secret_key_base,
  "ket:pii:v1" ‖ env uuid)`, derived on every node and stored nowhere (like `Ket.Query.Sql.Users`); rotating
  `KET_SECRET_KEY_BASE` changes the hashes of later events.

  Per-node ETS cache. An entry is dropped when its env's `cfg:<env_id>` topic carries `{:cfg_changed, _, _}`
  (01 §5.5: settings, definitions and every other config change), which `Ket.Ingest.Tables` listens to for every
  env loaded on the node; the 10 s TTL is the backstop for changes that send none (keys, clients, registries). One
  process per env reloads an expired entry while the others keep using it. App DB unreachable: the last loaded
  config stays in use (retried every 2 s); with none, `fetch/1` answers `unavailable` (governance never fails open).
  """
  import Ecto.Query, only: [from: 2]

  require Logger

  alias Ket.Compliance.PII.Policy
  alias Ket.Compliance.Privacy
  alias Ket.Compliance.Retention
  alias Ket.Error
  alias Ket.Ingest.EventRules

  @table :ket_ingest_env_config
  @ttl_ms 10_000
  @fail_ttl_ms 2_000
  # a reload lock older than this belongs to a process that died mid-load
  @lock_ms 5_000

  @type key_settings :: %{
          optional(:allowed_origins) => [String.t()],
          optional(:rate) => {pos_integer(), pos_integer()}
        }

  @type t :: %{
          retention_days: pos_integer(),
          retention: %{String.t() => pos_integer() | nil},
          store_ip: :none | :full | :truncated,
          privacy: Ket.Compliance.Privacy.t(),
          pii_policy: Ket.Compliance.PII.Policy.t(),
          bot_policy: :tag | :drop,
          clients: %{String.t() => <<_::128>>},
          key_clients: %{String.t() => <<_::128>>},
          pk_clients: MapSet.t(<<_::128>>),
          device_types: MapSet.t(String.t()) | nil,
          blocked_events: MapSet.t(String.t()),
          event_allowlist: MapSet.t(String.t()) | nil,
          property_allowlist: MapSet.t(String.t()) | nil,
          pii: %{String.t() => :hash | :drop},
          pii_key: binary(),
          strict_schema: boolean(),
          known_events: MapSet.t(String.t()),
          keys: %{String.t() => key_settings()},
          otel: map(),
          tracing: map(),
          forward: %{signals: [String.t()], raw: boolean(), pulled: boolean()},
          event_rules: EventRules.compiled(),
          config_version: non_neg_integer()
        }

  @doc "The config of an env that has none or cannot be loaded."
  @spec default() :: t()
  def default,
    do: %{
      retention_days: 365,
      retention: Retention.defaults(),
      store_ip: :none,
      privacy: Privacy.from_settings(%{}),
      pii_policy: Policy.default(),
      bot_policy: :tag,
      clients: %{},
      key_clients: %{},
      pk_clients: MapSet.new(),
      device_types: nil,
      blocked_events: MapSet.new(),
      event_allowlist: nil,
      property_allowlist: nil,
      pii: %{},
      pii_key: "",
      strict_schema: false,
      known_events: MapSet.new(),
      keys: %{},
      otel: %{},
      tracing: %{},
      forward: %{signals: [], raw: false, pulled: false},
      event_rules: EventRules.compile([]),
      config_version: 0
    }

  @doc false
  def create, do: :ets.new(@table, [:set, :public, :named_table, read_concurrency: true])

  @doc "The env's config, cached per node; `unavailable` when it was never loaded and the app DB fails."
  @spec fetch(String.t()) :: {:ok, t()} | {:error, Error.t()}
  def fetch(env_id) do
    now = System.monotonic_time(:millisecond)

    case lookup(env_id) do
      {c, expires} when expires > now -> {:ok, c}
      {c, _} -> if lock(env_id, now), do: reload(env_id, now, c), else: {:ok, c}
      nil -> reload(env_id, now, nil)
    end
  end

  @doc "`fetch/1`, raising when the config is unavailable."
  @spec get(String.t()) :: t()
  def get(env_id) do
    case fetch(env_id) do
      {:ok, c} -> c
      {:error, e} -> raise e.message
    end
  end

  @doc "Drops the cached config of `env_id` on this node."
  @spec invalidate(String.t()) :: :ok
  def invalidate(env_id) do
    :ets.delete(@table, env_id)
    :ok
  rescue
    ArgumentError -> :ok
  end

  @doc """
  After an ingest setting of `env_id` changed in the caller's write transaction: bumps the env's config version and,
  after commit, broadcasts `{:cfg_changed, :ingest, version}` on `cfg:<env_id>` (every node drops its entry).
  """
  @spec changed(String.t()) :: :ok
  def changed(env_id) do
    version = Ket.Tenancy.bump_config_version(env_id)

    Ket.Repo.after_commit(fn ->
      invalidate(env_id)
      Phoenix.PubSub.broadcast(Ket.PubSub, topic(env_id), {:cfg_changed, :ingest, version})
    end)

    :ok
  end

  @doc "The config change topic of an env (01 §7.2)."
  @spec topic(String.t()) :: String.t()
  def topic(env_id), do: "cfg:" <> env_id

  @doc """
  The ingest settings of a settings map as the `ingest.*_settings` Ops show them (defaults filled in, string keys).
  """
  @spec settings(map() | nil) :: map()
  def settings(settings) do
    s = settings || %{}

    %{
      "store_ip" => if(s["store_ip"] in ["full", "truncated"], do: s["store_ip"], else: "none"),
      "bot_policy" => if(s["bot_policy"] == "drop", do: "drop", else: "tag"),
      "blocked_events" => list(s["blocked_events"]) || [],
      "event_allowlist" => list(s["event_allowlist"]),
      "property_allowlist" => list(s["property_allowlist"]),
      "pii_props" =>
        for({k, v} <- map(s["pii_props"]), v in ["hash", "drop"], into: %{}, do: {k, v}),
      "strict_schema" => s["strict_schema"] == true,
      "key_settings" => map(s["key_settings"]),
      "primary_source" => if(is_binary(s["primary_source"]), do: s["primary_source"], else: "sdk")
    }
  end

  defp list(l) when is_list(l), do: Enum.filter(l, &is_binary/1)
  defp list(_), do: nil

  defp map(%{} = m), do: m
  defp map(_), do: %{}

  defp lookup(env_id) do
    case :ets.lookup(@table, env_id) do
      [{_, c, expires}] -> {c, expires}
      [] -> nil
    end
  rescue
    ArgumentError -> nil
  end

  defp load(env_id, now) do
    c =
      case Ket.Tenancy.get_environment(env_id) do
        nil -> default()
        env -> build(env)
      end

    watch(env_id)
    put(env_id, c, now + @ttl_ms)
  end

  # a failed load keeps `stale` (retried in 2 s); without one the request is refused, never run ungoverned
  defp reload(env_id, now, stale) do
    {:ok, load(env_id, now)}
  rescue
    e ->
      Logger.warning("ingest config of #{env_id} unavailable: #{Exception.message(e)}")

      case stale do
        nil ->
          {:error,
           Error.new(:unavailable, "environment config unavailable", %{
             retry_after: div(@fail_ttl_ms, 1000)
           })}

        c ->
          {:ok, put(env_id, c, now + @fail_ttl_ms)}
      end
  after
    unlock(env_id)
  end

  # single flight per env: true for the one caller that reloads (a lock past its deadline is taken over)
  defp lock(env_id, now) do
    key = {:lock, env_id}

    :ets.insert_new(@table, {key, now + @lock_ms}) or
      case :ets.lookup(@table, key) do
        [{_, until}] when until <= now -> :ets.insert(@table, {key, now + @lock_ms})
        _ -> false
      end
  rescue
    ArgumentError -> true
  end

  defp unlock(env_id) do
    :ets.delete(@table, {:lock, env_id})
  rescue
    ArgumentError -> true
  end

  # the table owner subscribes to the env's change topic once per node
  defp watch(env_id) do
    case Process.whereis(Ket.Ingest.Tables) do
      nil -> :ok
      pid -> send(pid, {:watch_env, env_id})
    end
  end

  # clients an unbound publishable key may claim: those whose platform has registry category `client` (06 §2.11)
  defp pk_clients(project_id) do
    public =
      for r <- Ket.Tenancy.list_registries(project_id, :platform),
          r.category == "client" and is_nil(r.archived_at),
          into: MapSet.new(),
          do: r.key

    for c <- Ket.Tenancy.list_clients(project_id),
        c.platform in public,
        into: MapSet.new(),
        do: bin(c.id)
  end

  # a raw settings block (`Ket.Otel.Settings` / `Ket.Otel.Tracing` read it)
  defp raw(env, key), do: Map.get(env.settings || %{}, key) || %{}

  # schemaless: Ket.Otel depends on Ket.Ingest
  defp forward(env_id) do
    rules =
      Ket.Repo.all(
        from(r in "forward_rules",
          where: r.env_id == ^Ket.Repo.blob(bin(env_id)) and r.enabled,
          select:
            {type(r.pii, Ket.Types.JSON), type(r.include_pulled, :boolean),
             type(r.signals, Ket.Types.JSON)}
        )
      )

    %{
      signals: rules |> Enum.flat_map(&elem(&1, 2)) |> Enum.uniq(),
      raw: Enum.any?(rules, fn {pii, _, _} -> pii["mode"] == "raw" end),
      pulled: Enum.any?(rules, &elem(&1, 1))
    }
  end

  defp build(env) do
    s = settings(env.settings)
    strict? = s["strict_schema"]
    privacy = Privacy.from_settings(env.settings)
    retention = Retention.effective(env)

    %{
      retention_days: retention["events"],
      retention: retention,
      store_ip: Privacy.store_ip(privacy),
      privacy: privacy,
      pii_policy: Policy.for_env(env),
      bot_policy: String.to_existing_atom(s["bot_policy"]),
      clients: Map.new(Ket.Tenancy.list_clients(env.project_id), &{&1.slug, bin(&1.id)}),
      key_clients: Map.new(Ket.Keys.client_bindings(env.id), fn {k, c} -> {k, bin(c)} end),
      pk_clients: pk_clients(env.project_id),
      device_types:
        for(
          r <- Ket.Tenancy.list_registries(env.project_id, :device_type),
          is_nil(r.archived_at),
          into: MapSet.new(),
          do: r.key
        ),
      blocked_events: MapSet.new(s["blocked_events"]),
      event_allowlist: s["event_allowlist"] && MapSet.new(s["event_allowlist"]),
      property_allowlist: s["property_allowlist"] && MapSet.new(s["property_allowlist"]),
      pii:
        env.project_id
        |> Ket.Events.pii_properties()
        |> Map.merge(s["pii_props"])
        |> Map.new(fn {k, v} -> {k, if(v == "drop", do: :drop, else: :hash)} end),
      pii_key: pii_key(env.id),
      strict_schema: strict?,
      known_events:
        if(strict?, do: Ket.Events.verified_names(env.project_id), else: MapSet.new()),
      keys: Map.new(s["key_settings"], fn {k, v} -> {k, key_settings(v)} end),
      otel: raw(env, "otel"),
      tracing: raw(env, "tracing"),
      forward: forward(env.id),
      event_rules:
        EventRules.compile(Ket.Events.list_permissions(env.project_id, enabled_only: true)),
      config_version: env.config_version || 0
    }
  end

  defp key_settings(%{} = v) do
    origins = list(v["allowed_origins"])

    for {k, v} <- [allowed_origins: if(origins != [], do: origins), rate: rate(v)],
        v != nil,
        into: %{},
        do: {k, v}
  end

  defp key_settings(_), do: %{}

  # a burst below the rate would refuse every full second; without one it is 5x the rate (02 §6.3 ratios)
  defp rate(%{"rate" => r} = v) when is_integer(r) and r > 0 do
    case v["burst"] do
      b when is_integer(b) and b >= r -> {r, b}
      _ -> {r, r * 5}
    end
  end

  defp rate(_), do: nil

  @doc false
  defdelegate pii_key(env_id), to: Ket.Compliance.Subject

  defp bin(id) do
    {:ok, {_, b}} = Ket.ID.decode(id)
    b
  end

  defp put(env_id, c, expires) do
    :ets.insert(@table, {env_id, c, expires})
    c
  rescue
    ArgumentError -> c
  end
end
