defmodule Ket.Users.Jobs.Squash.Sync do
  @moduledoc """
  The daily override squash (02 §8.4) on a backend whose `UPDATE` is synchronous (capability `update: :sync`,
  DuckDB and Doris; 11 §4.4): the steps of `Ket.Users.Jobs.Squash` with plain statements and nothing to wait for.
  The SQL is the same on both: months as `year * 100 + month`, the rewrite an `UPDATE … FROM` join (Doris takes
  no correlated subquery in `SET`).

  1. Discover the months whose events still carry a merged-away id of a pending override (latest row, `squashed =
     0`, not deleted, `created_at` before the cutoff), plus, in the current month, of *every* live override (late
     events).
  2. Per month, one `UPDATE events SET user_id = o.to_user_id FROM (<overrides>) AS o` over that month's rows of
     those ids, each in its own transaction.
  3. Restore the ids unmerged since the cutoff (`Ket.Users.Unmerge.restore_since/2`).
  4. `user_properties`: copy the merged ids' rows under the canonical id (versioned upsert, same versions), delete
     the old ones.
  5. Mark the pending overrides `squashed = 1, version = version + 1` in place: the table keeps one row per key and
     the canonical map is a view over it, so nothing else changes.

  Idempotent like the ClickHouse squash: discovery reads only rows still unrewritten.
  """
  alias Ket.Users.{Conn, Unmerge}

  @props ~w(env_id user_id key value value_type version is_deleted ts source_uuid)
  @match "o.env_id = events.env_id AND o.from_user_id = events.user_id"

  @doc "One run (opts as `Ket.Users.Jobs.Squash.run/1`); `{:ok, %{partitions: [yyyymm], statements, overrides}}`."
  @spec run(keyword) :: {:ok, map}
  def run(opts) do
    ch = Conn.ch(opts, :batch)
    at = opts[:at] || DateTime.utc_now()
    cutoff = at |> DateTime.add(-3600) |> DateTime.to_unix(:millisecond)
    p = %{"cutoff" => cutoff}
    current = month_start(DateTime.utc_now())

    # month (unix ms) => the overrides its update applies; the current month's live set holds every pending one
    plan =
      Map.merge(
        Map.new(
          months(ch, pending(ch, "env_id, from_user_id, to_user_id"), p, nil),
          &{&1, :pending}
        ),
        Map.new(months(ch, live(ch), %{}, current), &{&1, :live})
      )

    for {month, set} <- plan do
      {sql, params} =
        if set == :live,
          do: {live(ch), %{}},
          else: {pending(ch, "env_id, from_user_id, to_user_id"), p}

      update!(ch, sql, params, month)
    end

    Unmerge.restore_since(ch, cutoff)
    squash_properties(ch, p)

    {:ok,
     %{
       partitions: plan |> Map.keys() |> Enum.sort() |> Enum.map(&yyyymm/1),
       statements: map_size(plan),
       overrides: mark(ch, p)
     }}
  end

  defp d, do: Ket.Analytics.dialect()

  defp pending_where,
    do: "squashed = 0 AND is_deleted = 0 AND created_at < #{d().from_unix_ms("{cutoff:Int64}")}"

  defp pending(ch, cols),
    do: "SELECT #{cols} FROM #{ch.db}.user_id_overrides WHERE #{pending_where()}"

  defp live(ch),
    do:
      "SELECT env_id, from_user_id, to_user_id FROM #{ch.db}.user_id_overrides WHERE is_deleted = 0"

  # the months (unix ms of their first instant) holding events of the overrides' merged-away ids
  defp months(ch, overrides, params, since) do
    from = if since, do: "AND e.ts >= #{d().from_unix_ms("{since:Int64}")}", else: ""

    sql = """
    SELECT DISTINCT year(e.ts) * 100 + month(e.ts) FROM #{ch.db}.events AS e
    INNER JOIN (#{overrides}) AS o ON e.env_id = o.env_id AND e.user_id = o.from_user_id
    WHERE 1 = 1 #{from}
    """

    params = if since, do: Map.put(params, "since", since), else: params

    for [ym] <- query!(ch, sql, params),
        do: month_start(Date.new!(div(ym, 100), rem(ym, 100), 1))
  end

  defp update!(ch, overrides, params, month) do
    next =
      month |> DateTime.from_unix!(:millisecond) |> DateTime.to_date() |> Date.shift(month: 1)

    dialect = d()
    t = &dialect.from_unix_ms/1

    where = "ts >= #{t.("{m0:Int64}")} AND ts < #{t.("{m1:Int64}")} AND #{@match}"
    params = Map.merge(params, %{"m0" => month, "m1" => month_start(next)})

    :ok =
      Ket.Analytics.update("#{ch.db}.events", "user_id = o.to_user_id", {where, params},
        conn: ch.conn,
        from: "(#{overrides}) AS o"
      )
  end

  # 02 §8.4: copies keep their versions, so key conflicts resolve as before; a re-run copies nothing new
  defp squash_properties(ch, p) do
    copy = """
    SELECT p.env_id, o.to_user_id, p.key, p.value, p.value_type, p.version, p.is_deleted, p.ts, p.source_uuid
    FROM #{ch.db}.user_properties AS p
    INNER JOIN (#{pending(ch, "env_id, from_user_id, to_user_id")}) AS o
      ON p.env_id = o.env_id AND p.user_id = o.from_user_id
    """

    :ok =
      Ket.Analytics.insert_select("#{ch.db}.user_properties", {copy, p},
        conn: ch.conn,
        columns: @props
      )

    old =
      "EXISTS (SELECT 1 FROM (#{pending(ch, "env_id, from_user_id")}) AS o " <>
        "WHERE o.env_id = user_properties.env_id AND o.from_user_id = user_properties.user_id)"

    :ok = Ket.Analytics.delete("#{ch.db}.user_properties", {old, p}, conn: ch.conn)
  end

  defp mark(ch, p) do
    [[n]] = query!(ch, "SELECT count(*) FROM (#{pending(ch, "1")}) AS x", p)

    :ok =
      Ket.Analytics.update(
        "#{ch.db}.user_id_overrides",
        "squashed = 1, version = version + 1",
        {pending_where(), p},
        conn: ch.conn
      )

    n
  end

  defp month_start(%Date{} = d),
    do: d |> DateTime.new!(~T[00:00:00]) |> DateTime.to_unix(:millisecond)

  defp month_start(%DateTime{} = at),
    do: month_start(Date.beginning_of_month(DateTime.to_date(at)))

  defp yyyymm(ms), do: Calendar.strftime(DateTime.from_unix!(ms, :millisecond), "%Y%m")

  defp query!(ch, sql, params), do: Ket.Analytics.query!({sql, params}, conn: ch.conn).rows
end
