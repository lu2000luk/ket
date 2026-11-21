defmodule Ket.Ops.Revenue.Query do
  @moduledoc "Op `revenue.query` (01 §1 revenue analytics, 02 §7.8): the revenue metrics of one environment."

  alias Ket.{Op, Tenancy}
  alias Ket.Ops.Insights.Query, as: Insights
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias OpenApiSpex.Schema

    @q Ket.Revenue.Query.schema()

    OpenApiSpex.schema(%{
      title: "RevenueQueryInput",
      type: :object,
      properties:
        Map.merge(@q.properties, %{
          env_id: %Schema{type: :string, description: "Environment id (`env_...`)"},
          refresh: %Schema{type: :boolean, description: "skip the result cache"}
        }),
      required: [:env_id | @q.required],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "RevenueQueryOutput",
      type: :object,
      properties: %{
        metric: %Schema{type: :string},
        interval: %Schema{type: :string},
        timezone: %Schema{type: :string},
        breakdown: %Schema{type: :string, nullable: true},
        series: %Schema{type: :array, items: %Schema{type: :object}},
        cohorts: %Schema{type: :array, items: %Schema{type: :object}},
        meta: %Schema{type: :object}
      },
      required: [:metric, :meta]
    })
  end

  use Ket.Op,
    name: "revenue.query",
    summary: "Revenue metrics",
    description: """
    Subscription and revenue metrics from the connected Stripe, App Store and Play sources, in the reporting
    currency (micros). `metric`: `mrr` (MRR, ARR, subscriptions, trials, paying customers and the movements new,
    expansion, contraction, churned, reactivation, churn rates, ARPA, quick ratio per bucket), `revenue` (gross,
    refunds, chargebacks, net, payers, ARPPU, ARPU), `trial_conversion`, `ltv` (cohorts by first payment or signup,
    cumulative revenue per customer, plus an ARPA / churn estimate), `cohort_revenue` (per Ket cohort,
    `cohort_ids`), `dashboard` (mrr + revenue + trial_conversion). `date_range` and `interval` as insights;
    `breakdown` by product, plan, interval, country, platform, provider, currency or source_id; `where` keeps listed
    values; `filters` take user properties and cohorts.
    """,
    permission: "insights:read",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:post, "/api/v1/environments/:env_id/revenue/query"},
    risk: :read,
    toolset: :revenue,
    examples: [
      %{
        input: %{
          env_id: "env_01h455vb4pex5vsknk084sn02q",
          metric: "mrr",
          date_range: %{from: "-12M"},
          interval: "month"
        },
        note: "MRR and its movements, monthly, last 12 months"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    target = opts[:target]
    params = Op.params(input)

    Ket.Revenue.query(
      Map.drop(params, [:env_id, :refresh]),
      Keyword.merge(Keyword.take(opts, [:conn, :canon_fn]),
        cache: if(params[:refresh], do: :refresh, else: true),
        config_version: target.env.config_version,
        env_id: target.env_id,
        timezone: Tenancy.get_project(target.project_id).timezone,
        database: Insights.database(),
        request_id: actor.request_id
      )
    )
  end
end
