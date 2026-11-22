defmodule Ket.Ops.Flags.CheckLifecycle do
  @moduledoc "Op `flags.check_lifecycle` (05 §7.2, OD-49): the daily lifecycle check of one project, now."

  alias Ket.Flags.Lifecycle
  alias Ket.Ops.Insights.Query
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "FlagsCheckLifecycleInput",
      type: :object,
      properties: %{
        project_id: %Schema{type: :string, description: "Project id (`prj_...`)"},
        digest: %Schema{
          type: :boolean,
          description: "also queue the weekly flag.stale_digest webhook event now"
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
      title: "FlagsCheckLifecycleOutput",
      type: :object,
      properties: %{
        checked: %Schema{type: :integer, description: "live flags checked"},
        stale: %Schema{type: :integer, description: "of which stale"},
        newly_stale: %Schema{type: :array, items: %Schema{type: :string}},
        refs_removed: %Schema{
          type: :array,
          items: %Schema{type: :string},
          description: "flags whose last code reference was removed since the previous check"
        },
        archive_ended: %Schema{
          type: :array,
          items: %Schema{type: :string},
          description: "archived flags whose 30 days ended now: they left the payloads"
        },
        digest: %Schema{type: :boolean, description: "a digest was queued"}
      }
    })
  end

  use Ket.Op,
    name: "flags.check_lifecycle",
    summary: "Run the flag lifecycle check now",
    description: """
    Runs the daily flag lifecycle check of the project now: stores each live flag's status (the flags.list badge,
    lifecycle_status) and stale_since, queues the webhook events flag.stale (newly stale) and flag.code_refs_removed
    (last code reference removed), and ends the 30 days of archived flags past them (flag.archive_ended; they leave
    every SDK payload). digest: true also queues the weekly flag.stale_digest. Statuses as in flags.stale_report.
    """,
    permission: "flags:write",
    scope: :project,
    input: Input,
    output: Output,
    http: {:post, "/api/v1/projects/:project_id/flag_lifecycle/check"},
    risk: :write,
    toolset: :flags,
    idempotent: true,
    examples: [
      %{
        input: %{project_id: "prj_01h455vb4pex5vsknk084sn02q"},
        output: %{
          checked: 12,
          stale: 2,
          newly_stale: ["old-banner"],
          refs_removed: [],
          archive_ended: ["legacy-pricing"],
          digest: false
        },
        note: "one flag newly stale"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    project_id = opts[:target].project_id
    o = Keyword.take(opts, [:conn, :now]) ++ [database: Query.database()]

    with {:ok, r} <- Lifecycle.check(project_id, o),
         {:ok, ended} <- Lifecycle.expire_archived(Keyword.put(o, :project_id, project_id)),
         {:ok, n} <- digest(input.digest, project_id) do
      out =
        Map.merge(r, %{archive_ended: Map.get(ended, project_id, []), digest: n > 0})

      {:ok, out, %{newly_stale: [nil, r.newly_stale], archive_ended: [nil, out.archive_ended]}}
    end
  end

  defp digest(true, project_id), do: Lifecycle.digest(project_id: project_id)
  defp digest(_, _project_id), do: {:ok, 0}
end
