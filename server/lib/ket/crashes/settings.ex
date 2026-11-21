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
