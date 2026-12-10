defmodule Ket.Obs do
  @moduledoc """
  Observability integrations both ways (R-40, plan 21).

  Normalized queries (`Ket.Obs.Query`, 21 §3.2) are the only contract between the federation layer
  (`Ket.Obs.Federation`, #400), the query APIs and the observability kinds (`Ket.Integrations.Obs`).

  Ket as an observability query backend (21 §5.3): read-only Tempo and Jaeger APIs over the OTLP span store
  (`otel_spans`, `otel_traces`: pushed, pulled, SDK and Ket request-trace spans) and the Prometheus API (with
  remote read) over `otel_metrics` under `/obs/v1/`, served by `KetWeb.Obs`. TraceQL (the 21 §5.3.2 subset)
  parses in `Ket.Obs.TraceQL.Parser`, compiles to `Ket.Analytics` statements in `Ket.Obs.TraceQL.Compile`
  (ClickHouse, DuckDB and Doris answer the same) and is evaluated exactly in `Ket.Obs.TraceQL.Eval`;
  `Ket.Obs.TraceQL` runs it. Auth, tenancy and limits are `Ket.Obs.Access`, the per-env switches and limits
  `Ket.Obs.Settings`, the client setup snippets `Ket.Obs.Snippets`. PromQL (the 21 §5.3.4 subset) parses in
  `Ket.Obs.PromQL.Parser`, its selectors compile to statements in `Ket.Obs.PromQL.Compile`, the rows become
  Prometheus series in `Ket.Obs.PromQL.Series` and `Ket.Obs.PromQL.Eval` evaluates it exactly; `Ket.Obs.PromQL`
  runs it and `Ket.Obs.RemoteRead` is the remote read wire format. Each request is one Op call (`obs.traceql`,
  `obs.promql`), so the dashboard, MCP and scripts run the same languages.

  Seams for the rest of R-40: the Loki and Elasticsearch APIs (#404) add a module next to `Ket.Obs.TraceQL`, their
  switches and limits to `Ket.Obs.Settings` and their clients to `Ket.Obs.Snippets`; federated sources (#400,
  `federated=1`) merge into `Ket.Obs.TraceQL.search/4`.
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
      PromQL,
      PromQL.Compile,
      PromQL.Num,
      PromQL.Parser,
      Query,
      Query.Labels,
      Query.LogSearch,
      Query.MetricRange,
      Query.TraceGet,
      Query.TraceSearch,
      RemoteRead,
      Settings,
      Snippets,
      TraceQL,
      TraceQL.Compile,
      TraceQL.Parser
    ]
end
