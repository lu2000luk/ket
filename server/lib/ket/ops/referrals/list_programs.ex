defmodule Ket.Ops.Referrals.ListPrograms do
  @moduledoc "Op `referrals.list_programs` (05 §14.1)."

  alias Ket.Growth.Referrals
  alias Ket.Ops.Page
  alias Ket.Ops.Referrals.Program
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "ReferralsListProgramsInput",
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
      title: "ReferralsListProgramsOutput",
      type: :object,
      properties: %{programs: %Schema{type: :array, items: Program}, next: Page.next()}
    })
  end

  use Ket.Op,
    name: "referrals.list_programs",
    summary: "List referral programs",
    description:
      "Lists this environment's referral programs, newest first (default 50, at most 200; pass `next` as " <>
        "`after`). Counts per program are referrals.stats.",
    permission: "messaging:read",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/environments/:env_id/referral-programs"},
    risk: :read,
    toolset: :messaging,
    examples: [
      %{
        input: %{env_id: "env_01h455vb4pex5vsknk084sn02q"},
        output: %{programs: [Program.example()], next: nil},
        note: "one program"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    filters = Map.take(Ket.Op.params(input), [:limit, :after])

    with {:ok, {rows, next}} <- Referrals.list(opts[:target].env_id, filters),
         do: {:ok, %{programs: Enum.map(rows, &Referrals.render/1), next: next}}
  end
end
