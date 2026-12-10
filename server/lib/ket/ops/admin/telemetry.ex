defmodule Ket.Ops.Admin.Telemetry do
  @moduledoc "Op `admin.telemetry` (08 §8): Ket's own metrics on the answering node and its trace export settings."
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AdminTelemetryInput",
      type: :object,
      properties: %{
        org_id: %Schema{
          type: :string,
          description: "Org id (`org_...`) the call is audited under"
        },
        prefix: %Schema{
          type: :string,
          maxLength: 200,
          pattern: "^[a-z0-9_]*$",
          description:
            "only metric families whose Prometheus name starts with this (e.g. `ket_ingest`)"
        }
      },
      required: [:org_id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AdminTelemetryOutput",
      type: :object,
      properties: %{
        node: %Schema{type: :string},
        otlp: %Schema{
          type: :object,
          properties: %{
            enabled: %Schema{type: :boolean},
            endpoint: %Schema{
              type: :string,
              nullable: true,
              description: "KET_TELEMETRY_OTLP_ENDPOINT, credentials redacted"
            },
            sample_ratio: %Schema{type: :number},
            ai_sample_ratio: %Schema{type: :number}
          },
          required: [:enabled, :sample_ratio, :ai_sample_ratio]
        },
        metrics: %Schema{
          type: :array,
          description: "one entry per metric family, sorted by name",
          items: %Schema{
            type: :object,
            properties: %{
              name: %Schema{type: :string, description: "Prometheus name, as /metrics exports it"},
              type: %Schema{type: :string, enum: ~w(counter gauge histogram)},
              series: %Schema{type: :integer, description: "label sets with a value"},
              value: %Schema{type: :number, description: "counter or gauge: sum over the series"},
              count: %Schema{type: :integer, description: "histogram: observations"},
              sum: %Schema{type: :number, description: "histogram: sum of the observations"}
            },
            required: [:name, :type, :series]
          }
        }
      },
      required: [:node, :otlp, :metrics]
    })
  end

  use Ket.Op,
    name: "admin.telemetry",
    summary: "Ket's own metrics and trace export settings on this node",
    description: """
    Ket's own operational metrics on the node answering, as the Prometheus families the admin port's /metrics
    exports (ket_http_requests_total, ket_ingest_wal_bytes, ket_oban_job_latency_ms, ...): per family its type, the
    number of label sets, and the summed value (counter, gauge) or observation count and sum (histogram). Filter
    with prefix. Also whether this node exports its own traces over OTLP (KET_TELEMETRY_OTLP_ENDPOINT, credentials
    redacted) and the head sampling ratios. Values are since the node started; per-env numbers live in analytics,
    not here. Needs instance admin.
    """,
    permission: "instance:admin",
    scope: :org,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/orgs/:org_id/admin/telemetry"},
    maintenance_ok: true,
    risk: :read,
    exposure: [:rest],
    toolset: :projects,
    examples: [
      %{
        input: %{org_id: "org_01h455vb4pex5vsknk084sn02q", prefix: "ket_ingest"},
        output: %{
          node: "ket@10.0.0.4",
          otlp: %{
            enabled: true,
            endpoint: "http://otel-collector:4318",
            sample_ratio: 0.01,
            ai_sample_ratio: 0.001
          },
          metrics: [
            %{
              name: "ket_ingest_request_duration_ms",
              type: "histogram",
              series: 1,
              count: 1200,
              sum: 2400
            },
            %{name: "ket_ingest_wal_bytes", type: "gauge", series: 1, value: 1_048_576}
          ]
        },
        note: "the ingest families"
      }
    ]

  @impl true
  def run(_actor, input, _opts) do
    {:ok,
     %{
       node: to_string(node()),
       otlp: Ket.Telemetry.tracing_info(),
       metrics: Ket.Telemetry.snapshot(Map.get(input, :prefix) || "")
     }}
  end
end
