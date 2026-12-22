defmodule Ket.Integrations.Obs.HyperDX do
  @moduledoc """
  Kind `hyperdx` (21 §3.3–§3.4, #398; HyperDX and ClickStack): reads ClickStack's ClickHouse with SQL
  (`Ket.Integrations.Obs.ClickHouse`: the Collector exporter's schema) and exports OTLP/HTTP to its collector
  (`export_endpoint`, `:4318`) with the ingestion key as the whole `authorization` header.
  """
  @behaviour Ket.Integrations.Kind
  @behaviour Ket.Integrations.Obs

  alias Ket.Integrations.Obs
  alias Ket.Integrations.Obs.{ClickHouse, Common}

  # ClickStack's schema names this table differently from the exporter's default
  @defaults %{"exp_histogram_table" => "otel_metrics_exponential_histogram"}

  @impl Ket.Integrations.Kind
  def meta,
    do: %{
      title: "HyperDX (ClickStack)",
      category: :observability,
      description:
        "Traces, logs and metrics pulled, backfilled and searched live from ClickStack; Ket's data sent by OTLP.",
      docs: "docs/admin/integrations/open-source-observability.md"
    }

  @impl Ket.Integrations.Kind
  def config_schema,
    do:
      Common.config_schema(
        __MODULE__,
        "http://clickhouse:8123",
        Map.merge(ClickHouse.config_properties(@defaults), %{
          "export_endpoint" =>
            Common.text_setting(
              "Export endpoint",
              "ClickStack's collector, e.g. http://<host>:4318",
              format: "uri"
            ),
          "ingestion_key" =>
            Common.text_setting("Ingestion API key", "HyperDX team settings, for sending data",
              secret: true
            )
        })
      )

  @impl Ket.Integrations.Kind
  def capabilities, do: Obs.capabilities(matrix())

  @impl Ket.Integrations.Kind
  def test(inst, _opts),
    do: with(:ok <- ClickHouse.check(inst, @defaults), do: {:ok, %{"traces_table" => "ok"}})

  @impl Ket.Integrations.Kind
  def health(inst, _opts), do: ClickHouse.check(inst, @defaults)

  @impl Ket.Integrations.Kind
  def sync(inst, args, opts), do: Obs.sync(__MODULE__, inst, args, opts)

  @impl Ket.Integrations.Obs
  def matrix,
    do:
      Map.merge(ClickHouse.matrix(), %{
        "export" => Obs.row(~w(traces logs metrics), %{"format" => "otlp"}),
        "verify" => []
      })

  @impl Ket.Integrations.Obs
  def push_guide(inst, _opts) do
    endpoint = (inst && inst.config["export_endpoint"]) || "http://<clickstack-host>:4318"

    Common.otlp_guide("hyperdx", endpoint, [{"authorization", "<HYPERDX_INGESTION_KEY>"}], [
      "The ingestion key is the whole authorization header, without Bearer."
    ])
  end

  @impl Ket.Integrations.Obs
  def pull(inst, req, _opts), do: ClickHouse.page(inst, req, @defaults)

  @impl Ket.Integrations.Obs
  def backfill(inst, req, _opts), do: ClickHouse.page(inst, req, @defaults)

  @impl Ket.Integrations.Obs
  def encode(inst, signal, req) do
    key = (inst.credentials || %{})["ingestion_key"]
    headers = if key, do: [{"authorization", key}], else: []

    # the base URL is ClickHouse, and its user never goes to the collector
    if inst.config["export_endpoint"],
      do: Common.otlp_wire(inst, signal, req, "", headers: headers, auth: false),
      else: {:error, "export_endpoint is not set: use the ClickStack collector's :4318 URL"}
  end

  @impl Ket.Integrations.Kind
  def query(inst, q, _opts), do: ClickHouse.query(inst, q, @defaults)
end
