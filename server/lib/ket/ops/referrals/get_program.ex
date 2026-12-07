defmodule Ket.Ops.Referrals.GetProgram do
  @moduledoc "Op `referrals.get_program` (05 §14.1)."

  alias Ket.Growth.Referrals
  alias Ket.Ops.Referrals.Program
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "ReferralsGetProgramInput",
      type: :object,
      properties: %{
        env_id: %Schema{type: :string, description: "Environment id (`env_...`)"},
        id: %Schema{type: :string, description: "`rfp_` id or key"}
      },
      required: [:env_id, :id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "referrals.get_program",
    summary: "Get a referral program",
    description:
      "One referral program of this environment by `rfp_` id or key: destination, conversion event, rules " <>
        "(with defaults), status and checked_until (conversion events up to there were checked).",
    permission: "messaging:read",
    scope: :environment,
    input: Input,
    output: Program,
    http: {:get, "/api/v1/environments/:env_id/referral-programs/:id"},
    risk: :read,
    toolset: :messaging,
    examples: [
      %{
        input: %{env_id: "env_01h455vb4pex5vsknk084sn02q", id: "friends"},
        output: Program.example(),
        note: "by key"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, p} <- Referrals.get(opts[:target].env_id, input.id), do: {:ok, Referrals.render(p)}
  end
end
