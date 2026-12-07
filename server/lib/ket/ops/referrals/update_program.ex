defmodule Ket.Ops.Referrals.UpdateProgram do
  @moduledoc "Op `referrals.update_program` (05 §14.1)."

  alias Ket.Growth.Referrals
  alias Ket.Ops.Referrals.Program
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "ReferralsUpdateProgramInput",
      type: :object,
      properties:
        Map.merge(Program.properties(), %{
          env_id: %Schema{type: :string, description: "Environment id (`env_...`)"},
          id: %Schema{type: :string, description: "`rfp_` id or key"}
        }),
      required: [:env_id, :id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "referrals.update_program",
    summary: "Change a referral program",
    description: """
    Changes a referral program's name, destination_url, conversion_event, rules (replaced whole) or status
    (paused: /r/<code> answers 404 and no conversions are checked; active again resumes from where the check
    stopped). The key and the users' codes never change.
    """,
    permission: "messaging:write",
    scope: :environment,
    input: Input,
    output: Program,
    http: {:patch, "/api/v1/environments/:env_id/referral-programs/:id"},
    risk: :write,
    toolset: :messaging,
    idempotent: true,
    examples: [
      %{
        input: %{env_id: "env_01h455vb4pex5vsknk084sn02q", id: "friends", status: "paused"},
        output: Program.example(%{status: "paused"}),
        note: "pause the program"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    attrs = input |> Ket.Op.params() |> Map.drop([:env_id, :id])

    with {:ok, {old, new}} <- Referrals.update(opts[:target].env_id, input.id, attrs) do
      changes = Map.new(attrs, fn {k, _} -> {k, [Map.get(old, k), Map.get(new, k)]} end)
      {:ok, Referrals.render(new), changes}
    end
  end
end
