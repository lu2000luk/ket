defmodule Ket.Messaging.Broadcasts.Outcomes do
  @moduledoc """
  The test-phase outcomes of a broadcast run per variant, the input of `Ket.Messaging.Broadcasts.Decide` (22 §5.2,
  #418): `recipients` (planned test recipients), and per recipient (a recipient counts once whatever its channels)
  `sent`, `delivered`, `opened`, `clicked`, `unsubscribed`, `complained`, `bounced` from the run's deliveries
  (`message_deliveries.run_id`, every status in a delivery's history counts: a click implies an open and a
  delivery; an `opened` entry marked `machine`, 22 §6.2, counts as sent and delivered but not as opened), plus `goals`, `revenue` and `revenue_sq` from the analytics backend when the metric needs them:
  recipients whose first goal event falls within `goal.within_ms` of their slot, revenue from the goal events'
  property path or the `revenue_events` table's reporting amount in the same window.

  As built: the goal's KEX `where` is not applied (KEX is not SQL; #420's stats apply it). Tests replace the
  analytics part with `config :ket, Ket.Messaging.Broadcasts.Outcomes, goals: fn run -> {:ok, %{variant =>
  %{goals, revenue, revenue_sq}}} end`.
  """
  import Ecto.Query, only: [from: 2]

  alias Ket.Messaging.{Audience, BroadcastRun, Delivery}
  alias Ket.Query.Prop

  @batch 5_000
  @sent ~w(sent delivered opened machine_opened clicked bounced complained unsubscribed)
  @delivered ~w(delivered opened machine_opened clicked complained unsubscribed)
  @opened ~w(opened clicked)

  @doc "`{:ok, %{variant => outcome}}` for run `r` (see the moduledoc)."
  @spec fetch(BroadcastRun.t()) :: {:ok, %{String.t() => map()}} | {:error, Ket.Error.t()}
  def fetch(%BroadcastRun{} = r) do
    base = Map.new(r.counts["variants"] || %{}, fn {k, n} -> {k, %{"recipients" => n}} end)
    sends = r |> users(nil, %{}) |> per_variant()

    with {:ok, goals} <- goals(r) do
      {:ok,
       Enum.reduce([sends, goals], base, fn m, acc ->
         Map.merge(acc, m, fn _k, a, b -> Map.merge(a, b) end)
       end)}
    end
  end

  # every delivery of the run, folded per recipient into `{variant, statuses}`
  defp users(r, after_id, acc) do
    q =
      from(d in Delivery,
        where: d.run_id == ^r.id,
        order_by: d.id,
        limit: @batch,
        select: {d.id, d.user_id, d.variant, d.status, d.history}
      )

    q = if after_id, do: from(d in q, where: d.id > ^after_id), else: q
    rows = Ket.Repo.all(q)

    acc =
      Enum.reduce(rows, acc, fn {_, u, v, status, history}, acc ->
        seen = MapSet.new(seen(status, history))
        Map.update(acc, u, {v, seen}, fn {v0, s0} -> {v0 || v, MapSet.union(s0, seen)} end)
      end)

    if length(rows) == @batch, do: users(r, elem(List.last(rows), 0), acc), else: acc
  end

  # the statuses a delivery went through; a machine open is `machine_opened`, and the current `opened` status counts
  # only through its history entry (which says whether it was a machine open)
  defp seen(status, history) do
    from_history =
      for %{"status" => s} = e <- List.wrap(history),
          do: if(s == "opened" and e["machine"] == true, do: "machine_opened", else: s)

    if status == "opened", do: from_history, else: [status | from_history]
  end

  defp per_variant(users) do
    Enum.reduce(users, %{}, fn {_u, {v, seen}}, acc ->
      flags = %{
        "sent" => hit?(seen, @sent),
        "delivered" => hit?(seen, @delivered) and not MapSet.member?(seen, "bounced"),
        "opened" => hit?(seen, @opened),
        "clicked" => MapSet.member?(seen, "clicked"),
        "unsubscribed" => MapSet.member?(seen, "unsubscribed"),
        "complained" => MapSet.member?(seen, "complained"),
        "bounced" => MapSet.member?(seen, "bounced")
      }

      Map.update(acc, v || "", tally(%{}, flags), &tally(&1, flags))
    end)
  end

  defp hit?(seen, statuses), do: Enum.any?(statuses, &MapSet.member?(seen, &1))

  defp tally(acc, flags),
    do: Enum.reduce(flags, acc, fn {k, on?}, a -> Map.update(a, k, n(on?), &(&1 + n(on?))) end)

  defp n(true), do: 1
  defp n(false), do: 0

  # --- goals (analytics) ----------------------------------------------------------------------------------------------

  defp goals(r) do
    metric = get_in(r.config, ["ab", "metric"])
    goal = r.config["goal"]

    cond do
      metric not in ~w(goal_rate revenue_per_recipient) or not is_map(goal) ->
        {:ok, %{}}

      is_function(cfg()[:goals], 1) ->
        cfg()[:goals].(r)

      true ->
        query_goals(r, goal)
    end
  end

  defp cfg, do: Application.get_env(:ket, __MODULE__, [])

  defp query_goals(r, goal) do
    d = Ket.Analytics.dialect()

    with {:ok, st} <- Audience.st(r.env_id, []) do
      from = DateTime.to_unix(r.at, :millisecond)
      within = goal["within_ms"]
      to = DateTime.to_unix(r.test_sent_at || DateTime.utc_now(), :millisecond) + within
      {rev, rev_src} = revenue(goal, st, d)

      recipients = """
      SELECT user_id, variant, #{d.to_unix_ms("slot_at")} AS slot_ms
      FROM #{d.final("#{st.ctx.database}.broadcast_recipients")}
      WHERE env_id = {env:UUID} AND run_id = {run:UUID} AND phase = 'test'
      """

      goals = """
      SELECT #{st.ctx.canon_fn}(user_id) AS uid, #{d.to_unix_ms("ts")} AS ts_ms, #{rev} AS amt
      FROM #{st.ctx.database}.events
      WHERE env_id = {env:UUID} AND event = {goal:String}
        AND ts >= #{d.from_unix_ms("{from:Int64}")} AND ts < #{d.from_unix_ms("{to:Int64}")}
      """

      # per converting recipient: only goal events in [slot, slot + within] count (and carry revenue)
      per_user = """
      SELECT r.variant AS variant, r.user_id AS ruser, min(r.slot_ms) AS s_ms, sum(g.amt) AS urev
      FROM (#{recipients}) AS r
      INNER JOIN (#{goals}) AS g ON g.uid = r.user_id
      WHERE g.ts_ms >= r.slot_ms AND g.ts_ms - r.slot_ms <= {within:Int64}
      GROUP BY r.variant, r.user_id
      """

      sql = """
      SELECT p.variant, count(*), sum(p.urev), sum(p.urev * p.urev)
      FROM (#{rev_layer(per_user, rev_src)}) AS p
      GROUP BY p.variant
      """

      params = %{
        "env" => st.ctx.env_id,
        "run" => Audience.uuid!(r.id, "bcr"),
        "goal" => goal["event"],
        "from" => from,
        "to" => to,
        "within" => within
      }

      with {:ok, rows} <- Audience.query(st, sql, params) do
        {:ok,
         Map.new(rows, fn [v, n, sum, sq] ->
           {v, %{"goals" => num(n), "revenue" => num(sum), "revenue_sq" => num(sq)}}
         end)}
      end
    end
  end

  # revenue per converting user: the goal events' property, or the revenue table's reporting amount
  defp revenue(%{"revenue" => "revenue_table"}, st, d) do
    sub = """
    SELECT #{st.ctx.canon_fn}(user_id) AS ruid, #{d.to_unix_ms("ts")} AS ts_ms,
      reporting_amount_micros / 1000000.0 AS amount
    FROM #{d.final("#{st.ctx.database}.revenue_events")}
    WHERE env_id = {env:UUID} AND ts >= #{d.from_unix_ms("{from:Int64}")} AND ts < #{d.from_unix_ms("{to:Int64}")}
    """

    {"0", {:table, sub}}
  end

  defp revenue(%{"revenue" => path}, _st, _d) when is_binary(path) and path != "none" do
    case Prop.resolve("event", String.replace_prefix(path, "properties.", "")) do
      {:ok, ref} ->
        {_s, _present, numeric} = Prop.exprs(ref)
        {"coalesce(#{numeric}, 0)", :events}

      _ ->
        {"0", :none}
    end
  end

  defp revenue(_goal, _st, _d), do: {"0", :none}

  # revenue-table amounts of each converting recipient, also only within [slot, slot + within]
  defp rev_layer(per_user, {:table, sub}) do
    """
    SELECT u.variant AS variant, u.ruser AS ruser,
      sum(CASE WHEN rv.ts_ms >= u.s_ms AND rv.ts_ms - u.s_ms <= {within:Int64} THEN rv.amount ELSE 0 END) AS urev
    FROM (#{per_user}) AS u
    LEFT JOIN (#{sub}) AS rv ON rv.ruid = u.ruser
    GROUP BY u.variant, u.ruser
    """
  end

  defp rev_layer(per_user, _), do: per_user

  defp num(nil), do: 0
  defp num(n) when is_number(n), do: n

  defp num(n) when is_binary(n) do
    case Float.parse(n) do
      {f, _} -> f
      :error -> 0
    end
  end
end
