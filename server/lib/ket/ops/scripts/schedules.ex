defmodule Ket.Ops.ScriptSchedules.Schedule do
  @moduledoc false
  require OpenApiSpex
  alias Ket.Ops.ScriptHandlers.Schemas
  alias OpenApiSpex.Schema

  OpenApiSpex.schema(%{
    title: "ScriptSchedule",
    type: :object,
    properties: %{
      script_id: %Schema{type: :string, description: "the script (`scr_`)"},
      script: %Schema{type: :string, description: "the script's slug"},
      name: %Schema{
        type: :string,
        description: "the schedule name (`schedules.cron(name, expr)`)"
      },
      cron: %Schema{type: :string, description: "five-field cron expression"},
      timezone: %Schema{type: :string, description: "IANA time zone of the expression"},
      enabled: %Schema{type: :boolean},
      catch_up: %Schema{type: :boolean, description: "missed runs fire after downtime"},
      next_run_at: %Schema{type: :string, format: :"date-time"},
      last_run_at: %Schema{type: :string, format: :"date-time", nullable: true}
    }
  })

  def example,
    do: %{
      script_id: "scr_01h455vb4pex5vsknk084sn02q",
      script: "digest",
      name: "daily",
      cron: "0 9 * * *",
      timezone: "Europe/Rome",
      enabled: true,
      catch_up: false,
      next_run_at: "2026-11-22T08:00:00.000000Z",
      last_run_at: "2026-11-21T08:00:00.000000Z"
    }

  def key_input(title, extra \\ %{}, required \\ []),
    do:
      Schemas.env_input(
        title,
        Map.merge(
          %{
            script_id: %Schema{type: :string, description: "the script (`scr_`)"},
            name: %Schema{type: :string, description: "the schedule name"}
          },
          extra
        ),
        [:script_id, :name | required]
      )
end

defmodule Ket.Ops.ScriptSchedules.List do
  @moduledoc "Op `script_schedules.list` (03 §6.2, §9.1): the environment's script cron schedules."
  alias Ket.Ops.Page
  alias Ket.Ops.ScriptHandlers.Schemas
  alias Ket.Ops.ScriptSchedules.Schedule
  alias Ket.Scripts.Schedules
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    OpenApiSpex.schema(Schemas.env_input("ScriptSchedulesListInput", Page.input()))
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "ScriptSchedulesListOutput",
      type: :object,
      properties: %{schedules: %Schema{type: :array, items: Schedule}, next: Page.next()}
    })
  end

  use Ket.Op,
    name: "script_schedules.list",
    summary: "List script cron schedules",
    description: """
    The cron schedules of the environment's deployed scripts (schedules.cron(name, expr).run handlers), by script
    and name, paged with limit (default 50, at most 200) and after: the cron expression and its time zone,
    whether it is enabled, whether missed runs are caught up after downtime, the next and the last run. Each
    occurrence runs once as a durable job (retries, then a dead letter).
    """,
    permission: "scripts:read",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/environments/:env_id/scripts/schedules"},
    risk: :read,
    toolset: :scripts,
    examples: [
      %{
        input: %{env_id: "env_01h455vb4pex5vsknk084sn02q"},
        output: %{schedules: [Schedule.example()], next: nil},
        note: "every schedule"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, {rows, next}} <- Schedules.list(opts[:target].env_id, Page.opts(input)),
         do: {:ok, %{schedules: Enum.map(rows, &Schedules.render/1), next: next}}
  end
end

defmodule Ket.Ops.ScriptSchedules.Update do
  @moduledoc "Op `script_schedules.update` (03 §9.1): the per-environment toggle of a schedule."
  alias Ket.Ops.ScriptSchedules.Schedule
  alias Ket.Scripts.Schedules
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(
      Schedule.key_input(
        "ScriptSchedulesUpdateInput",
        %{
          enabled: %Schema{
            type: :boolean,
            description: "false pauses the schedule in this environment"
          }
        },
        [:enabled]
      )
    )
  end

  use Ket.Op,
    name: "script_schedules.update",
    summary: "Enable or disable a script schedule",
    description: """
    Pauses (enabled false) or resumes a script's cron schedule in this environment; the script and its other
    environments are unchanged, and a redeploy keeps the setting. A resumed schedule starts at its next
    occurrence: runs missed while it was paused never fire, even with catchUp. Unknown schedules are not_found.
    """,
    permission: "scripts:deploy",
    scope: :environment,
    input: Input,
    output: Schedule,
    http: {:patch, "/api/v1/environments/:env_id/scripts/schedules"},
    risk: :write,
    toolset: :scripts,
    idempotent: true,
    examples: [
      %{
        input: %{
          env_id: "env_01h455vb4pex5vsknk084sn02q",
          script_id: "scr_01h455vb4pex5vsknk084sn02q",
          name: "daily",
          enabled: false
        },
        output: %{Schedule.example() | enabled: false},
        note: "pause it"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    env_id = opts[:target].env_id

    with {:ok, before} <- Schedules.get(env_id, input.script_id, input.name),
         {:ok, row} <- Schedules.set_enabled(env_id, input.script_id, input.name, input.enabled),
         do: {:ok, Schedules.render(row), %{enabled: [before.enabled, row.enabled]}}
  end
end

defmodule Ket.Ops.ScriptSchedules.Run do
  @moduledoc "Op `script_schedules.run` (03 §6.2): runs a schedule once, now."
  alias Ket.Ops.ScriptSchedules.Schedule
  alias Ket.Scripts.Schedules

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    OpenApiSpex.schema(Schedule.key_input("ScriptSchedulesRunInput"))
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex
    alias OpenApiSpex.Schema

    OpenApiSpex.schema(%{
      title: "ScriptSchedulesRunOutput",
      type: :object,
      properties: %{
        job_id: %Schema{type: :integer, description: "the Oban job of this run"},
        key: %Schema{
          type: :string,
          description: "its idempotency key (ctx.invocation.idempotencyKey)"
        },
        scheduled_at: %Schema{
          type: :string,
          format: :"date-time",
          description: "ctx.schedule.scheduledAt"
        }
      }
    })
  end

  use Ket.Op,
    name: "script_schedules.run",
    summary: "Run a script schedule now",
    description: """
    Runs a script's cron schedule once, now, outside its cron and also while it is paused, as the same durable job
    a scheduled occurrence gets (retries, then a dead letter). Its next scheduled run is unchanged. Returns the
    job id and the run's idempotency key. Unknown schedules are not_found.
    """,
    permission: "scripts:deploy",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:post, "/api/v1/environments/:env_id/scripts/schedules/run"},
    risk: :write,
    toolset: :scripts,
    examples: [
      %{
        input: %{
          env_id: "env_01h455vb4pex5vsknk084sn02q",
          script_id: "scr_01h455vb4pex5vsknk084sn02q",
          name: "daily"
        },
        output: %{
          job_id: 42,
          key:
            "env_01h455vb4pex5vsknk084sn02q:scr_01h455vb4pex5vsknk084sn02q:daily:2026-11-21T10:00:00Z:manual:inv_01h455vb4pex5vsknk084sn02q",
          scheduled_at: "2026-11-21T10:00:00Z"
        },
        note: "run it now"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, r} <- Schedules.run_now(opts[:target].env_id, input.script_id, input.name),
         do: {:ok, r, %{job_id: [nil, r.job_id]}}
  end
end
