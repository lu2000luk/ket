defmodule Ket.Ops.Obs.Sources do
  @moduledoc "Op `obs.sources` (21 §4.4, #400): the federation sources of an environment."
  alias Ket.Obs.Federation
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "ObsSourcesInput",
      type: :object,
      properties: %{env_id: %Schema{type: :string, description: "Environment id (`env_...`)"}},
      required: [:env_id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "ObsSourcesOutput",
      type: :object,
      properties: %{
        sources: %Schema{
          type: :array,
          items: %Schema{
            type: :object,
            properties: %{
              name: %Schema{type: :string},
              type: %Schema{type: :string, enum: ["local", "peer", "integration"]},
              kind: %Schema{type: :string},
              signals: %Schema{
                type: :array,
                items: %Schema{type: :string, enum: ["traces", "logs", "metrics"]},
                description: "the signals it answers"
              },
              status: %Schema{
                type: :string,
                description: "health: ok, degraded, failing or unknown"
              },
              error: %Schema{type: :string, nullable: true, description: "the last check's error"},
              integration_id: %Schema{type: :string, nullable: true, description: "`int_` id"},
              importable: %Schema{
                type: :boolean,
                description: "obs.import_trace can copy a trace from it"
              }
            }
          }
        },
        max_sources: %Schema{type: :integer, description: "the most sources one query asks"}
      }
    })
  end

  use Ket.Op,
    name: "obs.sources",
    summary: "List the federated observability sources",
    description: """
    Lists the sources obs.query asks in this environment, in merge order: local (Ket's own traces, logs and
    metrics), Ket peers (one source per environment they share), then every enabled observability integration whose provides include otel_federated (its federated_signals setting narrows the signals)
    (Tempo, Jaeger, Zipkin, Loki, Prometheus, ...), each with the signals it answers, its health and whether a
    trace can be imported from it (obs.import_trace).
    """,
    permission: "analytics:read",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/environments/:env_id/obs/sources"},
    risk: :read,
    toolset: :events,
    examples: [
      %{
        input: %{env_id: "env_01h455vb4pex5vsknk084sn02q"},
        output: %{
          sources: [
            %{
              name: "local",
              type: "local",
              kind: "ket",
              signals: ["traces", "logs", "metrics"],
              status: "ok",
              error: nil,
              integration_id: nil,
              importable: false
            },
            %{
              name: "tempo",
              type: "integration",
              kind: "tempo",
              signals: ["traces"],
              status: "ok",
              error: nil,
              integration_id: "int_01h455vb4pex5vsknk084sn02q",
              importable: true
            }
          ],
          max_sources: 8
        },
        note: "Ket and one Tempo"
      }
    ]

  @impl true
  def run(_actor, _input, opts) do
    sources =
      for s <- Federation.sources(opts[:target]) do
        s
        |> Map.take([:name, :type, :kind, :signals, :status, :error, :integration_id])
        |> Map.put(:importable, s.type == "integration" and "traces" in s.signals)
      end

    {:ok, %{sources: sources, max_sources: Federation.max_sources()}}
  end
end
