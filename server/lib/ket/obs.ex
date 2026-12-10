defmodule Ket.Obs do
  @moduledoc """
  Ket as an observability query backend (21 §5.3, R-40): read-only Tempo and Jaeger APIs over the OTLP span store
  (`otel_spans`, `otel_traces`: pushed, pulled, SDK and Ket request-trace spans) under `/obs/v1/`, served by
  `KetWeb.Obs`. TraceQL (the 21 §5.3.2 subset) parses in `Ket.Obs.TraceQL.Parser`, compiles to `Ket.Analytics`
  statements in `Ket.Obs.TraceQL.Compile` (ClickHouse, DuckDB and Doris answer the same) and is evaluated exactly
  in `Ket.Obs.TraceQL.Eval`; `Ket.Obs.TraceQL` runs it. Auth, tenancy and limits are `Ket.Obs.Access`, the per-env
  switches and limits `Ket.Obs.Settings`, the client setup snippets `Ket.Obs.Snippets`. Each request is one Op call
  (`obs.traceql`), so the dashboard, MCP and scripts run the same language.

  It also holds the normalized queries (`Ket.Obs.Query`, 21 §3.2, #397): the contract between the federation layer,
  the query APIs and the observability kinds (`Ket.Integrations.Obs`).

  Seams for the rest of R-40: the Loki (#404), Prometheus (#405) and Elasticsearch (#404) APIs add a module next to
  `Ket.Obs.TraceQL`, their switches and limits to `Ket.Obs.Settings` and their clients to `Ket.Obs.Snippets`;
  federated sources (#400, `federated=1`) merge into `Ket.Obs.TraceQL.search/4`.
  """
  use Boundary,
    deps: [
      Ket.Actor,
      Ket.Analytics,
      Ket.Error,
      Ket.ID,
      Ket.Ingest,
      Ket.Keys,
      Ket.Otel,
      Ket.Tenancy
    ],
    exports: [
      Access,
      Settings,
      Snippets,
      TraceQL,
      TraceQL.Compile,
      TraceQL.Parser,
      Query,
      Query.TraceGet,
      Query.TraceSearch,
      Query.LogSearch,
      Query.MetricRange,
      Query.Labels
    ]
end
