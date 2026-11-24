defmodule Ket.Ops.RetentionPolicies.List do
  @moduledoc "Op `retention_policies.list` (06 §5.5, §7)."

  alias Ket.Compliance.Retention
  alias Ket.Ops.Page
  alias Ket.Ops.RetentionPolicies.Policy
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "RetentionPoliciesListInput",
      type: :object,
      properties:
        Map.merge(Page.input(), %{
          env_id: %Schema{type: :string, description: "Environment id (`env_...`)"}
        }),
      required: [:env_id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "RetentionPoliciesListOutput",
      type: :object,
      properties: %{
        policies: %Schema{type: :array, items: Policy},
        next: Page.next()
      }
    })
  end

  use Ket.Op,
    name: "retention_policies.list",
    summary: "List an environment's retention policies",
    description: """
    Lists how long each data kind of the environment is kept: events, crash occurrences, attachments, feedback,
    AI request metadata, script invocations, flag exposures, consent records, audit entries, data subject
    requests and the rest, with the effective days, the default, the allowed range and whether the environment
    overrides the default. user_kv and computed count days without a write and are off (null) by default.
    `limit` per page (default 50); pass `next` as `after` for the following page.
    """,
    permission: "compliance:read",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/environments/:env_id/retention-policies"},
    risk: :read,
    toolset: :compliance,
    examples: [
      %{
        input: %{env_id: "env_01h455vb4pex5vsknk084sn02q", limit: 1},
        output: %{
          policies: [
            Policy.example(%{
              data_kind: "events",
              days: 365,
              default_days: 365,
              min_days: 1,
              stores: "ClickHouse events, sessions, heatmap points, per-user event counts"
            })
          ],
          next: "WzBd"
        },
        note: "the first kind"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    policies = Retention.list(opts[:target].env)
    order = policies |> Enum.map(& &1.data_kind) |> Enum.with_index() |> Map.new()

    with {:ok, {page, next}} <-
           Ket.Repo.Page.list(policies, &order[&1.data_kind], input.limit, input.after),
         do: {:ok, %{policies: page, next: next}}
  end
end
