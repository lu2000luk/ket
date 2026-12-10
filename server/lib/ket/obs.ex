defmodule Ket.Obs do
  @moduledoc """
  Ket as an observability query backend (21 §5.3, R-40): read-only Tempo and Jaeger APIs over the OTLP span store
  (`otel_spans`, `otel_traces`: pushed, pulled, SDK and Ket request-trace spans) and the Prometheus API (with
  remote read) over `otel_metrics` under `/obs/v1/`, served by `KetWeb.Obs`. TraceQL (the 21 §5.3.2 subset)
  parses in `Ket.Obs.TraceQL.Parser`, compiles to `Ket.Analytics` statements in `Ket.Obs.TraceQL.Compile`
  (ClickHouse, DuckDB and Doris answer the same) and is evaluated exactly in `Ket.Obs.TraceQL.Eval`;
  `Ket.Obs.TraceQL` runs it. Auth, tenancy and limits are `Ket.Obs.Access`, the per-env switches and limits
  `Ket.Obs.Settings`, the client setup snippets `Ket.Obs.Snippets`. PromQL (the 21 §5.3.4 subset) parses in
  `Ket.Obs.PromQL.Parser`, its selectors compile to statements in `Ket.Obs.PromQL.Compile`, the rows become
  Prometheus series in `Ket.Obs.PromQL.Series` and `Ket.Obs.PromQL.Eval` evaluates it exactly; `Ket.Obs.PromQL`
  runs it over `otel_metrics` and KRM's tables (`Ket.Obs.PromQL.Krm`, 26 §15.4) and `Ket.Obs.RemoteRead` is the remote read wire format. Each request is one Op call (`obs.traceql`,
  `obs.promql`), so the dashboard, MCP and scripts run the same languages.

  The normalized queries (`Ket.Obs.Query`, 21 §3.2, #397, its own boundary) are the contract between the
  federation layer, the query APIs and the observability kinds (`Ket.Integrations.Obs`).

  The Loki API (#404) runs LogQL (the 21 §5.3.3 subset) in `Ket.Obs.LogQL` (`Parser`, `Compile` and `Streams` for
  the store, `Pipeline` and `Metrics` on Ket's side) over `otel_logs` and the product event and request streams;
  the Elasticsearch API (#404) runs the 21 §5.3.5 subset in `Ket.Obs.ES` (`Indices`, `Query`, `Lucene`, `Aggs`).
  Ops `obs.logql` and `obs.es_search`.

  Product data as metrics (21 §5.4, #406): `Ket.Obs.ProductMetrics` (definitions, the guard, computation, OTLP
  push and storage), its sources `Ket.Obs.ProductMetrics.Sources`, the scrape body
  `Ket.Obs.ProductMetrics.Exposition` (`GET /obs/v1/metrics`) and the every-minute job
  `Ket.Obs.Jobs.ProductMetrics`. The PromQL API (#405) reads the product metrics as `otel_metrics` rows of
  `service_name = 'ket.product'` (history, with `store`) and their current values from
  `Ket.Obs.ProductMetrics.values/2`.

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
      Ket.Insights,
      Ket.Integrations,
      Ket.Keys,
      Ket.Krm,
      Ket.Otel,
      Ket.Query,
      Ket.Repo,
      Ket.Scripts,
      Ket.Tenancy,
      Ket.Types.JSON
    ],
    exports: [
      Access,
      ES,
      ES.Indices,
      ES.Lucene,
      ES.Query,
      Jobs.ProductMetrics,
      LogQL,
      LogQL.Compile,
      LogQL.Parser,
      LogQL.Pipeline,
      LogQL.Streams,
      ProductMetric,
      ProductMetrics,
      ProductMetrics.Exposition,
      ProductMetrics.Sources,
      PromQL,
      PromQL.Compile,
      PromQL.Krm,
      PromQL.Num,
      PromQL.Parser,
      RemoteRead,
      Settings,
      Snippets,
      TraceQL,
      TraceQL.Compile,
      TraceQL.Parser
    ]

  @doc "Oban: the product metrics job, every minute (21 §5.4)."
  def jobs, do: [crontab: [Ket.Obs.Jobs.ProductMetrics.cron()]]
end
