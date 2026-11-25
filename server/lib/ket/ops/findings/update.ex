defmodule Ket.Ops.Findings.Update do
  @moduledoc "Op `findings.update` (07 §8.2): triage a finding."

  alias Ket.Agent.Findings
  alias Ket.Ops.Findings.Item
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "FindingsUpdateInput",
      type: :object,
      properties: %{
        env_id: %Schema{type: :string, description: "Environment id (`env_...`)"},
        id: %Schema{type: :string, description: "`fnd_` id"},
        status: %Schema{type: :string, enum: ~w(open acknowledged dismissed resolved)}
      },
      required: [:env_id, :id, :status],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "findings.update",
    summary: "Triage an anomaly finding",
    description: """
    Sets a finding's status: open, acknowledged, dismissed (a false positive) or resolved. Dismissals are feedback:
    after 3 dismissals of one metric family in an environment within 14 days, that family needs a z score of 6
    instead of 5. A resolved finding reopens when the same metric fires again within 24 h; a dismissed one stays
    dismissed.
    """,
    permission: "insights:write",
    scope: :environment,
    input: Input,
    output: Item,
    http: {:patch, "/api/v1/environments/:env_id/findings/:id"},
    risk: :write,
    toolset: :insights,
    idempotent: true,
    examples: [
      %{
        input: %{
          env_id: "env_01h455vb4pex5vsknk084sn02q",
          id: "fnd_01h455vb4pex5vsknk084sn02q",
          status: "acknowledged"
        },
        output: Item.example(%{status: "acknowledged"}),
        note: "acknowledge a finding"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, {old, new}} <- Findings.update(opts[:target].env_id, input.id, input.status) do
      {:ok, Findings.view(new), %{status: [old.status, new.status]}}
    end
  end
end
