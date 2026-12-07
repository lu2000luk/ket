defmodule Ket.Ops.CrmSync.SyncsCreate do
  @moduledoc "Op `audiences.create_sync` (05 §14.3, R-28: kind crm)."

  alias Ket.Messaging.Sync
  alias Ket.Ops.CrmSync.DestinationSchema, as: D
  alias Ket.Ops.CrmSync.SyncSchema, as: S
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AudiencesCreateSyncInput",
      type: :object,
      properties:
        D.env()
        |> Map.merge(S.fields())
        |> Map.merge(%{
          destination_id: %Schema{type: :string, description: "`sdn_` id"},
          kind: %Schema{
            type: :string,
            enum: ["crm", "ad_audience"],
            description: "crm (default); ad_audience is not available yet"
          }
        }),
      required: [:env_id, :destination_id, :cohort_id, :membership],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "audiences.create_sync",
    summary: "Sync a cohort to a CRM",
    description: """
    Creates a CRM sync: the cohort's members in this environment (matched by email or app user id) and the mapped
    person properties go to a sync destination on a schedule (every_15m, every_1h default, every_6h, daily,
    manual). membership says how belonging is written: property (a boolean field), list (HubSpot list, Salesforce
    Campaign) or tag (Intercom); the webhook takes any. on_exit: unset (default), delete (only records Ket
    created) or keep. Members without the match key are skipped and counted. The first run is queued by the
    schedule or audiences.run_sync; check the diff first with audiences.preview_sync.
    """,
    permission: "audiences:sync",
    scope: :environment,
    input: Input,
    output: S,
    http: {:post, "/api/v1/environments/:env_id/audience_syncs"},
    risk: :write,
    toolset: :messaging,
    undo: {:inverse, "audiences.delete_sync"},
    examples: [
      %{
        input: %{
          env_id: "env_01h455vb4pex5vsknk084sn02q",
          destination_id: "sdn_01h455vb4pex5vsknk084sn02q",
          cohort_id: "coh_01h455vb4pex5vsknk084sn02q",
          membership: %{mode: "list", name: "Ket trial users"},
          properties: [%{from: "plan", to: "ket_plan"}]
        },
        output: S.example(),
        note: "trial users to a HubSpot list with their plan"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    attrs = input |> Ket.Op.params() |> Map.delete(:env_id)

    with {:ok, s} <- Sync.create_sync(opts[:target], attrs),
         do: {:ok, S.render(s)}
  end
end

defmodule Ket.Ops.CrmSync.SyncsUpdate do
  @moduledoc "Op `audiences.update_sync` (05 §14.3)."

  alias Ket.Messaging.Sync
  alias Ket.Ops.CrmSync.SyncSchema, as: S

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AudiencesUpdateSyncInput",
      type: :object,
      properties: Map.merge(S.id_input(), S.fields()),
      required: [:env_id, :id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "audiences.update_sync",
    summary: "Update a CRM sync",
    description: """
    Changes a CRM sync's cohort, membership, mapped properties, match key, on_exit or schedule. A new membership
    mode or name makes the next run create or find the new list, tag or field. The next run writes the
    differences: members of a new cohort are added, those no longer in it get on_exit.
    """,
    permission: "audiences:sync",
    scope: :environment,
    input: Input,
    output: S,
    http: {:patch, "/api/v1/environments/:env_id/audience_syncs/:id"},
    risk: :write,
    toolset: :messaging,
    examples: [
      %{
        input: %{
          env_id: "env_01h455vb4pex5vsknk084sn02q",
          id: "asy_01h455vb4pex5vsknk084sn02q",
          schedule: "daily"
        },
        output: S.example(%{schedule: "daily"}),
        note: "sync once a day"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    t = opts[:target]
    attrs = input |> Ket.Op.params() |> Map.drop([:env_id, :id])

    with {:ok, old} <- Sync.get_sync(t, input.id),
         {:ok, s} <- Sync.update_sync(t, input.id, attrs) do
      old = S.render(old)
      new = S.render(s)
      {:ok, new, for(k <- Map.keys(attrs), into: %{}, do: {k, [old[k], new[k]]})}
    end
  end
end

defmodule Ket.Ops.CrmSync.SyncsRun do
  @moduledoc "Op `audiences.run_sync` (05 §14.3)."

  alias Ket.Messaging.Sync
  alias Ket.Ops.CrmSync.SyncSchema, as: S
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AudiencesRunSyncInput",
      type: :object,
      properties: S.id_input(),
      required: [:env_id, :id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AudiencesRunSyncOutput",
      type: :object,
      properties: %{sync: S, queued: %Schema{type: :boolean}}
    })
  end

  use Ket.Op,
    name: "audiences.run_sync",
    summary: "Run a CRM sync now",
    description: """
    Queues a run of a CRM sync now (also a paused or manual one; a run already waiting absorbs it). The run writes
    the cohort's adds, updates and removals to the destination; read the outcome with audiences.get_sync
    (last_result). It sends end-user data to a third party: models always need a human confirmation.
    """,
    permission: "audiences:sync",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:post, "/api/v1/environments/:env_id/audience_syncs/:id/run"},
    risk: :egress,
    confirm: :always,
    toolset: :messaging,
    examples: [
      %{
        input: %{env_id: "env_01h455vb4pex5vsknk084sn02q", id: "asy_01h455vb4pex5vsknk084sn02q"},
        output: %{sync: S.example(), queued: true},
        note: "run now"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, s} <- Sync.run_sync(opts[:target], input.id),
         do: {:ok, %{sync: S.render(s), queued: true}, :unchanged}
  end
end

defmodule Ket.Ops.CrmSync.SyncsPause do
  @moduledoc "Op `audiences.pause_sync` (05 §14.3)."

  alias Ket.Messaging.Sync
  alias Ket.Ops.CrmSync.SyncSchema, as: S

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AudiencesPauseSyncInput",
      type: :object,
      properties: S.id_input(),
      required: [:env_id, :id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "audiences.pause_sync",
    summary: "Pause a CRM sync",
    description:
      "Stops a CRM sync's scheduled runs (status paused). Data subject erasures and manual runs (audiences.run_sync) still run. Resume with audiences.resume_sync.",
    permission: "audiences:sync",
    scope: :environment,
    input: Input,
    output: S,
    http: {:post, "/api/v1/environments/:env_id/audience_syncs/:id/pause"},
    risk: :write,
    toolset: :messaging,
    undo: {:inverse, "audiences.resume_sync"},
    examples: [
      %{
        input: %{env_id: "env_01h455vb4pex5vsknk084sn02q", id: "asy_01h455vb4pex5vsknk084sn02q"},
        output: S.example(%{status: "paused"}),
        note: "pause"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, s} <- Sync.pause_sync(opts[:target], input.id),
         do: {:ok, S.render(s), %{status: [nil, "paused"]}}
  end
end

defmodule Ket.Ops.CrmSync.SyncsResume do
  @moduledoc "Op `audiences.resume_sync` (05 §14.3)."

  alias Ket.Messaging.Sync
  alias Ket.Ops.CrmSync.SyncSchema, as: S

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AudiencesResumeSyncInput",
      type: :object,
      properties: S.id_input(),
      required: [:env_id, :id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "audiences.resume_sync",
    summary: "Resume a CRM sync",
    description:
      "Resumes a paused or failing CRM sync: status active, failure streak reset; the schedule runs it again.",
    permission: "audiences:sync",
    scope: :environment,
    input: Input,
    output: S,
    http: {:post, "/api/v1/environments/:env_id/audience_syncs/:id/resume"},
    risk: :write,
    toolset: :messaging,
    undo: {:inverse, "audiences.pause_sync"},
    examples: [
      %{
        input: %{env_id: "env_01h455vb4pex5vsknk084sn02q", id: "asy_01h455vb4pex5vsknk084sn02q"},
        output: S.example(),
        note: "resume"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, s} <- Sync.resume_sync(opts[:target], input.id),
         do: {:ok, S.render(s), %{status: [nil, "active"]}}
  end
end

defmodule Ket.Ops.CrmSync.SyncsDelete do
  @moduledoc "Op `audiences.delete_sync` (05 §14.3)."

  alias Ket.Messaging.Sync
  alias Ket.Ops.CrmSync.SyncSchema, as: S

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AudiencesDeleteSyncInput",
      type: :object,
      properties: S.id_input(),
      required: [:env_id, :id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "audiences.delete_sync",
    summary: "Delete a CRM sync",
    description:
      "Deletes a CRM sync and forgets which users it synced. Remote records, lists, tags and fields stay as they are.",
    permission: "audiences:sync",
    scope: :environment,
    input: Input,
    output: S,
    http: {:delete, "/api/v1/environments/:env_id/audience_syncs/:id"},
    risk: :destructive,
    toolset: :messaging,
    undo: :soft_delete,
    examples: [
      %{
        input: %{env_id: "env_01h455vb4pex5vsknk084sn02q", id: "asy_01h455vb4pex5vsknk084sn02q"},
        output: S.example(),
        note: "delete"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, s} <- Sync.delete_sync(opts[:target], input.id),
         do: {:ok, S.render(s), %{deleted: [false, true]}}
  end
end

defmodule Ket.Ops.CrmSync.SyncsGet do
  @moduledoc "Op `audiences.get_sync` (05 §14.3)."

  alias Ket.Messaging.Sync
  alias Ket.Ops.CrmSync.SyncSchema, as: S

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AudiencesGetSyncInput",
      type: :object,
      properties: S.id_input(),
      required: [:env_id, :id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "audiences.get_sync",
    summary: "Get a CRM sync",
    description:
      "Reads one CRM sync: cohort, destination, membership, mapped properties, schedule, status, failure streak and the last run's result (added, updated, removed, skipped, failed, the first 20 errors).",
    permission: "messaging:read",
    scope: :environment,
    input: Input,
    output: S,
    http: {:get, "/api/v1/environments/:env_id/audience_syncs/:id"},
    risk: :read,
    toolset: :messaging,
    examples: [
      %{
        input: %{env_id: "env_01h455vb4pex5vsknk084sn02q", id: "asy_01h455vb4pex5vsknk084sn02q"},
        output:
          S.example(%{
            destination_ref: "8812",
            last_synced_at: "2026-03-01T11:00:00.000Z",
            last_result: %{
              "added" => 120,
              "updated" => 4,
              "removed" => 2,
              "skipped" => 3,
              "failed" => 0,
              "errors" => []
            }
          }),
        note: "after a run"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, s} <- Sync.get_sync(opts[:target], input.id), do: {:ok, S.render(s)}
  end
end

defmodule Ket.Ops.CrmSync.SyncsList do
  @moduledoc "Op `audiences.list_syncs` (05 §14.3)."

  alias Ket.Messaging.Sync
  alias Ket.Ops.CrmSync.DestinationSchema, as: D
  alias Ket.Ops.CrmSync.SyncSchema, as: S
  alias Ket.Ops.Page
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AudiencesListSyncsInput",
      type: :object,
      properties:
        D.env()
        |> Map.merge(Page.input())
        |> Map.merge(%{
          destination_id: %Schema{type: :string},
          cohort_id: %Schema{type: :string},
          status: %Schema{type: :string, enum: ["active", "paused", "failing"]}
        }),
      required: [:env_id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AudiencesListSyncsOutput",
      type: :object,
      properties: %{syncs: %Schema{type: :array, items: S}, next: Page.next()}
    })
  end

  use Ket.Op,
    name: "audiences.list_syncs",
    summary: "List CRM syncs",
    description:
      "Lists the environment's CRM syncs, oldest first, optionally of one destination, cohort or status (failing shows the broken ones); paged with limit/after.",
    permission: "messaging:read",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/environments/:env_id/audience_syncs"},
    risk: :read,
    toolset: :messaging,
    examples: [
      %{
        input: %{env_id: "env_01h455vb4pex5vsknk084sn02q", status: "failing"},
        output: %{syncs: [S.example(%{status: "failing", failure_streak: 3})], next: nil},
        note: "failing syncs"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    page =
      input
      |> Page.opts()
      |> Keyword.merge(
        destination_id: input.destination_id,
        cohort_id: input.cohort_id,
        status: input.status
      )

    with {:ok, {ss, next}} <- Sync.page_syncs(opts[:target], page),
         do: {:ok, %{syncs: Enum.map(ss, &S.render/1), next: next}}
  end
end

defmodule Ket.Ops.CrmSync.SyncsPreview do
  @moduledoc "Op `audiences.preview_sync` (05 §14.3): the next run's diff without writing."

  alias Ket.Messaging.Sync
  alias Ket.Ops.CrmSync.SyncSchema, as: S
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AudiencesPreviewSyncInput",
      type: :object,
      properties: S.id_input(),
      required: [:env_id, :id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AudiencesPreviewSyncOutput",
      type: :object,
      properties: %{
        adds: %Schema{type: :integer},
        updates: %Schema{type: :integer},
        removes: %Schema{type: :integer},
        skipped: %Schema{type: :integer, description: "members without the match key"},
        dsr_pending: %Schema{
          type: :integer,
          description: "erased users still to be removed remotely"
        },
        samples: %Schema{
          type: :array,
          maxItems: 10,
          items: %Schema{
            type: :object,
            properties: %{
              action: %Schema{
                type: :string,
                description: "add, update, or the on_exit of a removal"
              },
              user_id: %Schema{type: :string},
              match: %Schema{type: :string, nullable: true},
              props: %Schema{type: :object, additionalProperties: true}
            }
          }
        }
      }
    })
  end

  use Ket.Op,
    name: "audiences.preview_sync",
    summary: "Preview a CRM sync run",
    description: """
    Computes what the next run of a CRM sync would write, without calling the destination: counts of adds,
    updates (changed values), removals (left the cohort), skipped members (no match key), pending erasures, and
    up to 10 sample records with their match value and mapped properties. Without pii:read, PII-tagged values are
    "[pii]".
    """,
    permission: "messaging:read",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/environments/:env_id/audience_syncs/:id/preview"},
    risk: :read,
    toolset: :messaging,
    pii_output: true,
    examples: [
      %{
        input: %{env_id: "env_01h455vb4pex5vsknk084sn02q", id: "asy_01h455vb4pex5vsknk084sn02q"},
        output: %{
          adds: 120,
          updates: 4,
          removes: 2,
          skipped: 3,
          dsr_pending: 0,
          samples: [
            %{
              action: "add",
              user_id: "usr_01h455vb4pex5vsknk084sn02q",
              match: "ada@example.com",
              props: %{"ket_plan" => "pro"}
            }
          ]
        },
        note: "before the first run"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    t = opts[:target]

    with {:ok, s} <- Sync.get_sync(t, input.id),
         {:ok, p} <- Sync.preview_sync(t, input.id) do
      {:ok, Map.update!(p, :samples, &Enum.map(&1, fn x -> mask(x, s, opts[:mask_pii]) end))}
    end
  end

  # OD-26: PII-tagged person properties (and an email match) are masked without pii:read
  defp mask(x, _s, nil), do: x

  defp mask(x, s, tagged) do
    to_mask =
      for %{"from" => f, "to" => t} <- s.properties,
          MapSet.member?(tagged, f),
          into: MapSet.new(),
          do: t

    email? = s.match_on == :email and Enum.any?(["$email", "email"], &MapSet.member?(tagged, &1))

    %{
      x
      | match: if(email? and x.match, do: "[pii]", else: x.match),
        props:
          Map.new(x.props, fn {k, v} ->
            {k, if(v != nil and MapSet.member?(to_mask, k), do: "[pii]", else: v)}
          end)
    }
  end
end

defmodule Ket.Ops.CrmSync.SyncsMembers do
  @moduledoc "Op `audiences.list_sync_members` (05 §14.3): the synced state of a CRM sync."

  alias Ket.Messaging.Sync
  alias Ket.Ops.CrmSync.SyncSchema, as: S
  alias Ket.Ops.Page
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AudiencesListSyncMembersInput",
      type: :object,
      properties: Map.merge(S.id_input(), Page.input()),
      required: [:env_id, :id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AudiencesListSyncMembersOutput",
      type: :object,
      properties: %{
        members: %Schema{
          type: :array,
          items: %Schema{
            type: :object,
            properties: %{
              user_id: %Schema{type: :string},
              remote_id: %Schema{
                type: :string,
                nullable: true,
                description: "the CRM record id (webhook: the match value)"
              },
              ket_created: %Schema{type: :boolean},
              dsr: %Schema{type: :boolean, description: "erased, waiting for the remote removal"},
              updated_at: %Schema{type: :string, format: :"date-time"}
            }
          }
        },
        next: Page.next()
      }
    })
  end

  use Ket.Op,
    name: "audiences.list_sync_members",
    summary: "List the users a CRM sync wrote",
    description:
      "Lists the users a CRM sync has written to its destination, by user id: the remote record id, whether Ket created the record (only those are deleted by on_exit delete) and pending erasures; paged with limit/after.",
    permission: "messaging:read",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/environments/:env_id/audience_syncs/:id/members"},
    risk: :read,
    toolset: :messaging,
    examples: [
      %{
        input: %{env_id: "env_01h455vb4pex5vsknk084sn02q", id: "asy_01h455vb4pex5vsknk084sn02q"},
        output: %{
          members: [
            %{
              user_id: "usr_01h455vb4pex5vsknk084sn02q",
              remote_id: "51",
              ket_created: true,
              dsr: false,
              updated_at: "2026-03-01T11:00:00.000Z"
            }
          ],
          next: nil
        },
        note: "synced users"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, {ms, next}} <-
           Sync.page_members(opts[:target], input.id, Page.opts(input)) do
      {:ok,
       %{
         members:
           Enum.map(ms, &Map.take(&1, [:user_id, :remote_id, :ket_created, :dsr, :updated_at])),
         next: next
       }}
    end
  end
end
