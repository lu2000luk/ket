defmodule Ket.Ops.Cohorts.CreateFromInsight do
  @moduledoc "Op `cohorts.create_from_insight` (02 §10.6, added): \"save as cohort\" from an insight result."

  alias Ket.Ops.Cohorts.Cohort
  alias Ket.Ops.Insights.Query
  alias Ket.Tenancy
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "CohortsCreateFromInsightInput",
      type: :object,
      properties: %{
        env_id: %Schema{
          type: :string,
          description: "Environment id (`env_...`) the insight ran in"
        },
        name: %Schema{type: :string, minLength: 1, maxLength: 200},
        description: %Schema{type: :string, maxLength: 1000},
        query: %Schema{type: :object, description: "the insight AST (as insights.query takes it)"},
        select: %Schema{
          type: :object,
          description:
            "trends {series, bucket (ts), breakdown}; funnel {step (1-based), dropoff, breakdown}; retention {cohort (ts), period}"
        }
      },
      required: [:env_id, :name, :query, :select],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "cohorts.create_from_insight",
    summary: "Save an insight's users as a cohort",
    description: """
    Creates a static cohort of the users behind one number of an insight run in this environment: a trends point
    (`select` {series: index, bucket: the point's ts, breakdown: value}; no bucket = the whole range; wau/mau = the
    trailing window), a funnel step ({step: 1-based, dropoff: true for those who reached the step before but not
    this one, breakdown}) or a retention cell ({cohort: the row's ts, period}). The insight's clock is frozen now,
    so a relative range keeps its meaning. Members are materialized in the background, in this environment only.
    Insights aggregated by group are refused.
    """,
    permission: "cohorts:write",
    scope: :environment,
    input: Input,
    output: Cohort,
    http: {:post, "/api/v1/environments/:env_id/cohorts/from_insight"},
    risk: :write,
    toolset: :cohorts,
    undo: {:inverse, "cohorts.delete"},
    examples: [
      %{
        input: %{
          env_id: "env_01h455vb4pex5vsknk084sn02q",
          name: "Dropped at checkout",
          query: %{
            kind: "funnel",
            date_range: %{from: "-30d"},
            series: [%{event: "cart_viewed"}, %{event: "checkout"}]
          },
          select: %{step: 2, dropoff: true}
        },
        output: %{
          id: "coh_01h455vb4pex5vsknk084sn02r",
          project_id: "prj_01h455vb4pex5vsknk084sn02q",
          name: "Dropped at checkout",
          description: nil,
          kind: "static",
          definition: %{id_type: "app_user_id", ids: ["u-1", "u-2"]},
          created_at: "2026-03-01T10:00:00.000Z",
          updated_at: "2026-03-01T10:00:00.000Z"
        },
        note: "users who viewed the cart but did not check out"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    t = opts[:target]
    params = Ket.Op.params(input)

    ctx_opts = [
      database: Query.database(),
      timezone: Tenancy.get_project(t.project_id).timezone,
      group_types: Ket.Groups.type_indexes(t.project_id)
    ]

    with {:ok, c} <-
           Ket.Cohorts.create_from_insight(t.project_id, t.env_id, params, ctx_opts) do
      {:ok, Cohort.render(c), %{name: [nil, c.name], kind: [nil, c.kind]}}
    end
  end
end
