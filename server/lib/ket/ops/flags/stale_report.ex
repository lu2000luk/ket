defmodule Ket.Ops.Flags.StaleReport do
  @moduledoc "Op `flags.stale_report` (05 §7.2, §16): lifecycle status of every live flag of a project."

  alias Ket.Flags.Lifecycle
  alias Ket.Ops.Insights.Query
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "FlagsStaleReportInput",
      type: :object,
      properties: %{
        project_id: %Schema{type: :string, description: "Project id (`prj_...`)"},
        status: %Schema{
          type: :string,
          enum: ["new", "active", "launched", "inactive", "expired", "stale"],
          description: "only flags with this status"
        }
      },
      required: [:project_id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "FlagsStaleReportOutput",
      type: :object,
      properties: %{
        flags: %Schema{
          type: :array,
          items: %Schema{
            type: :object,
            description:
              "{key, status, lifecycle, expires_on, owner_member_id, launched, inactive, expired, no_data, " <>
                "exposures_30d, dominant_variant, last_change_at, code_refs, safe_to_archive}"
          }
        }
      }
    })
  end

  use Ket.Op,
    name: "flags.stale_report",
    summary: "Find stale flags to clean up",
    description: """
    Computes the lifecycle status of every live flag of the project: new (< 7 days), launched (production served
    one variant to >= 99.9 % of exposures for 14 days and nothing changed for 14 days), inactive (no exposure in
    any environment for 30 days), expired (temporary and past expires_on), stale (temporary and launched,
    inactive or expired), else active. Each flag also lists its code reference count (flags.upload_code_refs);
    safe_to_archive = stale with no code references. Flags that track no exposures report no_data.
    """,
    permission: "flags:read",
    scope: :project,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/projects/:project_id/flag_lifecycle"},
    risk: :read,
    toolset: :flags,
    examples: [
      %{
        input: %{project_id: "prj_01h455vb4pex5vsknk084sn02q", status: "stale"},
        output: %{
          flags: [
            %{
              key: "old-banner",
              status: "stale",
              lifecycle: "temporary",
              expires_on: nil,
              owner_member_id: nil,
              launched: true,
              inactive: false,
              expired: false,
              no_data: false,
              exposures_30d: 0,
              dominant_variant: "on",
              last_change_at: "2026-01-10T10:00:00.000Z",
              code_refs: 0,
              safe_to_archive: true
            }
          ]
        },
        note: "cleanup candidates"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    o = Keyword.take(opts, [:conn, :now]) ++ [database: Query.database()]

    with {:ok, flags} <- Lifecycle.report(opts[:target].project_id, o) do
      {:ok, %{flags: Enum.filter(flags, &(input.status in [nil, &1.status]))}}
    end
  end
end
