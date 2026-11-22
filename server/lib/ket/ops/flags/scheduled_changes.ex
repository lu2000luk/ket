defmodule Ket.Ops.Flags.ScheduledChange do
  @moduledoc false
  # output schema of the scheduled change Ops (05 §5.3) and their shared input fields
  require OpenApiSpex
  alias Ket.Ops.Flags.EnvFlag
  alias OpenApiSpex.Schema

  @statuses ["pending", "applied", "failed", "cancelled"]

  OpenApiSpex.schema(%{
    title: "FlagScheduledChange",
    type: :object,
    properties: %{
      id: %Schema{type: :string, description: "`fsc_` id"},
      flag_id: %Schema{type: :string},
      key: %Schema{type: :string, description: "flag key"},
      env_id: %Schema{type: :string},
      run_at: %Schema{type: :string, format: :"date-time"},
      patch: %Schema{type: :object, description: "the state fields (and `enabled`) it sets"},
      status: %Schema{type: :string, enum: @statuses},
      comment: %Schema{type: :string, nullable: true},
      created_by: %Schema{type: :string},
      applied_at: %Schema{type: :string, format: :"date-time", nullable: true},
      applied_version: %Schema{
        type: :integer,
        nullable: true,
        description: "the flag state version it wrote"
      },
      error: %Schema{type: :string, nullable: true, description: "why it failed"},
      cancelled_by: %Schema{type: :string, nullable: true},
      created_at: %Schema{type: :string, format: :"date-time"},
      updated_at: %Schema{type: :string, format: :"date-time"}
    }
  })

  @fields [
    :id,
    :flag_id,
    :key,
    :env_id,
    :run_at,
    :patch,
    :status,
    :comment,
    :created_by,
    :applied_at,
    :applied_version,
    :error,
    :cancelled_by
  ]

  @doc false
  def statuses, do: @statuses

  @doc false
  def render(c),
    do:
      c |> Map.take(@fields) |> Map.merge(%{created_at: c.inserted_at, updated_at: c.updated_at})

  @doc false
  # what a schedule may set: the flags.update state fields plus enabled
  def patch_schema,
    do: %Schema{
      type: :object,
      properties:
        Map.put(EnvFlag.state_properties(), :enabled, %Schema{
          type: :boolean,
          description: "false = kill switch"
        }),
      additionalProperties: false,
      minProperties: 1,
      description:
        "the flags.update state fields and/or `enabled`, applied in one new state version at run_at"
    }

  @doc false
  def example(over \\ %{}),
    do:
      Map.merge(
        %{
          id: "fsc_01h455vb4pex5vsknk084sn02q",
          flag_id: "flg_01h455vb4pex5vsknk084sn02q",
          key: "new-checkout",
          env_id: "env_01h455vb4pex5vsknk084sn02q",
          run_at: "2026-12-01T09:00:00.000000Z",
          patch: %{"enabled" => true},
          status: "pending",
          comment: "launch at 9",
          created_by: "mem_01h455vb4pex5vsknk084sn02q",
          applied_at: nil,
          applied_version: nil,
          error: nil,
          cancelled_by: nil,
          created_at: "2026-11-30T10:00:00.000000Z",
          updated_at: "2026-11-30T10:00:00.000000Z"
        },
        over
      )

  @doc false
  def env_property, do: %Schema{type: :string, description: "Environment id (`env_...`)"}
end

