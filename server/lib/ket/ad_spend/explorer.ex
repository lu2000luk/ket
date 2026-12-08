defmodule Ket.AdSpend.Explorer do
  @moduledoc """
  The attribution explorer (22 §10.5, R-41b, #541): `attribution.compare` and `attribution.paths` for one goal (an
  event, saved or table goal of `Ket.AdSpend.Goals`; a table goal needs a person column for paths).

    * `compare/3`: every model side by side per `channel`, `channel_source`, `source` or `campaign`: conversions
      (credit sums), conversion rate (conversions per visitor whose session in the range carried the value), value
      (the goal's value in the reporting currency), share; and per value the influenced visitors and conversions
      (any in-window touch with that value before a conversion, whatever its credit).
    * `paths/3`: the top `limit` (≤ 100) ordered touch sequences per `channel`, `source` or `campaign` (consecutive
      repeats folded) with conversions, value, the median seconds from the first touch to the conversion and the
      share of conversions; `lengths` filters by length (1-4, 5 for 5+).

  Options of both: `lookback_days` (7, 14, 30, 60, 90 or 180; default 30), `exclude_direct` (default true: Direct
  sessions are no touch), `include_unattributed` (default false: conversions without a touch are left out),
  `repeat_conversions` (default false: the first conversion per user in the range), `filter_test_accounts` (default
  the ad spend setting), `filters` (on the conversions), `half_life_days` for `time_decay`.

  As built (#541): the statements are `Ket.Query.AdSpend`'s explorer kinds, over the same conversions, touches and
  `{model_credit_fn}` (`Ket.Query.Attribution.credits_sql/4`) as `ad_spend.report`; without a goal the first of the
  env's default goals is used. Paths are folded and grouped in SQL; a step is the touch's value as stored.
  """
  alias Ket.AdSpend.Report
  alias Ket.Error
  alias Ket.Query.AdSpend, as: Q
  alias Ket.Query.{Attribution, Result}

  @lookbacks [7, 14, 30, 60, 90, 180]
  @compare_by ~w(channel channel_source source campaign)
  @paths_by ~w(channel source campaign)
  @lengths [1, 2, 3, 4, 5]

  @doc "The lookback choices in days."
  def lookbacks, do: @lookbacks
  @doc "The `group_by` values of `attribution.compare`."
  def compare_by, do: @compare_by
  @doc "The `group_by` values of `attribution.paths`."
  def paths_by, do: @paths_by

  @doc """
  `attribution.compare` for `env` (`Ket.AdSpend.Roas.env/1`). `input`: the Op input (atom keys); `opts` as
  `Ket.AdSpend.Report.run/3`.
  """
  @spec compare(map, map, keyword) :: {:ok, map} | {:error, Error.t()}
  def compare(env, input, opts) do
    with {:ok, p} <- params(input, @compare_by, 50, 200),
         {:ok, s} <- prepare(env, input, p, opts),
         {:ok, [cmp, inf, vis, caps]} <-
           run(s, ~w(explorer_compare explorer_influence explorer_visitors explorer_caps)a) do
      {:ok, shape_compare(p, s, cmp, inf, vis, caps)}
    end
  end

  @doc "`attribution.paths` for `env`, as `compare/3`."
  @spec paths(map, map, keyword) :: {:ok, map} | {:error, Error.t()}
  def paths(env, input, opts) do
    with {:ok, p} <- params(input, @paths_by, 100, 100),
         {:ok, lengths} <- lengths(input[:lengths]),
         p = Map.put(p, :lengths, lengths),
         {:ok, s} <- prepare(env, input, p, opts),
         :ok <- person(s.goal),
         {:ok, [paths, caps]} <- run(s, ~w(explorer_paths explorer_caps)a) do
      {:ok, shape_paths(p, s, paths, caps)}
    end
  end

  # --- input ----------------------------------------------------------------------------------------------------

  defp params(input, group_bys, limit, max) do
    p = %{
      group_by: input[:group_by] || "channel",
      lookback: input[:lookback_days] || 30,
      half_life: input[:half_life_days] || 7,
      exclude_direct: input[:exclude_direct] != false,
      include_unattributed: input[:include_unattributed] == true,
      repeat: input[:repeat_conversions] == true,
      filter_test_accounts: Map.get(input, :filter_test_accounts),
      limit: input[:limit] || limit
    }

    checks = [
      {p.group_by in group_bys, "group_by is one of #{Enum.join(group_bys, ", ")}"},
      {p.lookback in @lookbacks, "lookback_days is one of #{Enum.join(@lookbacks, ", ")}"},
      {p.half_life in 1..90, "half_life_days must be 1..90"},
      {p.limit in 1..max, "limit must be 1..#{max}"}
    ]

    case Enum.find(checks, &(not elem(&1, 0))) do
      nil -> {:ok, p}
      {_, msg} -> bad(msg)
    end
  end

  defp lengths(nil), do: {:ok, @lengths}

  defp lengths(l) when is_list(l) and l != [] do
    if Enum.all?(l, &(&1 in @lengths)),
      do: {:ok, Enum.uniq(l)},
      else: bad("lengths are 1, 2, 3, 4 and 5 (5 or more)")
  end

  defp lengths(_), do: bad("lengths are 1, 2, 3, 4 and 5 (5 or more)")

  defp person(%{kind: "table", columns: c}) do
    if c["user_id"] || c["distinct_id"],
      do: :ok,
      else: bad("a table goal needs a user_id or distinct_id column for paths")
  end

  defp person(_), do: :ok

  # the goal (cast, resolved, value property and count set), the query parts and the statement options
  defp prepare(env, input, p, opts) do
    {exec, ctx_opts} = Keyword.split(opts, [:conn, :cache, :config_version, :executor])
    settings = env.settings

    test_accounts =
      if is_nil(p.filter_test_accounts),
        do: settings.filter_test_accounts,
        else: p.filter_test_accounts

    ctx_opts =
      Keyword.merge(ctx_opts,
        op: "attribution.#{if Map.has_key?(p, :lengths), do: "paths", else: "compare"}",
        test_account_filters: Report.tests(settings)
      )

    query = %{
      "date_range" => input[:date_range],
      "filters" => input[:filters],
      "exclude_test_accounts" => test_accounts
    }

    given = if input[:goal], do: [input[:goal]], else: nil

    with {:ok, [goal | _]} <- Report.goals(given, settings),
         goal = explorer_goal(goal, p),
         {:ok, q, prep, ctx} <- Q.prepare(query, ctx_opts),
         {:ok, compiled} <- Report.compile_goals([goal], ctx) do
      opts = %{
        goals: compiled,
        lookback: p.lookback,
        half_life: p.half_life,
        fx: Report.fx(env),
        dim: p.group_by,
        exclude_direct: p.exclude_direct,
        include_unattributed: p.include_unattributed,
        lengths: Map.get(p, :lengths, @lengths),
        limit: p.limit
      }

      {:ok,
       %{
         goal: goal,
         q: q,
         prep: prep,
         ctx: ctx,
         opts: opts,
         exec: exec,
         env: env,
         filter_test_accounts: test_accounts
       }}
    end
  end

  # the explorer counts the first conversion per user unless repeats are on; an event goal's value defaults to the
  # numeric `revenue` property
  defp explorer_goal(goal, p) do
    goal = Map.put(goal, :count, if(p.repeat, do: "total", else: "unique"))

    case goal do
      %{kind: "event", value_property: nil} -> %{goal | value_property: "revenue"}
      _ -> goal
    end
  end

  defp run(s, kinds),
    do:
      s.q
      |> Q.compile(s.prep, s.ctx, :current, s.opts, kinds)
      |> Ket.Insights.run_compiled(s.prep, s.ctx, s.exec)

  # --- output ---------------------------------------------------------------------------------------------------

  defp shape_compare(p, s, %Result{rows: rows}, %Result{rows: inf}, %Result{rows: vis}, caps) do
    models = Attribution.models()
    visitors = Map.new(vis, fn [dim, n] -> {dim, int(n)} end)
    influence = Map.new(inf, fn [dim, u, c] -> {dim, {int(u), int(c)}} end)

    credited =
      Enum.reduce(rows, %{}, fn [m, un, dim, n, amt], acc ->
        key = if int(un) == 1, do: :unattributed, else: dim
        put_in(acc, [Access.key(key, %{}), m], {num(n), num(amt)})
      end)

    {un, credited} = Map.pop(credited, :unattributed, %{})
    un = if p.include_unattributed, do: un, else: %{}

    totals =
      Map.new(models, fn m ->
        sum =
          Enum.reduce(
            [un | Map.values(credited)],
            {0.0, 0.0},
            &add(&2, Map.get(&1, m, {0.0, 0.0}))
          )

        {m, sum}
      end)

    dims = (Map.keys(credited) ++ Map.keys(influence)) |> Enum.uniq()

    out =
      dims
      |> Enum.map(fn dim ->
        by_model = Map.get(credited, dim, %{})
        {iu, ic} = Map.get(influence, dim, {0, 0})
        v = Map.get(visitors, dim, 0)

        dim
        |> fields(p.group_by)
        |> Map.merge(%{
          key: dim,
          visitors: v,
          influenced_visitors: iu,
          influenced_conversions: ic,
          models:
            Map.new(models, &{&1, model_cell(Map.get(by_model, &1, {0.0, 0.0}), v, totals[&1])})
        })
      end)
      |> Enum.sort_by(&{-&1.influenced_conversions, -best(&1), &1.key})
      |> Enum.take(p.limit)

    {total_n, total_v} = totals[hd(models)]

    base(p, s, caps)
    |> Map.merge(%{
      models: models,
      rows: out,
      unattributed:
        if(p.include_unattributed,
          do: %{
            models: Map.new(models, &{&1, model_cell(Map.get(un, &1, {0.0, 0.0}), 0, totals[&1])})
          }
        ),
      totals: %{
        conversions: whole(total_n),
        value: total_v,
        visitors: Enum.sum(Map.values(visitors))
      }
    })
  end

  defp add({a, b}, {c, d}), do: {a + c, b + d}

  defp best(row),
    do: row.models |> Map.values() |> Enum.map(& &1.conversions) |> Enum.max(fn -> 0 end)

  defp model_cell({n, v}, visitors, {total, _}) do
    %{
      conversions: whole(n),
      value: v,
      conversion_rate: if(visitors > 0, do: n / visitors),
      share: if(total > 0, do: n / total)
    }
  end

  defp fields(dim, "channel_source") do
    [chan, src] = dim |> String.split("\t") |> Enum.concat([""]) |> Enum.take(2)
    %{label: label([chan, src]), channel: chan, source: blank(src)}
  end

  defp fields(dim, by), do: %{:label => label([dim]), String.to_existing_atom(by) => blank(dim)}

  defp label(parts) do
    case Enum.reject(parts, &(&1 == "")) do
      [] -> "(none)"
      ps -> Enum.join(ps, " / ")
    end
  end

  defp shape_paths(p, s, %Result{rows: rows}, caps) do
    total =
      case rows do
        [[_, _, _, _, _, t] | _] -> int(t)
        [] -> 0
      end

    paths =
      for [path, len, n, amt, med, _total] <- rows do
        n = int(n)

        %{
          steps: steps(path),
          length: int(len),
          conversions: n,
          value: num(amt),
          median_seconds: num(med),
          share: if(total > 0, do: n / total)
        }
      end

    base(p, s, caps)
    |> Map.merge(%{lengths: p.lengths, total_conversions: total, paths: paths})
  end

  # "1001Email\n1002Paid Search": each step carries its 4-digit rank
  # shortcut: a touch value with a newline splits into two steps; UTM values with newlines are not expected
  defp steps(""), do: []
  defp steps(nil), do: []

  defp steps(path),
    do: path |> String.split("\n") |> Enum.map(&binary_part(&1, 4, byte_size(&1) - 4))

  defp base(p, s, caps) do
    %{
      goal: %{key: s.goal.key, name: s.goal.name, kind: s.goal.kind},
      group_by: p.group_by,
      lookback_days: p.lookback,
      half_life_days: p.half_life,
      exclude_direct: p.exclude_direct,
      include_unattributed: p.include_unattributed,
      repeat_conversions: p.repeat,
      filter_test_accounts: s.filter_test_accounts,
      currency: s.env.reporting_currency,
      timezone: s.prep.timezone,
      truncated: truncated(caps),
      meta: meta(caps)
    }
  end

  defp truncated(%Result{rows: [[c, t]]}), do: %{conversions: int(c), touchpoints: int(t)}
  defp truncated(_), do: %{conversions: 0, touchpoints: 0}

  defp meta(%Result{meta: m}), do: %{query_ms: Map.get(m, :query_ms, 0), cached: false}

  defp blank(""), do: nil
  defp blank(v), do: v

  defp whole(n) when is_float(n) and n == trunc(n), do: trunc(n)
  defp whole(n), do: n

  defp num(nil), do: 0.0
  defp num(%Decimal{} = d), do: Decimal.to_float(d)
  defp num(v) when is_binary(v), do: v |> Float.parse() |> elem(0)
  defp num(v) when is_number(v), do: v * 1.0

  defp int(nil), do: 0
  defp int(v) when is_integer(v), do: v
  defp int(v), do: v |> num() |> round()

  defp bad(msg), do: {:error, Error.new(:invalid_input, msg)}
end
