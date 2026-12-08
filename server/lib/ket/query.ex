defmodule Ket.Query do
  @moduledoc """
  The query layer (02 §10): insight AST in, `{sql, params, settings}` out, executed through `Ket.Analytics`
  (the `:read` pool); the SQL comes from the active `Ket.Analytics.Dialect`.

      ast  --Ket.Query.Ast.cast-->  %Ast{}  --Validate-->  Plan.choose/4  --<Kind>.compile-->  %Compiled{}

  Extension points for further kinds (funnel, retention, ...):

    * add the kind to `Ket.Query.Vocab.kinds/0` and its fields to `Ket.Query.Ast`;
    * a compiler module `Ket.Query.<Kind>.compile(ast, prep, ctx, period)` returning `{:ok, %Compiled{}}`,
      registered in `compile_kind/4` below; reuse `Ket.Query.Range` (window units, timezone), `Ket.Query.Filter`
      (filters, user and cohort scopes), `Ket.Query.Prop` (property references) and `Ket.Query.Params`
      (bound params), and `Ket.Query.Limits.settings/2`;
    * `Ket.Query.Validate.run/2` holds the shared limits; add the kind's own checks there or in its module;
    * shaping a `%Result{}` into the response lives in `Ket.Insights`.

  Cache and singleflight (02 §10.1, #31) and cohorts are not here. The SQL editor's front end is `Ket.Query.KetQL`,
  its per-env editor isolation `Ket.Analytics.editor_ensure/2`.
  """
  use Boundary,
    deps: [Ket.Analytics, Ket.Error, Ket.ID],
    exports: [
      AdSpend,
      Ast,
      Ast.Breakdown,
      Attribution,
      Ast.DateRange,
      Ast.Filter,
      Ast.Series,
      Builder,
      Compiled,
      Ctx,
      Executor,
      Filter,
      Formula,
      Funnels,
      KetQL,
      Limits,
      Params,
      Plan,
      Platforms,
      Prop,
      Range,
      Result,
      Retention,
      Sampling,
      TimeHeatmap,
      Validate,
      Vocab,
      Web
    ]

  alias Ket.Error

  alias Ket.Query.{
    Ast,
    Compiled,
    Correlation,
    Ctx,
    Executor,
    Funnels,
    Groups,
    Lifecycle,
    Paths,
    Result,
    Retention,
    Stickiness,
    TimeHeatmap,
    Trends,
    Validate
  }

  @doc """
  This install's canonical-id function (`KET_CH_CANON_FN`, default `ket_canon`): the name the ClickHouse migrator created
  at boot (`:canon_fn`). ClickHouse functions are server-global, so two installs on one server need distinct names.
  """
  @spec canon_fn() :: String.t()
  def canon_fn, do: Application.get_env(:ket, :boot, [])[:ch_canon_fn] || "ket_canon"

  @doc "Casts a decoded-JSON map (or takes an `%Ast{}`), validates it against the limits and builds the context."
  @spec prepare(map | Ast.t(), keyword) :: {:ok, Ast.t(), map, Ctx.t()} | {:error, Error.t()}
  def prepare(ast, ctx_opts) do
    with {:ok, ctx} <- Ctx.new(ctx_opts),
         {:ok, ast} <- cast(ast),
         {:ok, ast, prep} <- Validate.run(ast, ctx) do
      {:ok, ast, prep, ctx}
    end
  end

  @doc """
  Compiles to one statement per period: the current one, plus the previous one when `compare` is set.
  """
  @spec compile(map | Ast.t(), keyword) :: {:ok, [Compiled.t()]} | {:error, Error.t()}
  def compile(ast, ctx_opts) do
    with {:ok, ast, prep, ctx} <- prepare(ast, ctx_opts), do: compile_prepared(ast, prep, ctx)
  end

  @spec compile_prepared(Ast.t(), map, Ctx.t()) :: {:ok, [Compiled.t()]}
  def compile_prepared(ast, prep, ctx) do
    ctx = %{ctx | actor: Groups.actor_sql(ast, ctx)}
    compare? = ast.compare == "previous_period" or prep[:compare_to] != nil
    periods = if compare?, do: [:current, :previous], else: [:current]
    {:ok, for(p <- periods, do: compile_period(ast, prep, ctx, p))}
  end

  # `compare_to`: the previous period is the current one over the shifted range
  defp compile_period(ast, %{compare_to: {n, unit}} = prep, ctx, :previous) do
    prep = %{prep | range: Ket.Query.Range.shift(prep.range, n, unit)}
    {:ok, c} = compile_kind(ast.kind, ast, prep, ctx, :current)
    %{c | period: :previous}
  end

  defp compile_period(ast, prep, ctx, period),
    do: elem(compile_kind(ast.kind, ast, prep, ctx, period), 1)

  defp compile_kind("trends", ast, prep, ctx, period), do: Trends.compile(ast, prep, ctx, period)
  defp compile_kind("funnel", ast, prep, ctx, period), do: Funnels.compile(ast, prep, ctx, period)

  defp compile_kind("funnel_correlation", ast, prep, ctx, period),
    do: Correlation.compile(ast, prep, ctx, period)

  defp compile_kind("retention", ast, prep, ctx, period),
    do: Retention.compile(ast, prep, ctx, period)

  defp compile_kind("stickiness", ast, prep, ctx, period),
    do: Stickiness.compile(ast, prep, ctx, period)

  defp compile_kind("lifecycle", ast, prep, ctx, period),
    do: Lifecycle.compile(ast, prep, ctx, period)

  defp compile_kind("paths", ast, prep, ctx, period), do: Paths.compile(ast, prep, ctx, period)

  defp compile_kind("time_heatmap", ast, prep, ctx, period),
    do: TimeHeatmap.compile(ast, prep, ctx, period)

  @doc "Runs one compiled statement. Options: `:conn` (a pool atom or connection, default `:read`), `:query_id`."
  @spec execute(Compiled.t(), keyword) :: {:ok, Result.t()} | {:error, Error.t()}
  defdelegate execute(compiled, opts \\ []), to: Executor, as: :run

  defp cast(%Ast{} = ast), do: {:ok, ast}
  defp cast(params) when is_map(params), do: Ast.cast(params)
  defp cast(_), do: {:error, Error.new(:invalid_input, "insight query must be an object")}
end
