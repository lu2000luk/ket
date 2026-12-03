defmodule Ket.Query.Vocab do
  @moduledoc "The closed vocabularies of the insight AST (02 §10.2), shared by the schemas and the compiler."

  @doc "Insight kinds that exist. Stage 2 adds `funnel` and `retention`."
  def kinds,
    do: ~w(trends funnel retention funnel_correlation stickiness lifecycle paths time_heatmap)

  def intervals, do: ~w(minute hour day week month year)

  def maths,
    do:
      ~w(total dau wau mau unique_users unique_sessions sum avg min max median p75 p90 p95 p99 per_user_avg) ++
        ~w(per_user_min per_user_max per_user_median per_user_p90 per_user_p95 per_user_p99 first_time)

  def ops,
    do:
      ~w(eq neq in nin contains not_contains regex gt gte lt lte is_set is_not_set between before after)

  def scopes, do: ~w(event user session group cohort kv)
end
