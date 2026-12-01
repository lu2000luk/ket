defmodule Ket.Ops.Analytics.FreezeOutput do
  @moduledoc false
  require OpenApiSpex
  alias Ket.Analytics.Freeze, as: AnalyticsFreeze
  alias OpenApiSpex.Schema

  OpenApiSpex.schema(%{
    title: "AnalyticsFreezeOutput",
    type: :object,
    properties: %{
      frozen: %Schema{type: :boolean, description: "analytics writes are held"},
      by: %Schema{
        type: :string,
        nullable: true,
        description: "who froze them (`cli` or `<actor kind>:<id>`)"
      },
      since: %Schema{type: :string, format: :"date-time", nullable: true},
      queues: %Schema{
        type: :array,
        items: %Schema{type: :string},
        description: "the background job queues a freeze pauses"
      }
    },
    required: [:frozen, :by, :since, :queues]
  })

  @doc false
  def render(%{frozen: frozen, by: by, since: since, queues: queues}),
    do: %{
      frozen: frozen,
      by: by,
      since: since && DateTime.to_iso8601(since),
      queues: Enum.map(queues, &to_string/1)
    }

  @doc false
  def by(%{kind: kind, id: id}), do: "#{kind}:#{id}"

  @doc false
  def result(:ok, change),
    do: {:ok, render(AnalyticsFreeze.status()), %{"frozen" => change}}

  def result({:error, :busy}, _change),
    do:
      {:error,
       Ket.Error.new(
         :unavailable,
         "frozen, but an analytics insert is still running: call again to wait"
       )}

  def result({:error, reason}, _change),
    do: {:error, Ket.Error.new(:unavailable, "the freeze could not be stored: #{reason}")}
end

defmodule Ket.Ops.Analytics.Freeze do
  @moduledoc "Op `analytics.freeze` (11 §10.5): holds every analytics write of the install."
  alias Ket.Analytics.Freeze, as: AnalyticsFreeze
  alias Ket.Ops.Admin.Input
  alias Ket.Ops.Analytics.FreezeOutput

  use Ket.Op,
    name: "analytics.freeze",
    summary: "Freeze analytics writes (before ket migrate)",
    description: """
    Holds every write to the analytics database on every node, so `ket migrate` can copy it while Ket keeps
    running: the ingest batchers stop flushing (the write-ahead log keeps accepting events and drains them after
    the freeze, into the new backend once KET_ANALYTICS_DB is switched), the queues that write analytics
    (cohorts, compliance, exports, ch_maint, rollups) pause, and other analytics writes are refused. Insights keep
    reading. It returns once this node's inserts in flight finished. The freeze is stored, so nodes that start
    later (also after a restart) are frozen too; freezing twice keeps the first. Lift it with analytics.unfreeze. Needs instance admin.
    """,
    permission: "instance:admin",
    scope: :org,
    input: Input,
    output: FreezeOutput,
    http: {:post, "/api/v1/orgs/:org_id/admin/analytics/freeze"},
    risk: :write,
    exposure: [:rest, :mcp],
    toolset: :projects,
    idempotent: true,
    examples: [
      %{
        input: %{org_id: "org_01h455vb4pex5vsknk084sn02q"},
        output: %{
          frozen: true,
          by: "member:mem_01h455vb4pex5vsknk084sn02q",
          since: "2026-11-25T10:00:00.000Z",
          queues: ["cohorts", "compliance", "exports", "ch_maint", "rollups"]
        },
        note: "freeze before a backend migration"
      }
    ]

  @impl true
  def run(actor, _input, _opts),
    do: FreezeOutput.result(AnalyticsFreeze.freeze(FreezeOutput.by(actor)), [false, true])
end

defmodule Ket.Ops.Analytics.Unfreeze do
  @moduledoc "Op `analytics.unfreeze` (11 §10.5): lifts the analytics write freeze."
  alias Ket.Analytics.Freeze, as: AnalyticsFreeze
  alias Ket.Ops.Admin.Input
  alias Ket.Ops.Analytics.FreezeOutput

  use Ket.Op,
    name: "analytics.unfreeze",
    summary: "Lift the analytics write freeze",
    description: """
    Lifts the analytics write freeze set by analytics.freeze or `ket analytics freeze`: the ingest batchers drain
    what the write-ahead log held, the paused queues resume and analytics writes are accepted again, on every
    node. Unfreezing an install that is not frozen is a no-op. After `ket migrate` to another backend, switch
    KET_ANALYTICS_DB, restart (the node comes up still frozen), then unfreeze, so the held events go to the new
    backend. Needs instance admin.
    """,
    permission: "instance:admin",
    scope: :org,
    input: Input,
    output: FreezeOutput,
    http: {:post, "/api/v1/orgs/:org_id/admin/analytics/unfreeze"},
    risk: :write,
    exposure: [:rest, :mcp],
    toolset: :projects,
    idempotent: true,
    examples: [
      %{
        input: %{org_id: "org_01h455vb4pex5vsknk084sn02q"},
        output: %{
          frozen: false,
          by: nil,
          since: nil,
          queues: ["cohorts", "compliance", "exports", "ch_maint", "rollups"]
        },
        note: "resume writes after an aborted migration"
      }
    ]

  @impl true
  def run(actor, _input, _opts),
    do: FreezeOutput.result(AnalyticsFreeze.unfreeze(FreezeOutput.by(actor)), [true, false])
end

defmodule Ket.Ops.Analytics.FreezeStatus do
  @moduledoc "Op `analytics.freeze_status` (11 §10.5): whether analytics writes are frozen."
  alias Ket.Analytics.Freeze, as: AnalyticsFreeze
  alias Ket.Ops.Admin.Input
  alias Ket.Ops.Analytics.FreezeOutput

  use Ket.Op,
    name: "analytics.freeze_status",
    summary: "Whether analytics writes are frozen",
    description: """
    Whether the analytics write freeze holds on the node answering, who set it and since when, and the job
    queues it pauses. Every node follows the same stored freeze. Needs instance admin.
    """,
    permission: "instance:admin",
    scope: :org,
    input: Input,
    output: FreezeOutput,
    http: {:get, "/api/v1/orgs/:org_id/admin/analytics/freeze"},
    risk: :read,
    exposure: [:rest, :mcp],
    toolset: :projects,
    examples: [
      %{
        input: %{org_id: "org_01h455vb4pex5vsknk084sn02q"},
        output: %{
          frozen: true,
          by: "cli",
          since: "2026-11-25T10:00:00.000Z",
          queues: ["cohorts", "compliance", "exports", "ch_maint", "rollups"]
        },
        note: "frozen from the command line"
      }
    ]

  @impl true
  def run(_actor, _input, _opts), do: {:ok, FreezeOutput.render(AnalyticsFreeze.status())}
end
