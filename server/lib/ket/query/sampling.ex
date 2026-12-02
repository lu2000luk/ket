defmodule Ket.Query.Sampling do
  @moduledoc """
  Automatic sampling (02 §10.4 "estimated rows > sampling_threshold and the user did not opt out"): before
  compiling, `estimate/3` sums the `event_hourly` counts of the events the query reads over its read range
  (cheap: the rollup's sort key is `(env_id, event, hour)`); `decide/3` turns the estimate into
  `sampling: 0.1` when it is over `ctx.limits.sampling_threshold`.

  It applies only where explicit `sampling` is allowed and changes nothing a rollup would answer: kinds
  `funnel`, `funnel_correlation` and `paths`, and `trends` whose series are all `total`/`sum` and all raw.
  Off unless `ctx.auto_sample` (the `insights.query` Op turns it on); an AST opts out with
  `auto_sampling: false`. The estimate counts the non-bot rows of those events (the rollup holds no bots; filters
  are not applied), so with filters it is an upper bound of the rows that match.
  """
  alias Ket.Query.{Ast, Compiled, Ctx, Limits, Params, Plan}

  @fraction 0.1

  @doc "The fraction automatic sampling reads."
  def fraction, do: @fraction

  @doc "Whether the query may be sampled automatically (before the estimate)."
  @spec eligible?(Ast.t(), map, Ctx.t()) :: boolean
  def eligible?(%Ast{} = ast, prep, %Ctx{} = ctx) do
    ctx.auto_sample == true and ast.sampling == nil and ast.auto_sampling != false and
      kind_ok?(ast, prep, ctx)
  end

  defp kind_ok?(%{kind: k}, _, _) when k in ~w(funnel funnel_correlation paths), do: true

  defp kind_ok?(%{kind: "trends"} = ast, prep, ctx) do
    Enum.all?(ast.series, &(&1.math in ~w(total sum) and Plan.choose(&1, ast, prep, ctx) == :raw))
  end

  defp kind_ok?(_, _, _), do: false

  @doc "The estimate statement: one row, the event count over the read range."
  @spec estimate(Ast.t(), map, Ctx.t()) :: Compiled.t()
  def estimate(%Ast{} = ast, prep, %Ctx{} = ctx) do
    params = Params.new(ctx.env_id, prep.timezone, ctx.now)
    to_ms = DateTime.to_unix(prep.to, :millisecond) + window_ms(ast)
    {f, params} = Params.bind(params, DateTime.to_unix(prep.from, :millisecond), "Int64")
    {t, params} = Params.bind(params, to_ms, "Int64")
    {ev, params} = events(ast, params)

    sql = """
    SELECT toUInt64(sum(count)) FROM #{ctx.database}.event_hourly
    WHERE env_id = {env:UUID}#{ev}
      AND hour >= #{Ket.Analytics.dialect().floor_hour("fromUnixTimestamp64Milli(#{f}, 'UTC')")}
      AND hour < fromUnixTimestamp64Milli(#{t}, 'UTC')
    """

    comment = Jason.encode!(%{env_id: ctx.env_id, op: ctx.op, request_id: ctx.request_id})

    %Compiled{
      kind: :estimate,
      sql: sql,
      params: params.map,
      settings: Limits.settings(ctx.limits, comment),
      period: :current,
      interval: prep.interval,
      timezone: prep.timezone,
      plans: [:rollup]
    }
  end

  @doc "`{ast, auto_sampled?}` from the estimate's rows."
  @spec decide(Ast.t(), list, Ctx.t()) :: {Ast.t(), boolean}
  def decide(ast, [[n]], ctx) when is_integer(n) do
    if n > ctx.limits.sampling_threshold,
      do: {%{ast | sampling: @fraction}, true},
      else: {ast, false}
  end

  def decide(ast, _, _), do: {ast, false}

  defp window_ms(%{kind: k, funnel: %{window_ms: ms}}) when k in ~w(funnel funnel_correlation),
    do: ms

  defp window_ms(%{kind: "paths", funnel: %{window_ms: ms}}), do: ms
  defp window_ms(_), do: 0

  # trends and funnels read their series events only; paths and correlation read every event
  defp events(%{kind: k} = ast, params) when k in ~w(trends funnel) do
    names = Enum.map(ast.series ++ exclusions(ast), & &1.event) |> Enum.uniq()

    # `$any` reads every event
    if "$any" in names do
      {"", params}
    else
      {p, params} = Params.bind(params, names, "Array(String)")
      {" AND has(#{p}, event)", params}
    end
  end

  defp events(_, params), do: {"", params}

  defp exclusions(%{funnel: %{exclusions: ex}}) when is_list(ex), do: ex
  defp exclusions(_), do: []
end
