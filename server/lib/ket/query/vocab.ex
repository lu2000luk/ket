defmodule Ket.Query.Vocab do
  @moduledoc "The closed vocabularies of the insight AST (02 §10.2), shared by the schemas and the compiler."

  @doc "Insight kinds that exist. Stage 2 adds `funnel` and `retention`."
  def kinds, do: ~w(trends funnel retention funnel_correlation stickiness lifecycle paths)
  def intervals, do: ~w(minute hour day week month year)

  def maths,
    do:
      ~w(total dau wau mau unique_users unique_sessions sum avg min max median p90 p95 p99 per_user_avg)

  def ops,
    do:
      ~w(eq neq in nin contains not_contains regex gt gte lt lte is_set is_not_set between before after)

  def scopes, do: ~w(event user session group cohort kv)
end
