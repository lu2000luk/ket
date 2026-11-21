defmodule Ket.Ops.Crashes.SpoolStatus do
  @moduledoc """
  Op `crashes.spool_status` (06 §2.3): the crash attachment spool of every edge node. The spool is per node and
  per install (not per environment), so the Op is org-scoped and needs `instance:read` (org owner/admin).
  """

  alias Ket.Crashes.Spool

  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "CrashesSpoolStatusInput",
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
      title: "CrashesSpoolStatusOutput",
      type: :object,
      properties: %{
        nodes: %Schema{
          type: :array,
          items: %Schema{
            type: :object,
            properties: %{
              node: %Schema{type: :string},
              used_bytes: %Schema{type: :integer},
              max_bytes: %Schema{type: :integer, description: "KET_CRASH_SPOOL_MAX_BYTES"},
              files: %Schema{type: :integer},
              oldest_file_at: %Schema{type: :string, format: :"date-time", nullable: true},
              retention_s: %Schema{type: :integer, description: "KET_CRASH_SPOOL_RETENTION_S"},
              error: %Schema{type: :string, description: "set when the node did not answer"}
            }
          }
        }
      }
    })
  end

  use Ket.Op,
    name: "crashes.spool_status",
    summary: "Crash attachment spool usage per edge node",
    description: """
    Reports each edge node's crash attachment spool (the WAL blob directory): bytes used, the cap
    (KET_CRASH_SPOOL_MAX_BYTES; past it attachments are dropped while crashes are still accepted), the file count,
    the oldest file's time and the retention after which files are deleted (KET_CRASH_SPOOL_RETENTION_S). A node
    that does not answer within 5 s is listed with an error.
    """,
    permission: "instance:read",
    scope: :org,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/orgs/:org_id/crash-spool"},
    risk: :read,
    toolset: :crashes,
    examples: [
      %{
        input: %{org_id: "org_01h455vb4pex5vsknk084sn02q"},
        output: %{
          nodes: [
            %{
              node: "ket@10.0.0.5",
              used_bytes: 1_048_576,
              max_bytes: 5_368_709_120,
              files: 3,
              oldest_file_at: "2026-11-19T08:00:00Z",
              retention_s: 604_800
            }
          ]
        },
        note: "one edge node"
      }
    ]

  @impl true
  def run(_actor, _input, _opts), do: {:ok, %{nodes: Spool.cluster_status()}}
end
