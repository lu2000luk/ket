defmodule Ket.Integrations.Obs.OtelClickHouse do
  @moduledoc """
  Kind `otel_clickhouse` (21 §3.3–§3.4, #398): any ClickHouse the OpenTelemetry Collector's ClickHouse exporter
  writes to, read with SQL by `Ket.Integrations.Obs.ClickHouse`. No export: data goes in through the Collector
  (the push guide).
  """
  @behaviour Ket.Integrations.Kind
  @behaviour Ket.Integrations.Obs

  alias Ket.Integrations.Obs
  alias Ket.Integrations.Obs.{ClickHouse, Common}

  @impl Ket.Integrations.Kind
  def meta,
    do: %{
      title: "ClickHouse (OpenTelemetry)",
      category: :observability,
      description:
        "Traces, logs and metrics the Collector's ClickHouse exporter wrote, pulled, backfilled and searched live.",
      docs: "docs/admin/integrations/open-source-observability.md"
    }

  @impl Ket.Integrations.Kind
  def config_schema,
    do:
      Common.config_schema(
        __MODULE__,
        "http://clickhouse:8123",
        Map.put(ClickHouse.config_properties(), "export_endpoint", nil)
      )

  @impl Ket.Integrations.Kind
  def capabilities, do: Obs.capabilities(matrix())

  @impl Ket.Integrations.Kind
  def test(inst, _opts),
    do: with(:ok <- ClickHouse.check(inst, %{}), do: {:ok, %{"traces_table" => "ok"}})

  @impl Ket.Integrations.Kind
  def health(inst, _opts), do: ClickHouse.check(inst, %{})

  @impl Ket.Integrations.Kind
  def sync(inst, args, opts), do: Obs.sync(__MODULE__, inst, args, opts)

  @impl Ket.Integrations.Obs
  def matrix,
    do: Map.merge(ClickHouse.matrix(), %{"export" => Obs.row([]), "verify" => []})

  @impl Ket.Integrations.Obs
  def push_guide(inst, _opts) do
    host = if inst, do: URI.parse(inst.config["base_url"]).host, else: "<clickhouse-host>"

    %{
      "collector" => %{
        "name" => "clickhouse",
        "config" => %{
          "endpoint" => "tcp://#{host}:9000",
          "database" => (inst && inst.config["database"]) || "default",
          "username" => "<user>",
          "password" => "<password>",
          "ttl" => "72h"
        }
      },
      "alloy" => %{
        "component" => "otelcol.exporter.otlphttp",
        "body" => Common.alloy_client("http://<collector-host>:4318")
      },
      "notes" => [
        "The clickhouse exporter is in the Collector's contrib distribution; its user needs INSERT and CREATE TABLE.",
        "Alloy has no ClickHouse exporter: it sends OTLP to a Collector that has one."
      ]
    }
  end

  @impl Ket.Integrations.Obs
  def pull(inst, req, _opts), do: ClickHouse.page(inst, req, %{})

  @impl Ket.Integrations.Obs
  def backfill(inst, req, _opts), do: ClickHouse.page(inst, req, %{})

  @impl Ket.Integrations.Obs
  def encode(_inst, _signal, _req),
    do: {:error, "otel_clickhouse receives nothing from Ket: send through your Collector"}

  @impl Ket.Integrations.Kind
  def query(inst, q, _opts), do: ClickHouse.query(inst, q, %{})
end
