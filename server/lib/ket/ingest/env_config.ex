defmodule Ket.Ingest.EnvConfig do
  @moduledoc """
  The env snapshot enrichment reads (02 §6.5 steps 3, 5, 6, 10; §3.4, §3.5): `retention_days`, `settings.store_ip`
  (`none` default, `full`, `truncated`), `settings.bot_policy` (`tag` default, `drop`), the project's client slugs,
  the env's key -> client bindings and the project's live `device_type` registry keys (01 §4.8).

  Per-node ETS cache with a 10 s TTL, like `Ket.Compliance.Consent`. App DB unreachable: the defaults (no IP
  stored, 365 d, no registry check), cached for 2 s.
  """
  require Logger

  @table :ket_ingest_env_config
  # shortcut: env setting changes show up within the TTL, no change message; add one when a setting must apply at once
  @ttl_ms 10_000
  @fail_ttl_ms 2_000

  @type t :: %{
          retention_days: pos_integer(),
          store_ip: :none | :full | :truncated,
          bot_policy: :tag | :drop,
          clients: %{String.t() => <<_::128>>},
          key_clients: %{String.t() => <<_::128>>},
          device_types: MapSet.t(String.t()) | nil
        }

  @doc "The config of an env that has none or cannot be loaded."
  @spec default() :: t()
  def default,
    do: %{
      retention_days: 365,
      store_ip: :none,
      bot_policy: :tag,
      clients: %{},
      key_clients: %{},
      device_types: nil
    }

  @doc false
  def create, do: :ets.new(@table, [:set, :public, :named_table, read_concurrency: true])

  @doc "The env's config, cached per node for 10 s."
  @spec get(String.t()) :: t()
  def get(env_id) do
    now = System.monotonic_time(:millisecond)

    case lookup(env_id) do
      {c, expires} when expires > now -> c
      _ -> load(env_id, now)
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

    put(env_id, c, now + @ttl_ms)
  rescue
    e ->
      Logger.warning("ingest config of #{env_id} unavailable: #{Exception.message(e)}")
      put(env_id, default(), now + @fail_ttl_ms)
  end

  defp build(env) do
    settings = env.settings || %{}

    %{
      retention_days: env.retention_days || 365,
      store_ip:
        case settings["store_ip"] do
          "full" -> :full
          "truncated" -> :truncated
          _ -> :none
        end,
      bot_policy: if(settings["bot_policy"] == "drop", do: :drop, else: :tag),
      clients: Map.new(Ket.Tenancy.list_clients(env.project_id), &{&1.slug, bin(&1.id)}),
      key_clients: Map.new(Ket.Keys.client_bindings(env.id), fn {k, c} -> {k, bin(c)} end),
      device_types:
        for(
          r <- Ket.Tenancy.list_registries(env.project_id, :device_type),
          is_nil(r.archived_at),
          into: MapSet.new(),
          do: r.key
        )
    }
  end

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
