defmodule Ket.Ops.Flags.StaleReport do
  @moduledoc "Op `flags.stale_report` (05 §7.2, §16): lifecycle status of every flag of a project."

  alias Ket.Flags.Lifecycle
  alias Ket.Ops.Insights.Query
  alias Ket.Ops.Page
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "FlagsStaleReportInput",
      type: :object,
      properties:
        Map.merge(Page.input(), %{
          project_id: %Schema{type: :string, description: "Project id (`prj_...`)"},
          status: %Schema{
            type: :string,
            enum: ["new", "active", "launched", "inactive", "expired", "stale", "archived"],
            description: "only flags with this status"
          },
          safe_to_archive: %Schema{
            type: :boolean,
            description: "only flags that are (true) or are not (false) safe to archive"
          },
          archived: %Schema{
            type: :boolean,
            description: "include archived flags (status archived, with payload_until and served)"
          }
        }),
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
              "{flag_id, key, status, lifecycle, expires_on, owner_member_id, launched, inactive, expired, " <>
                "refs_removed, refs_removed_at, no_data, exposures_30d, evaluations_30d, dominant_variant, " <>
                "last_change_at, code_refs, safe_to_archive, stale_since, checked_at, archived_at, " <>
                "payload_until, served}"
          }
        },
        next: Page.next()
      }
    })
  end

  use Ket.Op,
    name: "flags.stale_report",
    summary: "Find stale flags to clean up",
    description: """
    Computes the lifecycle status of the project's flags, sorted by key, `limit` per page: new (< 7 days),
    launched (production served one variant to >= 99.9 % of evaluations and of exposures, for 14 days and nothing
    changed for 14 days), inactive (no evaluation or exposure in any environment for 30 days), expired (temporary
    and past expires_on), stale (temporary and launched, inactive, expired or refs_removed: its last code reference
    was removed), else active; archived: true adds archived flags (status archived; served until payload_until,
    30 days after archiving). code_refs counts flags.upload_code_refs references; safe_to_archive = stale with no
    reference and launched, inactive or expired. Flags without usage data (no exposures tracked, no SDK evaluation summaries) report no_data.
    stale_since and checked_at come from the daily check (flags.check_lifecycle).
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
              flag_id: "flg_01h455vb4pex5vsknk084sn02q",
              key: "old-banner",
              status: "stale",
              lifecycle: "temporary",
              expires_on: nil,
              owner_member_id: nil,
              launched: true,
              inactive: false,
              expired: false,
              refs_removed: false,
              refs_removed_at: nil,
              no_data: false,
              exposures_30d: 0,
              evaluations_30d: 120_000,
              dominant_variant: "on",
              last_change_at: "2026-01-10T10:00:00.000Z",
              code_refs: 0,
              safe_to_archive: true,
              stale_since: "2026-02-01T03:15:00.000Z",
              checked_at: "2026-02-10T03:15:00.000Z",
              archived_at: nil,
              payload_until: nil,
              served: true
            }
          ],
          next: nil
        },
        note: "cleanup candidates"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    o =
      Keyword.take(opts, [:conn, :now]) ++
        [
          database: Query.database(),
          archived: input.archived == true or input.status == "archived"
        ]

    with {:ok, flags} <- Lifecycle.report(opts[:target].project_id, o),
         flags = Enum.filter(flags, &keep?(&1, input)),
         {:ok, {page, next}} <- Ket.Repo.Page.list(flags, & &1.key, input.limit, input.after),
         do: {:ok, %{flags: page, next: next}}
  end

  defp keep?(f, input),
    do: input.status in [nil, f.status] and input.safe_to_archive in [nil, f.safe_to_archive]
end
