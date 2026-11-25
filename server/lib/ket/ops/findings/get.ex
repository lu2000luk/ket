defmodule Ket.Ops.Findings.Get do
  @moduledoc "Op `findings.get` (07 §8.2): one finding with its facts."

  alias Ket.Agent.Findings
  alias Ket.Ops.Findings.Item
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "FindingsGetInput",
      type: :object,
      properties: %{
        env_id: %Schema{type: :string, description: "Environment id (`env_...`)"},
        id: %Schema{type: :string, description: "`fnd_` id"}
      },
      required: [:env_id, :id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "findings.get",
    summary: "Get an anomaly finding",
    description: """
    Returns one finding: the metric family and metric, the window, observed vs baseline, the robust z score,
    severity, the facts (6-week history, MAD, relative change, top 3 contributors) and the generated summary. Use
    it to start an investigation (the investigate_metric_change prompt takes the metric and period).
    """,
    permission: "analytics:read",
    scope: :environment,
    input: Input,
    output: Item,
    http: {:get, "/api/v1/environments/:env_id/findings/:id"},
    risk: :read,
    toolset: :insights,
    examples: [
      %{
        input: %{env_id: "env_01h455vb4pex5vsknk084sn02q", id: "fnd_01h455vb4pex5vsknk084sn02q"},
        output: Item.example(),
        note: "a checkout drop"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, f} <- Findings.get(opts[:target].env_id, input.id), do: {:ok, Findings.view(f)}
  end
end
