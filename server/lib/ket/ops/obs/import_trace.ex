defmodule Ket.Ops.Obs.ImportTrace do
  @moduledoc "Op `obs.import_trace` (21 §4.5, #400): copy one federated trace into Ket's span store."
  alias Ket.Obs.Federation
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "ObsImportTraceInput",
      type: :object,
      properties: %{
        env_id: %Schema{type: :string, description: "Environment id (`env_...`)"},
        trace_id: %Schema{type: :string, pattern: "^[0-9a-fA-F]{1,32}$"},
        source: %Schema{
          type: :string,
          maxLength: 64,
          description:
            "the integration to read it from (an obs.sources name with importable true)"
        }
      },
      required: [:env_id, :trace_id, :source],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "ObsImportTraceOutput",
      type: :object,
      properties: %{
        trace_id: %Schema{type: :string},
        source: %Schema{type: :string},
        read: %Schema{type: :integer, description: "spans the source returned"},
        written: %Schema{type: :integer},
        deduped: %Schema{
          type: :integer,
          description: "spans this integration had already imported"
        },
        rejected: %Schema{type: :integer, description: "spans over the receiver's limits"}
      }
    })
  end

  use Ket.Op,
    name: "obs.import_trace",
    summary: "Import a federated trace",
    description: """
    Copies one trace from a federated observability integration (Tempo, Jaeger, Zipkin, ...) into this
    environment's span store, marked source import:<kind>, through the same normalization, linking and PII policy
    as pushed spans. A second import of the same trace writes nothing (deduped). Afterwards the trace opens
    locally even when the vendor's retention drops it. not_found when the source has no such trace.
    """,
    permission: "integrations:write",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:post, "/api/v1/environments/:env_id/obs/import_trace"},
    risk: :write,
    toolset: :integrations,
    examples: [
      %{
        input: %{
          env_id: "env_01h455vb4pex5vsknk084sn02q",
          trace_id: "5b8efff798038103d269b633813fc60c",
          source: "tempo"
        },
        output: %{
          trace_id: "5b8efff798038103d269b633813fc60c",
          source: "tempo",
          read: 4,
          written: 4,
          deduped: 0,
          rejected: 0
        },
        note: "four spans copied from Tempo"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    tid = input.trace_id |> String.downcase() |> String.pad_leading(32, "0")

    # `import_opts`: the writer's conn / read_conn / database (the test suites point it at their fixture)
    with {:ok, stats} <-
           Federation.import_trace(opts[:target], input.source, tid,
             write_opts: opts[:import_opts] || []
           ) do
      {:ok,
       %{
         trace_id: tid,
         source: input.source,
         read: stats["read"],
         written: stats["written"],
         deduped: stats["deduped"],
         rejected: stats["rejected"]
       }}
    end
  end
end