defmodule Ket.Ops.Flags.ScheduleChange do
  @moduledoc "Op `flags.schedule_change` (05 §5.3, §16)."

  alias Ket.Flags.{Schedules, Store}
  alias Ket.Ops.Flags.{Definition, EnvFlag, ScheduledChange}
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "FlagsScheduleChangeInput",
      type: :object,
      properties: %{
        env_id: ScheduledChange.env_property(),
        key: Definition.key_property(),
        run_at: %Schema{type: :string, format: :"date-time", description: "when it applies"},
        patch: ScheduledChange.patch_schema(),
        comment: %Schema{type: :string, maxLength: 500},
        dry_run: %Schema{
          type: :boolean,
          description: "validate against the current state; nothing is stored"
        }
      },
      required: [:env_id, :key, :run_at, :patch],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "flags.schedule_change",
    summary: "Schedule a flag change",
    description: """
    Schedules a change of a flag's state in one environment at run_at (future, at most a year ahead): patch holds
    the flags.update fields (rules, default_serve, targets, ...) and/or enabled, applied together in one new
    state version by a job that runs every minute (late after downtime, never twice). The patch is checked now
    against the current state and again when it applies; if it no longer applies the change is failed and the
    flag.scheduled_change_failed webhook fires. Changes due the same minute apply in creation order. Cancel with
    flags.cancel_scheduled_change.
    """,
    permission: "flags:write",
    scope: :environment,
    input: Input,
    output: ScheduledChange,
    http: {:post, "/api/v1/environments/:env_id/flags/:key/scheduled-changes"},
    risk: :write,
    toolset: :flags,
    confirm: :production,
    dry_run: true,
    approval: true,
    undo: {:inverse, "flags.cancel_scheduled_change"},
    examples: [
      %{
        input: %{
          env_id: "env_01h455vb4pex5vsknk084sn02q",
          key: "new-checkout",
          run_at: "2026-12-01T09:00:00Z",
          patch: %{enabled: true},
          comment: "launch at 9"
        },
        output: ScheduledChange.example(),
        note: "turn it on tomorrow at 9"
      }
    ]

  @impl Ket.Op
  def approval_base(input, t), do: EnvFlag.approval_base(t.env_id, input.key)

  @impl Ket.Op
  def run(actor, input, opts) do
    env_id = opts[:target].env_id

    attrs = %{
      run_at: input.run_at,
      patch: input.patch,
      comment: input.comment
    }

    create = fn -> Schedules.create(env_id, input.key, attrs, actor) end
    if input.dry_run, do: dry_run(create), else: created(create.(), input)
  end

  # what scheduling would store, in a rolled-back transaction
  defp dry_run(create) do
    with {:ok, c, _} <- Store.preview(create, fn -> nil end),
         do: {:ok, ScheduledChange.render(c), %{dry_run: [nil, true]}}
  end

  defp created({:ok, c}, input),
    do:
      {:ok, ScheduledChange.render(c),
       %{key: [nil, input.key], run_at: [nil, c.run_at], patch: [nil, c.patch]}}

  defp created(error, _input), do: error
end

