defmodule Ket.Query.Plan do
  @moduledoc """
  Planner (02 §10.4): per series, `:rollup` (`event_hourly`) when the shape allows, else `:raw` (`events`).

  The rollup answers `total` and `dau` of one event with no filters or breakdown, for hour-and-longer windows
  whose bounds sit on hour boundaries. It is approximate: it excludes bots always, counts retried inserts twice
  (the rollup is MV-fed, 02 §7) and its user sketch holds pre-merge ids. In a non-UTC
  timezone it needs whole-hour offsets (`ctx.rollup_tz_ok`), because the rollup is hourly in UTC.

  Automatic sampling (02 §10.4, `Ket.Query.Sampling`) runs before compiling: when `ctx.auto_sample` is on, the
  AST did not opt out (`auto_sampling: false`) or set `sampling`, the kind may be sampled and no series is
  served by the rollup, an `event_hourly` row estimate over the range above `limits.sampling_threshold` sets
  `sampling: 0.1`. Explicit `sampling` in the AST is honored on raw events. `web_hourly` is `Ket.Query.Web`'s.
  """
  alias Ket.Query.{Ctx, Range, Trends}

  @spec choose(struct, struct, map, Ctx.t()) :: :rollup | :raw
  def choose(series, ast, prep, %Ctx{} = ctx) do
    if ctx.prefer != :raw and series_ok?(series) and query_ok?(ast, prep) and
         not (series.math == "dau" and Trends.cumulative?(ast)) and
         window_ok?(prep, ctx),
       do: :rollup,
       else: :raw
  end

  defp series_ok?(s), do: s.math in ~w(total dau) and s.filters == []

  defp query_ok?(ast, prep) do
    ast.filters == [] and ast.breakdown == nil and ast.sampling == nil and ast.exclude_bots and
      ast.aggregation_group_type == nil and
      (not ast.exclude_test_accounts or prep.test_filters == [])
  end

  defp window_ok?(prep, ctx) do
    {from, to} = prep.range

    prep.interval != "minute" and Range.hour_aligned?(from) and Range.hour_aligned?(to) and
      (prep.timezone == "UTC" or ctx.rollup_tz_ok)
  end
end
