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

  Static: `%{"id_type" => "app_user_id" | "distinct_id", "ids" => [id]}` (1..100 000 distinct ids), derived to user
  ids at each materialization (`Ket.ID.derive_user/3`), so a later merge moves them to the canonical id.

  The SELECT runs over the env's known users (`users`) and yields canonical user ids (`ket_canon`). All values are
  bound params (`Ket.Query.Params`).
  """
  alias Ket.Error
  alias Ket.Query.{Ctx, Filter, Limits, Params, Vocab}

  @max_rules 20
  @max_static 100_000
  @max_days 1100
  @counts ~w(gte gt lt lte eq)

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
           ensure(type in ~w(app_user_id distinct_id), "id_type is app_user_id or distinct_id"),
         :ok <- ensure(ids != [] and length(ids) <= @max_static, "1..#{@max_static} ids"),
         :ok <-
           ensure(
             Enum.all?(ids, &(is_binary(&1) and byte_size(&1) in 1..200)),
             "ids are strings of 1..200 bytes"
           ) do
      {:ok, %{"id_type" => type, "ids" => ids}}
    end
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

  defp rule(%{"scope" => "behavior", "op" => op, "value" => n} = r) when op in @counts do
    with :ok <- only(r, ~w(scope event op value days)),
         :ok <- event(r["event"]),
         :ok <- ensure(is_integer(n) and n in 0..1_000_000_000, "value is a count"),
         :ok <- days(r["days"]),
         do: {:ok, r}
  end

  defp rule(%{"scope" => "behavior"}),
    do: bad("a behavior rule takes event, op (gte gt lt lte eq with value, or first) and days")

  defp rule(_), do: bad("a rule's scope is user, cohort or behavior")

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

  defp rule_sql(%{"scope" => "behavior"} = r, ctx, params) do
    {e, params} = Params.bind(params, r["event"], "String")
    {d, params} = Params.bind(params, r["days"], "Int64")
    since = "subtractDays(toDate(fromUnixTimestamp64Milli({now:Int64}), 'UTC'), #{d})"

    # `first`: the user's first day ever, so the window applies after grouping
    {window, having, neg, params} =
      case r do
        %{"op" => "first"} -> {"", "min(day) > #{since}", false, params}
        %{"op" => op, "value" => n} -> count(op, n, " AND day > #{since}", params)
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
  defp count("eq", 0, window, params), do: {window, "sum(count) > 0", true, params}

  defp count(op, n, window, params) do
    {p, params} = Params.bind(params, n, "Int64")

    case op do
      "gte" -> {window, "sum(count) >= #{p}", false, params}
      "gt" -> {window, "sum(count) > #{p}", false, params}
      "lt" -> {window, "sum(count) >= #{p}", true, params}
      "lte" -> {window, "sum(count) > #{p}", true, params}
      "eq" -> {window, "sum(count) = #{p}", false, params}
    end
  end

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