defmodule Ket.Ops.Flags.UpdateScheduledChange do
  @moduledoc "Op `flags.update_scheduled_change` (05 §5.3)."

  alias Ket.Flags.Schedules
  alias Ket.Ops.Flags.ScheduledChange
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "FlagsUpdateScheduledChangeInput",
      type: :object,
      properties: %{
        env_id: ScheduledChange.env_property(),
        id: %Schema{type: :string, description: "`fsc_` id"},
        run_at: %Schema{type: :string, format: :"date-time"},
        patch: ScheduledChange.patch_schema(),
        comment: %Schema{type: :string, maxLength: 500}
      },
      required: [:env_id, :id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "flags.update_scheduled_change",
    summary: "Reschedule or edit a scheduled flag change",
    description: """
    Changes run_at, patch (replaced as a whole) and/or comment of a pending scheduled flag change; the patch is
    checked again against the flag's current state. Applied, failed and cancelled changes cannot change.
    """,
    permission: "flags:write",
    scope: :environment,
    input: Input,
    output: ScheduledChange,
    http: {:patch, "/api/v1/environments/:env_id/scheduled-changes/:id"},
    risk: :write,
    toolset: :flags,
    confirm: :production,
    approval: true,
    examples: [
      %{
        input: %{
          env_id: "env_01h455vb4pex5vsknk084sn02q",
          id: "fsc_01h455vb4pex5vsknk084sn02q",
          run_at: "2026-12-02T09:00:00Z"
        },
        output: ScheduledChange.example(%{run_at: "2026-12-02T09:00:00.000000Z"}),
        note: "one day later"
      }
    ]

  @impl Ket.Op
  def run(actor, input, opts) do
    env_id = opts[:target].env_id
    attrs = Map.take(Ket.Op.params(input), [:run_at, :patch, :comment])

    with {:ok, old} <- Schedules.get(env_id, input.id),
         {:ok, c} <- Schedules.update(env_id, input.id, attrs, actor) do
      {:ok, ScheduledChange.render(c),
       %{run_at: [old.run_at, c.run_at], patch: [old.patch, c.patch], key: [nil, c.key]}}
    end
  end
end

defmodule Ket.Ops.Flags.CancelScheduledChange do
  @moduledoc "Op `flags.cancel_scheduled_change` (05 §5.3, §16)."

  alias Ket.Flags.Schedules
  alias Ket.Ops.Flags.ScheduledChange
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "FlagsCancelScheduledChangeInput",
      type: :object,
      properties: %{
        env_id: ScheduledChange.env_property(),
        id: %Schema{type: :string, description: "`fsc_` id"},
        comment: %Schema{type: :string, maxLength: 500}
      },
      required: [:env_id, :id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "flags.cancel_scheduled_change",
    summary: "Cancel a scheduled flag change",
    description: """
    Cancels a pending scheduled flag change; nothing is applied. Cancelling never needs an approval.
    """,
    permission: "flags:write",
    scope: :environment,
    input: Input,
    output: ScheduledChange,
    http: {:post, "/api/v1/environments/:env_id/scheduled-changes/:id/cancel"},
    risk: :write,
    toolset: :flags,
    confirm: :production,
    examples: [
      %{
        input: %{env_id: "env_01h455vb4pex5vsknk084sn02q", id: "fsc_01h455vb4pex5vsknk084sn02q"},
        output:
          ScheduledChange.example(%{
            status: "cancelled",
            cancelled_by: "mem_01h455vb4pex5vsknk084sn02q"
          }),
        note: "not tomorrow after all"
      }
    ]

  @impl Ket.Op
  def run(actor, input, opts) do
    with {:ok, c} <- Schedules.cancel(opts[:target].env_id, input.id, actor, input.comment),
         do:
           {:ok, ScheduledChange.render(c),
            %{status: [:pending, :cancelled], key: [nil, c.key], comment: [nil, input.comment]}}
  end
end

defmodule Ket.Ops.Flags.GetScheduledChange do
  @moduledoc "Op `flags.get_scheduled_change` (05 §5.3)."

  alias Ket.Flags.Schedules
  alias Ket.Ops.Flags.ScheduledChange
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "FlagsGetScheduledChangeInput",
      type: :object,
      properties: %{
        env_id: ScheduledChange.env_property(),
        id: %Schema{type: :string, description: "`fsc_` id"}
      },
      required: [:env_id, :id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "flags.get_scheduled_change",
    summary: "Get a scheduled flag change",
    description: """
    One scheduled flag change: when it runs, its patch, status (pending, applied with the version it wrote,
    failed with the error, cancelled) and who scheduled it.
    """,
    permission: "flags:read",
    scope: :environment,
    input: Input,
    output: ScheduledChange,
    http: {:get, "/api/v1/environments/:env_id/scheduled-changes/:id"},
    risk: :read,
    toolset: :flags,
    examples: [
      %{
        input: %{env_id: "env_01h455vb4pex5vsknk084sn02q", id: "fsc_01h455vb4pex5vsknk084sn02q"},
        output: ScheduledChange.example(),
        note: "a pending change"
      }
    ]

  @impl Ket.Op
  def run(_actor, input, opts) do
    with {:ok, c} <- Schedules.get(opts[:target].env_id, input.id),
         do: {:ok, ScheduledChange.render(c)}
  end
end

defmodule Ket.Ops.Flags.ListScheduledChanges do
  @moduledoc "Op `flags.list_scheduled_changes` (05 §5.3)."

  alias Ket.Flags.Schedules
  alias Ket.Ops.{Flags.ScheduledChange, Page}
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "FlagsListScheduledChangesInput",
      type: :object,
      properties:
        Map.merge(Page.input(), %{
          env_id: ScheduledChange.env_property(),
          key: %Schema{type: :string, description: "only this flag's changes"},
          status: %Schema{type: :string, enum: ScheduledChange.statuses()}
        }),
      required: [:env_id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "FlagsListScheduledChangesOutput",
      type: :object,
      properties: %{
        scheduled_changes: %Schema{type: :array, items: ScheduledChange},
        next: Page.next()
      }
    })
  end

  use Ket.Op,
    name: "flags.list_scheduled_changes",
    summary: "List scheduled flag changes",
    description: """
    Lists the environment's scheduled flag changes by run_at, `limit` per page (default 50); pass `next` as `after`
    for the following page. Filter by flag `key` and `status` (pending: what is still to come; failed: what needs
    a human).
    """,
    permission: "flags:read",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/environments/:env_id/scheduled-changes"},
    risk: :read,
    toolset: :flags,
    examples: [
      %{
        input: %{env_id: "env_01h455vb4pex5vsknk084sn02q", status: "pending"},
        output: %{scheduled_changes: [ScheduledChange.example()], next: nil},
        note: "what is still to come"
      }
    ]

  @impl Ket.Op
  def run(_actor, input, opts) do
    o = [key: input.key, status: status(input.status)] ++ Page.opts(input)

    with {:ok, {rows, next}} <- Schedules.page(opts[:target].env_id, o),
         do: {:ok, %{scheduled_changes: Enum.map(rows, &ScheduledChange.render/1), next: next}}
  end

  defp status(nil), do: nil
  defp status(s), do: String.to_existing_atom(s)
end
