defmodule Ket.Obs do
  @moduledoc """
  Ket as an observability query backend (21 §5.3, R-40): read-only Tempo and Jaeger APIs over the OTLP span store
  (`otel_spans`, `otel_traces`: pushed, pulled, SDK and Ket request-trace spans) under `/obs/v1/`, served by
  `KetWeb.Obs`. TraceQL (the 21 §5.3.2 subset) parses in `Ket.Obs.TraceQL.Parser`, compiles to `Ket.Analytics`
  statements in `Ket.Obs.TraceQL.Compile` (ClickHouse, DuckDB and Doris answer the same) and is evaluated exactly
  in `Ket.Obs.TraceQL.Eval`; `Ket.Obs.TraceQL` runs it. Auth, tenancy and limits are `Ket.Obs.Access`, the per-env
  switches and limits `Ket.Obs.Settings`, the client setup snippets `Ket.Obs.Snippets`. Each request is one Op call
  (`obs.traceql`), so the dashboard, MCP and scripts run the same language.

  Product data as metrics (21 §5.4, #406): `Ket.Obs.ProductMetrics` (definitions, the guard, computation, OTLP
  push and storage), its sources `Ket.Obs.ProductMetrics.Sources`, the scrape body
  `Ket.Obs.ProductMetrics.Exposition` (`GET /obs/v1/metrics`) and the every-minute job
  `Ket.Obs.Jobs.ProductMetrics`.

  Seams for the rest of R-40: the Loki (#404), Prometheus (#405) and Elasticsearch (#404) APIs add a module next to
  `Ket.Obs.TraceQL`, their switches and limits to `Ket.Obs.Settings` and their clients to `Ket.Obs.Snippets`;
  federated sources (#400, `federated=1`) merge into `Ket.Obs.TraceQL.search/4`. The PromQL API (#405) reads the
  product metrics as `otel_metrics` rows of `service_name = 'ket.product'` (history, with `store`) and their current
  values from `Ket.Obs.ProductMetrics.values/2`.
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
      Ket.Otel,
      Ket.Query,
      Ket.Repo,
      Ket.Scripts,
      Ket.Tenancy,
      Ket.Types.JSON
    ],
    exports: [
      Access,
      Jobs.ProductMetrics,
      ProductMetric,
      ProductMetrics,
      ProductMetrics.Exposition,
      ProductMetrics.Sources,
      Settings,
      Snippets,
      TraceQL,
      TraceQL.Compile,
      TraceQL.Parser
    ]

  @doc "Oban: the product metrics job, every minute (21 §5.4)."
  def jobs, do: [crontab: [Ket.Obs.Jobs.ProductMetrics.cron()]]
end
