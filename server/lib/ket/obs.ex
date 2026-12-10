defmodule Ket.Obs do
  @moduledoc """
  Observability integrations both ways (R-40, plan 21). This boundary holds the normalized queries
  (`Ket.Obs.Query`, 21 §3.2): the only contract between the federation layer, the query APIs and the observability
  kinds (`Ket.Integrations.Obs`). It depends on nothing but `Ket.Error`, so every context can build and answer a
  query.

  As built (#397): the federation layer (`obs.query`, #400) and the query-backend APIs (#403) are not here yet; they
  join as their own boundaries next to this one, since they call `Ket.Integrations` and `Ket.Analytics`.
  """
  use Boundary,
    deps: [Ket.Error],
    exports: [
      Query,
      Query.TraceGet,
      Query.TraceSearch,
      Query.LogSearch,
      Query.MetricRange,
      Query.Labels
    ]
end
