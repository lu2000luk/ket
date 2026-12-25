defmodule Ket.Compliance.Retention.Stores do
  @moduledoc """
  Where each retention kind lives (06 §5.5.2) and the deletes behind the retention jobs:

    * `apply_policy/3` (`ApplyRetention`, after a policy got shorter): one `Ket.Analytics.delete/3`
      (`env_id = … AND <ts> < cutoff`, in the backend's dialect) per analytics table of the kind, and the kind's objects
      (`Ket.Compliance.ObjectRefs.purge_before/4`).
    * `apply_fixed/1` (the daily `ApplyRetention` cron): tables with a fixed TTL instead of a per-row
      `retention_days` (`script_invocations`, 30 days) get the same DELETE for every env whose policy is shorter.
    * `purge_app_data/1` (`PurgeAppData`, daily): audit entries past `audit_entries` (per env; org-level entries
      and envs without a policy use the default), and, for envs that set `user_kv` / `computed` inactive days, the
      User Store keys and per-user shard state (`Ket.UserKV.purge_inactive/3`) and per-user computed values
      (`Ket.Computed.purge_inactive/2`) without a write since then.

  Later stores add their tables here (`@ch`, `@objects`, `@app`): the app-DB `feedback` and `dsr_records`
  tables, `release_sessions`, `consent_records`, `deliveries`, agent transcripts.

  ClickHouse calls take `conn` (default `config :ket, Ket.Compliance.Retention, conn:`, else `:write`).
  shortcut: one DELETE per local table, like DSR (06 §5.6.3); a sharded cluster needs it per shard.
  """
  require Logger

  alias Ket.Compliance.{DSR, ObjectRefs, Retention, Suppression, Tombstones}
  alias Ket.Error

  # kind => [{table, timestamp expression}]
  @ch %{
    "events" => [
      {"events", "ts"},
      {"heatmap_points", "ts"},
      {"sessions", "end_ts"},
      {"user_event_counts", {:date, "day"}}
    ],
    "crash_occurrences" => [{"crash_occurrences", "ts"}],
    "feedback" => [{"feedback", "ts"}],
    "ai_requests" => [{"ai_requests", "ts"}],
    "flag_exposures" => [{"flag_exposures", {:date, "day"}}],
    "script_invocations" => [{"script_invocations", "ts"}],
    "otel" => [{"otel_spans", "ts"}, {"otel_logs", "ts"}, {"otel_traces", {:date, "day"}}],
    "otel_metrics" => [{"otel_metrics", "ts"}],
    "deliveries" => [{"deliveries", "ts"}]
  }

  # per-user rollups of `events` (AggregatingMergeTree: no TTL possible) => their merge key; a row goes when the
  # key's merged max(last_seen) is past the cutoff, so unmerged partial rows of an active key stay
  @rollups %{
    "users" => "(env_id, user_id)",
    "user_devices" => "(env_id, user_id, device_id)",
    "user_platforms" => "(env_id, user_id, os, lib)"
  }

  # kinds whose tables keep a fixed TTL (days): policies below it are enforced by a daily DELETE
  @fixed %{"script_invocations" => 30}

  # kind => object_refs.kind values
  @objects %{
    "attachments" => ["attachments", "crash-dumps"],
    "feedback_media" => ["feedback-media"],
    "replay" => ["replay"]
  }

  @day 86_400

  @doc "Whether `kind` has ClickHouse tables or objects for `apply_policy/3`."
  @spec applies?(String.t()) :: boolean()
  def applies?(kind), do: Map.has_key?(@ch, kind) or Map.has_key?(@objects, kind)

  @doc "The analytics tables of `kind` as `{table, ts_column | {:date, day_column}}`."
  @spec tables(String.t()) :: [{String.t(), String.t() | {:date, String.t()}}]
  def tables(kind), do: Map.get(@ch, kind, [])

  @doc """
  Deletes `env_id`'s data of `kind` older than its current policy (at `opts[:now]`, unix seconds). A removed env
  or an off kind is a no-op. Returns the number of tables and objects handled.
  """
  @spec apply_policy(String.t(), String.t(), keyword()) ::
          {:ok, %{tables: non_neg_integer(), objects: non_neg_integer()}} | {:error, Error.t()}
  def apply_policy(env_id, kind, opts \\ []) do
    with %{} = env <- Ket.Tenancy.get_environment(env_id),
         days when is_integer(days) <- Retention.days(env, kind) do
      cutoff = (opts[:now] || System.os_time(:second)) - days * @day

      with :ok <- delete_tables(env_id, tables(kind), cutoff, opts),
           :ok <- delete_rollups(env_id, kind, cutoff, opts),
           {:ok, n} <- delete_objects(env_id, kind, cutoff, opts) do
        Logger.info("ket retention: applied #{kind} (#{days} d) to #{env_id}")
        {:ok, %{tables: length(tables(kind)), objects: n}}
      end
    else
      _ -> {:ok, %{tables: 0, objects: 0}}
    end
  end

  @doc """
  Whether a policy of `kind` is enforced today (ClickHouse tables or an app-DB purge). Object kinds are not: no
  store registers object refs yet.
  """
  @spec enforced?(String.t()) :: boolean()
  def enforced?(kind),
    do:
      Map.has_key?(@ch, kind) or
        kind in ~w(audit_entries user_kv computed dsr_records dsr_submissions dsr_submissions_spam)

  @doc """
  The daily sweep of the per-user rollups (`users`, `user_devices`, `user_platforms`): deletes every key whose last event is older
  than its stamped `retention_days`, since aggregating tables cannot carry a TTL.
  """
  @spec sweep_rollups(keyword()) :: :ok | {:error, Error.t()}
  def sweep_rollups(opts \\ []) do
    params = %{"now" => opts[:now] || System.os_time(:second)}
    d = Ket.Analytics.dialect()
    now = d.from_unix_s("{now:Int64}")

    Enum.reduce_while(@rollups, :ok, fn {table, key}, :ok ->
      where =
        if merged?() do
          "retention_days > 0 AND #{d.add_days("last_seen", "retention_days")} < #{now}"
        else
          """
          #{key} IN (SELECT #{key} FROM #{table} GROUP BY #{key}
            HAVING max(retention_days) > 0
              AND max(last_seen) + toIntervalDay(max(retention_days)) < #{now})
          """
        end

      case delete(opts, table, where, params) do
        :ok -> {:cont, :ok}
        e -> {:halt, e}
      end
    end)
  end

  # rollups written merged by the backend's writer (`rollups: :writer`, DuckDB): one row per key, so a key's
  # last_seen and retention_days are plain columns; ClickHouse merges partial states at read time
  defp merged?, do: Ket.Analytics.capabilities().rollups != :mv

  @doc "The fixed-TTL sweep: `apply_policy/3` for every policy shorter than its table's fixed TTL. Returns how many ran."
  @spec apply_fixed(keyword()) :: {:ok, non_neg_integer()} | {:error, Error.t()}
  def apply_fixed(opts \\ []) do
    due =
      for {env, kind, days} <- Retention.rows(Map.keys(@fixed)),
          days < @fixed[kind],
          do: {env, kind}

    Enum.reduce_while(due, {:ok, 0}, fn {env, kind}, {:ok, n} ->
      case apply_policy(env, kind, opts) do
        {:ok, _} -> {:cont, {:ok, n + 1}}
        e -> {:halt, e}
      end
    end)
  end

  defp delete_tables(env_id, tables, cutoff, opts) do
    params = %{"env" => env_uuid(env_id), "cutoff" => cutoff}
    d = Ket.Analytics.dialect()

    Enum.reduce_while(tables, :ok, fn {table, ts}, :ok ->
      where = "env_id = {env:UUID} AND #{ts_expr(d, ts)} < #{d.from_unix_s("{cutoff:Int64}")}"

      case delete(opts, table, where, params) do
        :ok -> {:cont, :ok}
        e -> {:halt, e}
      end
    end)
  end

  defp ts_expr(d, {:date, col}), do: d.to_datetime(col)
  defp ts_expr(_d, col), do: col

  defp delete_rollups(env_id, "events", cutoff, opts) do
    params = %{"env" => env_uuid(env_id), "cutoff" => cutoff}
    cut = Ket.Analytics.dialect().from_unix_s("{cutoff:Int64}")

    Enum.reduce_while(@rollups, :ok, fn {table, key}, :ok ->
      where =
        if merged?() do
          "env_id = {env:UUID} AND last_seen < #{cut}"
        else
          """
          env_id = {env:UUID} AND #{key} IN (SELECT #{key} FROM #{table}
            WHERE env_id = {env:UUID} GROUP BY #{key} HAVING max(last_seen) < #{cut})
          """
        end

      case delete(opts, table, where, params) do
        :ok -> {:cont, :ok}
        e -> {:halt, e}
      end
    end)
  end

  defp delete_rollups(_env_id, _kind, _cutoff, _opts), do: :ok

  defp env_uuid(env_id) do
    {:ok, bin} = Ket.ID.decode(env_id, "env")
    Ecto.UUID.cast!(bin)
  end

  defp delete_objects(env_id, kind, cutoff, opts) do
    case @objects[kind] do
      nil -> {:ok, 0}
      kinds -> ObjectRefs.purge_before(env_id, kinds, cutoff, conn: conn(opts))
    end
  end

  @doc """
  The daily app-DB purge. Returns the rows removed per kind (`audit_entries`, `user_kv`, `computed`,
  `dsr_records`: requests with their tasks, suppressions and objects), in keyset batches of 1,000; expired
  erasure watermarks go too.
  """
  @spec purge_app_data(keyword()) :: {:ok, %{String.t() => non_neg_integer()}}
  def purge_app_data(opts \\ []) do
    now = DateTime.from_unix!(opts[:now] || System.os_time(:second))
    cutoff = fn days -> DateTime.add(now, -days * @day) end

    audit_rows = Retention.rows("audit_entries")
    custom = Enum.map(audit_rows, &elem(&1, 0))

    audit =
      Enum.sum(
        for {env, _, days} <- audit_rows,
            do: drain(&Ket.Audit.purge({:env, env}, cutoff.(days), &1))
      ) +
        drain(
          &Ket.Audit.purge({:except, custom}, cutoff.(Retention.defaults()["audit_entries"]), &1)
        )

    user_kv =
      Enum.sum(
        for {env, _, days} <- Retention.rows("user_kv"),
            do: Ket.UserKV.purge_inactive(env, cutoff.(days), 1_000)
      )

    computed =
      Enum.sum(
        for {env, _, days} <- Retention.rows("computed"),
            do: Ket.Computed.purge_inactive(env, cutoff.(days))
      )

    dsr_rows = Retention.rows("dsr_records")

    dsr =
      Enum.sum(
        for {env, _, days} <- dsr_rows, do: drain(&dsr_purge({:env, env}, cutoff.(days), &1))
      ) +
        drain(
          &dsr_purge(
            {:except, Enum.map(dsr_rows, fn {env, _, _} -> env end)},
            cutoff.(Retention.defaults()["dsr_records"]),
            &1
          )
        )

    # expired erasure watermarks (06 §5.6.5: 30 days)
    Suppression.prune(now)
    Tombstones.prune(now)

    {:ok,
     %{
       "audit_entries" => audit,
       "user_kv" => user_kv,
       "computed" => computed,
       "dsr_records" => dsr
     }}
  end

  # `DSR.purge/2` deletes up to 1,000 requests per call
  defp dsr_purge(scope, cutoff, _limit), do: DSR.purge(scope, cutoff)

  # repeats a batch delete `fun.(limit)` until a batch is short
  defp drain(fun, acc \\ 0) do
    case fun.(1_000) do
      1_000 -> drain(fun, acc + 1_000)
      n -> acc + n
    end
  end

  # `Ket.Analytics.delete/3`: ClickHouse lightweight (waited for), DuckDB in slices (marking the table for the
  # physical purge's rewrite)
  defp delete(opts, table, where, params) do
    case Ket.Analytics.delete(table, {where, params}, conn: conn(opts)) do
      :ok -> :ok
      {:error, _} -> {:error, Error.new(:unavailable, "analytics store unavailable")}
    end
  catch
    :exit, _ -> {:error, Error.new(:unavailable, "analytics store unavailable")}
  end

  defp conn(opts),
    do:
      opts[:conn] || Application.get_env(:ket, Ket.Compliance.Retention, [])[:conn] ||
        :write
end
