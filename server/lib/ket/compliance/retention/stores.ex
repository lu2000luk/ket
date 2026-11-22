defmodule Ket.Compliance.Retention.Stores do
  @moduledoc """
  Where each retention kind lives (06 §5.5.2) and the deletes behind the retention jobs:

    * `apply_policy/3` (`ApplyRetention`, after a policy got shorter): one lightweight
      `DELETE FROM <t> WHERE env_id = … AND <ts> < cutoff` per ClickHouse table of the kind, and the kind's objects
      (`Ket.Compliance.ObjectRefs.purge_before/4`).
    * `apply_fixed/1` (the daily `ApplyRetention` cron): tables with a fixed TTL instead of a per-row
      `retention_days` (`script_invocations`, 30 days) get the same DELETE for every env whose policy is shorter.
    * `purge_app_data/1` (`PurgeAppData`, daily): audit entries past `audit_entries` (per env; org-level entries
      and envs without a policy use the default), and, for envs that set `user_kv` / `computed` inactive days, the
      User Store keys and per-user shard state (`Ket.UserKV.purge_inactive/3`) and per-user computed values
      (`Ket.Computed.purge_inactive/2`) without a write since then.

  Later stores add their tables here (`@ch`, `@objects`, `@app`): the app-DB `feedback` and `dsr_records`
  tables, `release_sessions`, `consent_records`, `deliveries`, agent transcripts.

  ClickHouse calls take `conn` (default `config :ket, Ket.Compliance.Retention, conn:`, else `Ket.CH.Write`).
  shortcut: one DELETE per local table, like DSR (06 §5.6.3); a sharded cluster needs it per shard.
  """
  require Logger

  alias Ket.Compliance.{ObjectRefs, Retention}
  alias Ket.Error

  # kind => [{table, timestamp expression}]
  @ch %{
    "events" => [
      {"events", "ts"},
      {"heatmap_points", "ts"},
      {"sessions", "end_ts"},
      {"user_event_counts", "toDateTime(day, 'UTC')"}
    ],
    "crash_occurrences" => [{"crash_occurrences", "ts"}],
    "feedback" => [{"feedback", "ts"}],
    "ai_requests" => [{"ai_requests", "ts"}],
    "flag_exposures" => [{"flag_exposures", "toDateTime(day, 'UTC')"}],
    "script_invocations" => [{"script_invocations", "ts"}]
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

  @doc "The ClickHouse tables of `kind` as `{table, ts_expression}`."
  @spec tables(String.t()) :: [{String.t(), String.t()}]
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
           {:ok, n} <- delete_objects(env_id, kind, cutoff, opts) do
        Logger.info("ket retention: applied #{kind} (#{days} d) to #{env_id}")
        {:ok, %{tables: length(tables(kind)), objects: n}}
      end
    else
      _ -> {:ok, %{tables: 0, objects: 0}}
    end
  end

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
    {:ok, bin} = Ket.ID.decode(env_id, "env")
    params = %{"env" => Ecto.UUID.cast!(bin), "cutoff" => cutoff}

    Enum.reduce_while(tables, :ok, fn {table, ts}, :ok ->
      sql =
        "DELETE FROM #{table} WHERE env_id = {env:UUID} AND #{ts} < toDateTime({cutoff:Int64}, 'UTC')"

      case ch_write(opts, sql, params) do
        :ok -> {:cont, :ok}
        e -> {:halt, e}
      end
    end)
  end

  defp delete_objects(env_id, kind, cutoff, opts) do
    case @objects[kind] do
      nil -> {:ok, 0}
      kinds -> ObjectRefs.purge_before(env_id, kinds, cutoff, conn: conn(opts))
    end
  end

  @doc """
  The daily app-DB purge. Returns the rows removed per kind (`audit_entries`, `user_kv`, `computed`), in keyset
  batches of 1,000.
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

    {:ok, %{"audit_entries" => audit, "user_kv" => user_kv, "computed" => computed}}
  end

  # repeats a batch delete `fun.(limit)` until a batch is short
  defp drain(fun, acc \\ 0) do
    case fun.(1_000) do
      1_000 -> drain(fun, acc + 1_000)
      n -> acc + n
    end
  end

  defp ch_write(opts, sql, params) do
    case Ch.query(conn(opts), sql, params) do
      {:ok, _} -> :ok
      {:error, _} -> {:error, Error.new(:unavailable, "analytics store unavailable")}
    end
  catch
    :exit, _ -> {:error, Error.new(:unavailable, "analytics store unavailable")}
  end

  defp conn(opts),
    do:
      opts[:conn] || Application.get_env(:ket, Ket.Compliance.Retention, [])[:conn] ||
        Ket.CH.Write
end
