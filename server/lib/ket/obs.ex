defmodule Ket.Obs do
  @moduledoc """
  Ket as an observability query backend (21 §5.3, R-40): read-only Tempo and Jaeger APIs over the OTLP span store
  (`otel_spans`, `otel_traces`: pushed, pulled, SDK and Ket request-trace spans) and the Prometheus API (with
  remote read) over `otel_metrics` under `/obs/v1/`, served by `KetWeb.Obs`. TraceQL (the 21 §5.3.2 subset)
  parses in `Ket.Obs.TraceQL.Parser`, compiles to `Ket.Analytics` statements in `Ket.Obs.TraceQL.Compile`
  (ClickHouse, DuckDB and Doris answer the same) and is evaluated exactly in `Ket.Obs.TraceQL.Eval`; `Ket.Obs.TraceQL` runs it. Auth, tenancy and limits are `Ket.Obs.Access`, the per-env
  switches and limits `Ket.Obs.Settings`, the client setup snippets `Ket.Obs.Snippets`. PromQL (the 21 §5.3.4
  subset) parses in `Ket.Obs.PromQL.Parser`, its selectors compile to statements in `Ket.Obs.PromQL.Compile`, the
  rows become Prometheus series in `Ket.Obs.PromQL.Series` and `Ket.Obs.PromQL.Eval` evaluates it exactly;
  `Ket.Obs.PromQL` runs it and `Ket.Obs.RemoteRead` is the remote read wire format. Each request is one Op call
  (`obs.traceql`, `obs.promql`), so the dashboard, MCP and scripts run the same languages.

  It also holds the normalized queries (`Ket.Obs.Query`, 21 §3.2, #397): the contract between the federation layer,
  the query APIs and the observability kinds (`Ket.Integrations.Obs`).

  The Loki API (#404) runs LogQL (the 21 §5.3.3 subset) in `Ket.Obs.LogQL` (`Parser`, `Compile` and `Streams` for
  the store, `Pipeline` and `Metrics` on Ket's side) over `otel_logs` and the product event and request streams;
  the Elasticsearch API (#404) runs the 21 §5.3.5 subset in `Ket.Obs.ES` (`Indices`, `Query`, `Lucene`, `Aggs`).
  Ops `obs.logql` and `obs.es_search`.

  Seams for the rest of R-40: federated sources (#400, `federated=1`) merge into `Ket.Obs.TraceQL.search/4` and
  `Ket.Obs.LogQL.query/4`.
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
      ES,
      ES.Indices,
      ES.Lucene,
      ES.Query,
      LogQL,
      LogQL.Compile,
      LogQL.Parser,
      LogQL.Pipeline,
      LogQL.Streams,
      PromQL,
      PromQL.Compile,
      PromQL.Num,
      PromQL.Parser,
      RemoteRead,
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
