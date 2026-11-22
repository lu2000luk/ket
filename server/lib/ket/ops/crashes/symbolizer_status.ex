defmodule Ket.Ops.Crashes.SymbolizerStatus do
  @moduledoc """
  Op `crashes.symbolizer_status` (added #86, 06 §2.5.2): the `ket-symbolizer` sidecar of every `jobs` node. The
  sidecar is per node and per install, so the Op is org-scoped and needs `instance:read`.
  """
  alias Ket.Crashes.Symbolizer
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "CrashesSymbolizerStatusInput",
      type: :object,
      properties: %{org_id: %Schema{type: :string, description: "Organization id (`org_...`)"}},
      required: [:org_id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "CrashesSymbolizerStatusOutput",
      type: :object,
      properties: %{
        nodes: %Schema{
          type: :array,
          items: %Schema{
            type: :object,
            properties: %{
              node: %Schema{type: :string},
              running: %Schema{type: :boolean},
              ready: %Schema{type: :boolean},
              version: %Schema{type: :string, nullable: true},
              boot: %Schema{type: :string, nullable: true},
              restarts: %Schema{type: :integer},
              threads: %Schema{type: :integer, description: "KET_SYMBOLIZER_THREADS"},
              memory_max: %Schema{type: :integer, description: "KET_SYMBOLIZER_MEMORY_MAX"},
              cgroup: %Schema{type: :boolean, description: "runs under its cgroup limits"},
              error: %Schema{type: :string, nullable: true}
            }
          }
        }
      }
    })
  end

  use Ket.Op,
    name: "crashes.symbolizer_status",
    summary: "Symbolizer sidecar status per jobs node",
    description: """
    Reports the ket-symbolizer sidecar of each jobs node: running and ready, its version, restarts since the node
    started, worker threads (KET_SYMBOLIZER_THREADS), the cgroup memory cap (KET_SYMBOLIZER_MEMORY_MAX) and
    whether the cgroup applies, and the last error (e.g. the binary was not found). Without a ready sidecar
    crashes stay unsymbolicated and debug artifacts are not processed. A node that does not answer within 5 s is
    listed with an error.
    """,
    permission: "instance:read",
    scope: :org,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/orgs/:org_id/symbolizer"},
    risk: :read,
    toolset: :crashes,
    examples: [
      %{
        input: %{org_id: "org_01h455vb4pex5vsknk084sn02q"},
        output: %{
          nodes: [
            %{
              node: "ket@10.0.0.5",
              running: true,
              ready: true,
              version: "0.1.0",
              boot: "a1b2c3d4e5f6",
              restarts: 0,
              threads: 2,
              memory_max: 1_610_612_736,
              cgroup: true,
              error: nil
            }
          ]
        },
        note: "one jobs node"
      }
    ]

  @impl true
  def run(_actor, _input, _opts), do: {:ok, %{nodes: Symbolizer.cluster_status()}}
end
