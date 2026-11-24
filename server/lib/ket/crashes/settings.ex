defmodule Ket.Crashes.Settings do
  @moduledoc """
  Per-environment crash ingest settings (06 §2.3 item table): the attachment size limits, stored in the
  environment's `settings` JSON under `"crashes"` (like the consent config) and read by the edge through a per-node
  cache (10 s TTL; `changed/1` clears it at once on every node over PubSub). Keys:

    * `attachment_max_bytes`: an `attachment` item, default 20 MiB, 0..100 MiB (0 drops every attachment)
    * `minidump_max_bytes`: an `attachment_type: event.minidump` item, default 100 MiB, 0..100 MiB

  An item over its limit is skipped unread (`:item_too_large`); the crash is still accepted. The table is owned by
  `Ket.Crashes.Janitor` (edge role); without it (tests, non-edge nodes) every read goes to the app DB.
  """

  require Logger

  @mib 1024 * 1024
  @cap 100 * @mib
  @defaults %{"attachment_max_bytes" => 20 * @mib, "minidump_max_bytes" => 100 * @mib}
  @table :ket_crash_settings
  @topic "ket:crash_settings"
  @ttl_ms 10_000

  @type limits :: %{attachment: non_neg_integer(), minidump: non_neg_integer()}

  @doc "The default settings."
  def defaults, do: @defaults

  @doc "The largest value either limit may take (100 MiB)."
  def cap, do: @cap

  @doc "The setting keys."
  def keys, do: Map.keys(@defaults)

  @doc "The effective settings of an environment's `settings` JSON: the defaults overlaid with valid stored values."
  @spec effective(map() | nil) :: map()
  def effective(settings) do
    stored =
      case settings do
        %{"crashes" => %{} = c} -> c
        _ -> %{}
      end

    Map.new(@defaults, fn {k, default} ->
      case stored[k] do
        n when is_integer(n) and n >= 0 and n <= @cap -> {k, n}
        _ -> {k, default}
      end
    end)
  end

  @filter_default %{
    "min_level" => nil,
    "new_or_regressed_only" => false,
    "clients" => nil,
    "max_per_issue_per_minute" => 60
  }
  @levels ~w(debug info warning error fatal)

  @doc """
  The `crash.report` invocation filter (06 §2.9.1) of an env's `settings` JSON (`"crashes"` → `"report_filter"`),
  evaluated before any hook invocation: `min_level` (nil: every level), `new_or_regressed_only`, `clients` (nil:
  every client; else slugs), `max_per_issue_per_minute` (default 60; 0 invokes nothing). Invalid stored values fall
  back to the defaults.
  """
  @spec report_filter(map() | nil) :: map()
  def report_filter(%{"crashes" => %{"report_filter" => %{} = f}}) do
    case validate_report_filter(f) do
      {:ok, v} -> v
      {:error, _} -> @filter_default
    end
  end

  def report_filter(_settings), do: @filter_default

  @doc "Validates a report filter (string or atom keys, omitted keys default): `{:ok, filter}` or `{:error, msg}`."
  @spec validate_report_filter(map()) :: {:ok, map()} | {:error, String.t()}
  def validate_report_filter(f) do
    f = Map.merge(@filter_default, Map.new(f, fn {k, v} -> {to_string(k), v} end))

    case Enum.find(Map.keys(@filter_default), &(not filter_value?(&1, f[&1]))) do
      nil -> {:ok, Map.take(f, Map.keys(@filter_default))}
      "min_level" -> {:error, "min_level must be one of #{Enum.join(@levels, ", ")}"}
      "new_or_regressed_only" -> {:error, "new_or_regressed_only must be a boolean"}
      "clients" -> {:error, "clients must be a list of at most 100 client slugs"}
      "max_per_issue_per_minute" -> {:error, "max_per_issue_per_minute must be 0..10000"}
    end
  end

  defp filter_value?("min_level", v), do: is_nil(v) or v in @levels
  defp filter_value?("new_or_regressed_only", v), do: is_boolean(v)
  defp filter_value?("max_per_issue_per_minute", v), do: is_integer(v) and v in 0..10_000
  defp filter_value?("clients", nil), do: true

  defp filter_value?("clients", v),
    do: is_list(v) and length(v) <= 100 and Enum.all?(v, &is_binary/1)

  @doc "The env's attachment limits, cached per node for 10 s. App DB unreachable: the defaults, cached for 2 s."
  @spec limits(String.t()) :: limits()
  def limits(env_id) do
    now = System.monotonic_time(:millisecond)

    case lookup(env_id) do
      {l, expires} when expires > now -> l
      _ -> load(env_id, now)
    end
  end

  defp lookup(env_id) do
    case :ets.lookup(@table, env_id) do
      [{_, l, expires}] -> {l, expires}
      [] -> nil
    end
  rescue
    ArgumentError -> nil
  end

  defp load(env_id, now) do
    s =
      case Ket.Tenancy.get_environment(env_id) do
        nil -> @defaults
        env -> effective(env.settings)
      end

    put(env_id, to_limits(s), now + @ttl_ms)
  rescue
    e ->
      Logger.warning("crash settings of #{env_id} unavailable: #{Exception.message(e)}")
      put(env_id, to_limits(@defaults), now + 2_000)
  end

  defp to_limits(s),
    do: %{attachment: s["attachment_max_bytes"], minidump: s["minidump_max_bytes"]}

  defp put(env_id, l, expires) do
    :ets.insert(@table, {env_id, l, expires})
    l
  rescue
    ArgumentError -> l
  end

  @doc false
  def create, do: :ets.new(@table, [:set, :public, :named_table, read_concurrency: true])

  @doc false
  def topic, do: @topic

  @doc "Drops the cached limits of `env_id` on this node."
  @spec invalidate(String.t()) :: :ok
  def invalidate(env_id) do
    :ets.delete(@table, env_id)
    :ok
  rescue
    ArgumentError -> :ok
  end

  @doc "After the outermost commit: clears `env_id`'s cached limits on every node."
  @spec changed(String.t()) :: :ok
  def changed(env_id) do
    Ket.Repo.after_commit(fn ->
      invalidate(env_id)
      Phoenix.PubSub.broadcast(Ket.PubSub, @topic, {:crash_settings, env_id})
    end)
  end
end
