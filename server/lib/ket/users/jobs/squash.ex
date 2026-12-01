defmodule Ket.Users.Jobs.Squash do
  @moduledoc """
  Daily override squash (02 §8.4, spike S8): rewrites `events.user_id` from merged-away ids to their canonical id with
  literal mappings, so an event stays canonical after its override leaves the 90-day dictionary window.

  One run, all envs together:
  1. If a mutation of `events` is still running, snooze (one concurrent mutation per table, 02 §8 risks); a failed
     one fails the job until someone kills it (`KILL MUTATION`).
  2. Discover `{partition, env, from, to}` for the pending overrides (latest version, `squashed = 0`, not deleted,
     `created_at` before the cutoff = job insert time - 1 h), plus, in the current month partition, rows of *every*
     live override (late events, §8.4 step 4).
  3. Per month partition, one `ALTER TABLE … UPDATE user_id = toUUID(transform(toString(user_id), […], […], …)) IN
     PARTITION ID … WHERE (env_id, user_id) IN (…)` (≤ 50k pairs each, no `ON CLUSTER`: the Replicated table
     replicates the mutation, S8 finding 3).
  4. Wait for the mutations (`system.mutations`, every replica on a cluster); past the wait budget, snooze and
     resume at 1. Then restore the ids unmerged since the cutoff (`Ket.Users.Unmerge.restore_since/2`; the cutoff
     stays the same across snoozes, so it covers every attempt): their pairs may have been discovered before the
     unmerge, so this run's mutation moved rows the unmerge's restore had already passed.
  5. `user_properties`: copy the merged ids' rows under the canonical id (same versions), lightweight-delete the old.
  6. Mark the pending overrides `squashed = 1` (a version + 1 row, same `created_at`, so the dictionary does not
     change), then `SYSTEM RELOAD DICTIONARY` to evict entries that left the window (S-I1).

  Every step is idempotent and discovery reads what is still unrewritten in ClickHouse, so a resumed or retried run
  issues statements only for the rows a crash left behind (normally none: one mutation per partition per day).
  A backend whose updates are synchronous (capability `update: :sync`, DuckDB) runs `Ket.Users.Jobs.Squash.Sync`
  instead: the same steps as plain `UPDATE`s, nothing to wait for.
  v1 issues `ALTER … UPDATE`; lightweight `UPDATE` is beta on 25.8 (S8 verdict). Scheduled by `cron/0`
  through `Ket.Users.jobs/0` on the `Ket.Jobs` instance.
  """
  use Oban.Worker,
    queue: :ch_maint,
    max_attempts: 5,
    unique: [period: :infinity, states: :incomplete]

  alias Ket.Users.{Conn, Unmerge}
  alias Ket.Users.Jobs.Squash.Sync

  @max_pairs 50_000
  @big [max_query_size: 268_435_456, mutations_sync: 0]
  # the right side is every live override: spill to disk instead of one in-memory hash table
  @join [join_algorithm: "grace_hash", max_bytes_in_join: 1_000_000_000]
  @uuid ~r/\A[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\z/

  @doc "The `Oban.Cron` crontab entry: daily at 03:00 UTC."
  def cron, do: {"0 3 * * *", __MODULE__}

  @impl Oban.Worker
  def perform(%Oban.Job{inserted_at: at}), do: run(at: at)

  @doc """
  One run. Opts: `:at` (when the run started, default now; the job passes its `inserted_at`), `:conn`, `:database`,
  `:cluster` (`Ket.Users.Conn`), `:poll_ms` (2000), `:wait_ms` (wait budget before snoozing, 30 min), `:snooze_s` (300).
  Returns `{:ok, %{partitions: [id], statements: n, overrides: n}}`, `{:snooze, s}` or `{:error, reason}`.
  """
  def run(opts \\ []) do
    if Ket.Analytics.capabilities().update == :sync, do: Sync.run(opts), else: mutate(opts)
  end

  defp mutate(opts) do
    ch = Conn.ch(opts, :batch)
    at = opts[:at] || DateTime.utc_now()
    cutoff = at |> DateTime.add(-3600) |> DateTime.to_unix(:millisecond)
    deadline = System.monotonic_time(:millisecond) + Keyword.get(opts, :wait_ms, 1_800_000)
    poll = Keyword.get(opts, :poll_ms, 2_000)

    with :idle <- status(ch),
         plan = discover(ch, cutoff),
         n = issue(ch, plan),
         :idle <- await(ch, poll, deadline) do
      # since the cutoff, not this attempt's start: an earlier attempt (before a snooze) may have issued a
      # mutation built from pairs found before an unmerge; the hour before the job also absorbs clock skew
      Unmerge.restore_since(ch, cutoff)
      squash_properties(ch, cutoff)

      {:ok,
       %{
         partitions: plan |> Map.keys() |> Enum.sort(),
         statements: n,
         overrides: mark(ch, cutoff)
       }}
    else
      :busy -> {:snooze, Keyword.get(opts, :snooze_s, 300)}
      {:failed, reason} -> {:error, "events mutation failed: " <> reason}
    end
  end

  # latest version of every override still to squash
  defp pending(ch, cols),
    do: """
    SELECT #{cols} FROM #{ch.db}.user_id_overrides FINAL
    WHERE squashed = 0 AND is_deleted = 0 AND created_at < fromUnixTimestamp64Milli({cutoff:Int64}, 'UTC')
    """

  defp discover(ch, cutoff) do
    overrides = pending(ch, "env_id, from_user_id, to_user_id")

    live =
      "SELECT env_id, from_user_id, to_user_id FROM #{ch.db}.user_id_overrides FINAL WHERE is_deleted = 0"

    (query!(ch, pairs_sql(ch, overrides, ""), %{"cutoff" => cutoff}, @join) ++
       query!(ch, pairs_sql(ch, live, "WHERE toYYYYMM(e.ts) = toYYYYMM(now())"), %{}, @join))
    |> Enum.uniq()
    |> Enum.group_by(&hd/1, fn [_, e, f, t] -> {e, f, t} end)
  end

  defp pairs_sql(ch, overrides, where),
    do: """
    SELECT e._partition_id, toString(e.env_id), toString(e.user_id), toString(o.to_user_id)
    FROM #{ch.db}.events AS e
    INNER JOIN (#{overrides}) AS o ON e.env_id = o.env_id AND e.user_id = o.from_user_id
    #{where}
    GROUP BY e._partition_id, e.env_id, e.user_id, o.to_user_id
    """

  defp issue(ch, plan) do
    for {partition, pairs} <- Enum.sort(plan),
        chunk <- pairs |> Enum.sort() |> Enum.chunk_every(@max_pairs),
        reduce: 0 do
      n ->
        query!(ch, statement(ch.db, partition, chunk), %{}, @big)
        n + 1
    end
  end

  @doc false
  # The S8 literal-mapping mutation for one partition; pairs are `{env, from, to}` UUID strings.
  def statement(db, partition, pairs) do
    for {e, f, t} <- pairs,
        u <- [e, f, t],
        not Regex.match?(@uuid, u),
        do: raise(ArgumentError, u)

    if not Regex.match?(~r/\A[0-9]+\z/, partition), do: raise(ArgumentError, partition)

    froms = Enum.map_join(pairs, ",", fn {_, f, _} -> "'#{f}'" end)
    tos = Enum.map_join(pairs, ",", fn {_, _, t} -> "'#{t}'" end)
    keys = Enum.map_join(pairs, ",", fn {e, f, _} -> "('#{e}','#{f}')" end)

    # transform() has no UUID overload on 25.8 (S8 finding 1)
    "ALTER TABLE #{db}.events UPDATE user_id = toUUID(transform(toString(user_id), [#{froms}], [#{tos}], " <>
      "toString(user_id))) IN PARTITION ID '#{partition}' WHERE (env_id, user_id) IN (#{keys})"
  end

  defp mutations(%{cluster: nil}), do: "system.mutations"
  defp mutations(%{cluster: c}), do: "clusterAllReplicas('#{c}', system.mutations)"

  @doc false
  # :idle | :busy | {:failed, reason} for the events table's mutations
  def status(ch) do
    [[pending, reason]] =
      query!(
        ch,
        """
        SELECT countIf(NOT is_done), anyIf(latest_fail_reason, NOT is_done AND latest_fail_reason != '')
        FROM #{mutations(ch)} WHERE database = {d:String} AND table = 'events'
        """,
        %{"d" => ch.db}
      )

    cond do
      reason != "" -> {:failed, reason}
      pending > 0 -> :busy
      true -> :idle
    end
  end

  defp await(ch, poll, deadline) do
    case status(ch) do
      :busy ->
        if System.monotonic_time(:millisecond) < deadline,
          do: Process.sleep(poll) && await(ch, poll, deadline),
          else: :busy

      other ->
        other
    end
  end

  # 02 §8.4: copies keep their versions, so key conflicts resolve as before; a re-run copies nothing new
  defp squash_properties(ch, cutoff) do
    p = %{"cutoff" => cutoff}

    query!(
      ch,
      """
      INSERT INTO #{ch.db}.user_properties (env_id, user_id, key, value, value_type, version, is_deleted, ts, source_uuid)
      SELECT p.env_id, o.to_user_id, p.key, p.value, p.value_type, p.version, p.is_deleted, p.ts, p.source_uuid
      FROM #{ch.db}.user_properties AS p
      INNER JOIN (#{pending(ch, "env_id, from_user_id, to_user_id")}) AS o
        ON p.env_id = o.env_id AND p.user_id = o.from_user_id
      """,
      p
    )

    query!(
      ch,
      """
      SELECT DISTINCT toString(env_id), toString(user_id) FROM #{ch.db}.user_properties
      WHERE (env_id, user_id) IN (#{pending(ch, "env_id, from_user_id")})
      """,
      p
    )
    |> Enum.chunk_every(@max_pairs)
    |> Enum.each(fn chunk ->
      keys = Enum.map_join(chunk, ",", fn [e, u] -> "('#{e}','#{u}')" end)

      query!(
        ch,
        "DELETE FROM #{ch.db}.user_properties WHERE (env_id, user_id) IN (#{keys})",
        %{},
        max_query_size: 268_435_456
      )
    end)
  end

  defp mark(ch, cutoff) do
    [[n]] = query!(ch, "SELECT count() FROM (#{pending(ch, "1")})", %{"cutoff" => cutoff})

    query!(
      ch,
      """
      INSERT INTO #{ch.db}.user_id_overrides
        (env_id, from_user_id, to_user_id, from_distinct_id, reason, version, squashed, is_deleted, created_at)
      #{pending(ch, "env_id, from_user_id, to_user_id, from_distinct_id, reason, version + 1, 1, is_deleted, created_at")}
      """,
      %{"cutoff" => cutoff}
    )

    on_cluster = if ch.cluster, do: " ON CLUSTER #{ch.cluster}", else: ""
    query!(ch, "SYSTEM RELOAD DICTIONARY #{ch.db}.user_overrides_dict" <> on_cluster)
    n
  end

  defp query!(ch, sql, params \\ %{}, settings \\ []),
    do: Ket.Analytics.query!({sql, params}, conn: ch.conn, settings: settings).rows
end
