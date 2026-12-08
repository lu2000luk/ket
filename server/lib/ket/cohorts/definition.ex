defmodule Ket.Cohorts.Definition do
  @moduledoc """
  Cohort definitions (02 §10.6): checking at save, and the member SELECT of a dynamic cohort.

  Dynamic: `%{"match" => "all" | "any", "rules" => [rule]}` (1..20 rules), rules shaped like insight filters:

    * `%{"scope" => "user", "prop" => key, "op" => op, "value" => v}`: a user property (any filter operator)
    * `%{"scope" => "cohort", "op" => "in" | "nin", "value" => "coh_..."}`: a nested cohort of the same project
      (nesting depth ≤ 3, checked by `Ket.Cohorts` against the stored cohorts)
    * `%{"scope" => "behavior", "event" => e, "op" => op, "value" => n, "days" => d}`: the event in the last `d`
      days (today, UTC, included): `op` `gte | gt | lt | lte | eq` compares the count with `n` (`lt 1` / `eq 0` is
      "did not do"); `first` (no `value`) means the user's first `e` ever falls in those days
    * `%{"scope" => "behavior", "op" => "sequence", "event" => a, "then" => b, "within_days" => n, "days" => d}`:
      did `a`, then `b` at most `n` days later, both in the last `d` days (a two-step `windowFunnel` over raw
      events, bots excluded). Not in 02 §10.6; PostHog's "completed a sequence" cohort criterion.
    * `%{"scope" => "behavior", "op" => "first_seen_within", "event" => e, "within_days" => n}`: the user's first
      `e` is at most `n` days after the user was first seen (the lifecycle `$activated` segment, 05 §12.4)
    * `%{"scope" => "activity", "op" => op, "value" => n, "days" => d, "offset_days" => o}`: the number of distinct
      days with any event in the `d` days that end `o` days ago (default 0: today included), `op` as above;
      `%{"scope" => "activity", "op" => "first", "days" => d}`: first seen in the last `d` days (05 §12.4). Activity
      leaves out `$cohort_entered` / `$cohort_exited`, which materialization itself emits.

  Static: `%{"id_type" => "app_user_id" | "distinct_id" | "user_id", "ids" => [id]}` (1..100 000 distinct ids),
  derived to user ids at each materialization (`Ket.ID.derive_user/3`; `user_id` takes `usr_` ids as they are),
  so a later merge moves them to the canonical id.

  Static from an insight ("save as cohort", `Ket.Cohorts.Actors`): `%{"insight" => %{"env_id", "query", "select",
  "now"}}`: the actors of one trends bucket, funnel step or retention cell of `query` in env `env_id`, with the
  clock frozen at `now` (epoch ms) so a relative range keeps meaning the range the user saw. It has members in that
  env only. The query runs once per env (again after an edit); later runs keep those members, canonicalized, so the
  list does not drift with late events or empty when the events expire.

  The SELECT runs over the env's known users (`users`) and yields canonical user ids (`ket_canon`). All values are
  bound params (`Ket.Query.Params`).
  """
  alias Ket.Error
  alias Ket.Query.{Ctx, Filter, Limits, Params, Vocab}

  @max_rules 20
  @max_static 100_000
  @max_days 1100
  @counts ~w(gte gt lt lte eq)
  # not user activity: materialization emits them (`Ket.Cohorts`), so counting them would feed back
  @internal ~w($cohort_entered $cohort_exited)

  @doc "Checks and normalizes a definition to string keys."
  @spec check(:dynamic | :static, term) :: {:ok, map} | {:error, Error.t()}
  def check(kind, definition) when is_map(definition) do
    # one key form for input from the Op (atoms) and from the app DB (strings)
    definition |> Jason.encode!() |> Jason.decode!() |> do_check(kind)
  end

  def check(_kind, _), do: bad("definition must be an object")

  defp do_check(%{"rules" => rules} = d, :dynamic) when is_list(rules) do
    match = Map.get(d, "match", "all")

    with :ok <- only(d, ~w(match rules)),
         :ok <- ensure(match in ~w(all any), "match is all or any"),
         :ok <- ensure(rules != [] and length(rules) <= @max_rules, "1..#{@max_rules} rules"),
         {:ok, rules} <- all(rules, &rule/1) do
      {:ok, %{"match" => match, "rules" => rules}}
    end
  end

  defp do_check(%{"ids" => ids} = d, :static) when is_list(ids) do
    type = Map.get(d, "id_type", "app_user_id")
    ids = Enum.uniq(ids)

    with :ok <- only(d, ~w(id_type ids)),
         :ok <-
           ensure(
             type in ~w(app_user_id distinct_id user_id),
             "id_type is app_user_id, distinct_id or user_id"
           ),
         :ok <- ensure(ids != [] and length(ids) <= @max_static, "1..#{@max_static} ids"),
         :ok <-
           ensure(
             Enum.all?(ids, &(is_binary(&1) and byte_size(&1) in 1..200)),
             "ids are strings of 1..200 bytes"
           ),
         :ok <-
           ensure(
             type != "user_id" or Enum.all?(ids, &match?({:ok, _}, Ket.ID.decode(&1, "usr"))),
             "user_id ids are usr_ ids"
           ) do
      {:ok, %{"id_type" => type, "ids" => ids}}
    end
  end

  defp do_check(%{"insight" => %{} = i} = d, :static) do
    with :ok <- only(d, ~w(insight)),
         :ok <- only(i, ~w(env_id query select now)),
         :ok <- ensure(match?({:ok, _}, Ecto.UUID.cast(i["env_id"])), "insight.env_id is a UUID"),
         :ok <-
           ensure(is_map(i["query"]) and is_map(i["select"]), "insight needs query and select"),
         :ok <- ensure(is_integer(i["now"]) and i["now"] > 0, "insight.now is epoch ms"),
         do: {:ok, %{"insight" => i}}
  end

  defp do_check(_, :dynamic), do: bad("a dynamic definition needs rules")
  defp do_check(_, :static), do: bad("a static definition needs ids")

  defp rule(%{"scope" => "user"} = r) do
    with :ok <- only(r, ~w(scope prop op value)),
         :ok <- ensure(r["op"] in Vocab.ops(), "unknown operator"),
         {:ok, _} <- Filter.check(filter(r), Limits.defaults()),
         do: {:ok, r}
  end

  defp rule(%{"scope" => "cohort", "value" => "coh_" <> _} = r) do
    with :ok <- only(r, ~w(scope op value)),
         {:ok, _} <- Filter.check(filter(r), Limits.defaults()),
         do: {:ok, r}
  end

  defp rule(%{"scope" => "cohort"}), do: bad("a cohort rule takes op in or nin and a coh_ id")

  defp rule(%{"scope" => "behavior", "op" => "first"} = r) do
    with :ok <- only(r, ~w(scope event op days)),
         :ok <- event(r["event"]),
         :ok <- days(r["days"]),
         do: {:ok, r}
  end

  defp rule(%{"scope" => "behavior", "op" => "sequence"} = r) do
    with :ok <- only(r, ~w(scope event then within_days op days)),
         :ok <- event(r["event"]),
         :ok <- event(r["then"]),
         :ok <- days(r["days"]),
         :ok <- ensure(r["within_days"] in 1..365, "within_days is 1..365"),
         do: {:ok, r}
  end

  defp rule(%{"scope" => "behavior", "op" => "first_seen_within"} = r) do
    with :ok <- only(r, ~w(scope event op within_days)),
         :ok <- event(r["event"]),
         :ok <- ensure(r["within_days"] in 0..365, "within_days is 0..365"),
         do: {:ok, r}
  end

  defp rule(%{"scope" => "behavior", "op" => op, "value" => n} = r) when op in @counts do
    with :ok <- only(r, ~w(scope event op value days)),
         :ok <- event(r["event"]),
         :ok <- ensure(is_integer(n) and n in 0..1_000_000_000, "value is a count"),
         :ok <- days(r["days"]),
         do: {:ok, r}
  end

  defp rule(%{"scope" => "behavior"}),
    do:
      bad(
        "a behavior rule takes event, op (gte gt lt lte eq with value, first, or sequence with then and within_days) and days, or op first_seen_within with within_days"
      )

  defp rule(%{"scope" => "activity", "op" => "first"} = r) do
    with :ok <- only(r, ~w(scope op days)), :ok <- days(r["days"]), do: {:ok, r}
  end

  defp rule(%{"scope" => "activity", "op" => op, "value" => n} = r) when op in @counts do
    offset = Map.get(r, "offset_days", 0)

    with :ok <- only(r, ~w(scope op value days offset_days)),
         :ok <- ensure(is_integer(n) and n in 0..@max_days, "value is a number of days"),
         :ok <- days(r["days"]),
         :ok <-
           ensure(is_integer(offset) and offset in 0..@max_days, "offset_days is 0..#{@max_days}"),
         do: {:ok, r}
  end

  defp rule(%{"scope" => "activity"}),
    do:
      bad(
        "an activity rule takes op (gte gt lt lte eq with value, or first) and days, optionally offset_days"
      )

  defp rule(_), do: bad("a rule's scope is user, cohort, behavior or activity")

  defp only(m, keys), do: ensure(map_size(Map.drop(m, keys)) == 0, "unknown field")

  defp event(e), do: ensure(is_binary(e) and byte_size(e) in 1..200, "event is a name")

  defp days(d), do: ensure(is_integer(d) and d in 1..@max_days, "days is 1..#{@max_days}")

  defp filter(r), do: %{scope: r["scope"], prop: r["prop"], op: r["op"], value: r["value"]}

  @doc "The `coh_` ids a dynamic definition references."
  @spec refs(map) :: [String.t()]
  def refs(%{"rules" => rules}), do: for(%{"scope" => "cohort", "value" => id} <- rules, do: id)
  def refs(_), do: []

  # ---- compilation ----

  @doc "The SELECT of a dynamic cohort's canonical member ids (column `user_id`) and its params."
  @spec select_sql(map, Ctx.t()) :: {String.t(), map}
  def select_sql(%{"match" => match, "rules" => rules}, ctx) do
    params = Params.new(ctx.env_id, "UTC", ctx.now)
    {preds, params} = Enum.map_reduce(rules, params, &rule_sql(&1, ctx, &2))
    where = Enum.map_join(preds, if(match == "any", do: " OR ", else: " AND "), &"(#{&1})")

    sql = """
    SELECT user_id FROM (
      SELECT DISTINCT cu AS user_id
      FROM (SELECT #{ctx.canon_fn}(user_id) AS cu FROM #{ctx.database}.users WHERE env_id = {env:UUID})
    )
    WHERE #{where}
    """

    {sql, params.map}
  end

  # did `event`, then `then` within `within_days`, inside the last `days` days
  defp rule_sql(%{"scope" => "behavior", "op" => "sequence"} = r, ctx, params) do
    {a, params} = Params.bind(params, r["event"], "String")
    {b, params} = Params.bind(params, r["then"], "String")
    {w, params} = Params.bind(params, r["within_days"] * 86_400, "UInt64")
    {d, params} = Params.bind(params, r["days"], "Int64")
    since = "subtractDays(toDate(fromUnixTimestamp64Milli({now:Int64}), 'UTC'), #{d})"

    sub = """
    SELECT #{ctx.canon_fn}(user_id) FROM #{ctx.database}.events
    WHERE env_id = {env:UUID} AND event IN (#{a}, #{b}) AND toDate(ts, 'UTC') > #{since} AND is_bot = 0
    GROUP BY #{ctx.canon_fn}(user_id)
    HAVING windowFunnel(#{w})(toDateTime(ts), event = #{a}, event = #{b}) = 2
    """

    {"user_id IN (#{sub})", params}
  end

  # every user's count is >= 0, none is < 0 (users without the event have no counts row, so IN would miss them)
  defp rule_sql(%{"scope" => s, "op" => "gte", "value" => 0}, _ctx, params)
       when s in ~w(behavior activity),
       do: {"1", params}

  defp rule_sql(%{"scope" => s, "op" => "lt", "value" => 0}, _ctx, params)
       when s in ~w(behavior activity),
       do: {"0", params}

  # the first `event` day is at most `within_days` after the first day with any (non-internal) event
  defp rule_sql(%{"scope" => "behavior", "op" => "first_seen_within"} = r, ctx, params) do
    {e, params} = Params.bind(params, r["event"], "String")
    {w, params} = Params.bind(params, r["within_days"], "Int64")
    {x, params} = Params.bind(params, @internal, "Array(String)")

    sub = """
    SELECT #{ctx.canon_fn}(user_id) FROM #{ctx.database}.user_event_counts
    WHERE env_id = {env:UUID} AND event NOT IN #{x}
    GROUP BY #{ctx.canon_fn}(user_id)
    HAVING countIf(event = #{e}) > 0 AND subtractDays(minIf(day, event = #{e}), #{w}) <= min(day)
    """

    {"user_id IN (#{sub})", params}
  end

  defp rule_sql(%{"scope" => "activity", "op" => "first"} = r, ctx, params) do
    {d, params} = Params.bind(params, r["days"], "Int64")
    {x, params} = Params.bind(params, @internal, "Array(String)")

    sub = """
    SELECT #{ctx.canon_fn}(user_id) FROM #{ctx.database}.user_event_counts
    WHERE env_id = {env:UUID} AND event NOT IN #{x}
    GROUP BY #{ctx.canon_fn}(user_id) HAVING min(day) > #{ago(d)}
    """

    {"user_id IN (#{sub})", params}
  end

  # distinct active days in (today - offset - days, today - offset]
  defp rule_sql(%{"scope" => "activity", "op" => op, "value" => n} = r, ctx, params) do
    offset = Map.get(r, "offset_days", 0)
    {from, params} = Params.bind(params, offset + r["days"], "Int64")
    {to, params} = Params.bind(params, offset, "Int64")
    {x, params} = Params.bind(params, @internal, "Array(String)")
    window = " AND day > #{ago(from)} AND day <= #{ago(to)}"

    {window, having, neg, params} =
      count(op, n, window, params, Ket.Analytics.dialect().uniq("day", :exact, nil))

    sub = """
    SELECT #{ctx.canon_fn}(user_id) FROM #{ctx.database}.user_event_counts
    WHERE env_id = {env:UUID} AND event NOT IN #{x}#{window}
    GROUP BY #{ctx.canon_fn}(user_id) HAVING #{having}
    """

    {"user_id #{if neg, do: "NOT ", else: ""}IN (#{sub})", params}
  end

  defp rule_sql(%{"scope" => "behavior"} = r, ctx, params) do
    {e, params} = Params.bind(params, r["event"], "String")
    {d, params} = Params.bind(params, r["days"], "Int64")
    since = "subtractDays(toDate(fromUnixTimestamp64Milli({now:Int64}), 'UTC'), #{d})"

    # `first`: the user's first day ever, so the window applies after grouping
    {window, having, neg, params} =
      case r do
        %{"op" => "first"} -> {"", "min(day) > #{since}", false, params}
        %{"op" => op, "value" => n} -> count(op, n, " AND day > #{since}", params, "sum(count)")
      end

    sub = """
    SELECT #{ctx.canon_fn}(user_id) FROM #{ctx.database}.user_event_counts
    WHERE env_id = {env:UUID} AND event = #{e}#{window}
    GROUP BY #{ctx.canon_fn}(user_id) HAVING #{having}
    """

    {"user_id #{if neg, do: "NOT ", else: ""}IN (#{sub})", params}
  end

  defp rule_sql(r, ctx, params) do
    {:ok, f} = Filter.check(filter(r), Limits.defaults())
    Filter.sql(f, ctx, params)
  end

  # users without the event have count 0: `lt`, `lte` and `eq 0` are the complement of a positive-count set
  defp count("eq", 0, window, params, agg), do: {window, "#{agg} > 0", true, params}

  defp count(op, n, window, params, agg) do
    {p, params} = Params.bind(params, n, "Int64")

    case op do
      "gte" -> {window, "#{agg} >= #{p}", false, params}
      "gt" -> {window, "#{agg} > #{p}", false, params}
      "lt" -> {window, "#{agg} >= #{p}", true, params}
      "lte" -> {window, "#{agg} > #{p}", true, params}
      "eq" -> {window, "#{agg} = #{p}", false, params}
    end
  end

  # the UTC day `d` (a bound param) days before the query's `now`
  defp ago(d), do: "subtractDays(toDate(fromUnixTimestamp64Milli({now:Int64}), 'UTC'), #{d})"

  defp all(list, fun) do
    list
    |> Enum.reduce_while({:ok, []}, fn x, {:ok, acc} ->
      case fun.(x) do
        {:ok, y} -> {:cont, {:ok, [y | acc]}}
        error -> {:halt, error}
      end
    end)
    |> then(fn
      {:ok, acc} -> {:ok, Enum.reverse(acc)}
      error -> error
    end)
  end

  defp ensure(true, _), do: :ok
  defp ensure(false, msg), do: bad(msg)

  defp bad(msg), do: {:error, Error.new(:invalid_input, "invalid cohort definition: #{msg}")}
end
