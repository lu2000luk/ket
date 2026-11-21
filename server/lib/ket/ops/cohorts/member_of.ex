defmodule Ket.Ops.Cohorts.MemberOf do
  @moduledoc "Op `cohorts.member_of` (02 §17.2 `Ket.Cohorts.member_of/2`): the cohorts one user is in."

  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "CohortsMemberOfInput",
      type: :object,
      properties: %{
        env_id: %Schema{type: :string, description: "Environment id (`env_...`)"},
        user_id: %Schema{type: :string, description: "`usr_` id"}
      },
      required: [:env_id, :user_id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "CohortsMemberOfOutput",
      type: :object,
      properties: %{cohorts: %Schema{type: :array, items: %Schema{type: :string}}}
    })
  end

  use Ket.Op,
    name: "cohorts.member_of",
    summary: "List the cohorts a user is in",
    description: """
    Returns the `coh_` ids of the cohorts the user (usr_ id; a merged id resolves to its canonical user) belongs to
    in this environment, as of each cohort's latest materialization (up to one refresh, 15 minutes, behind).
    """,
    permission: "cohorts:read",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/environments/:env_id/users/:user_id/cohorts"},
    risk: :read,
    toolset: :cohorts,
    examples: [
      %{
        input: %{
          env_id: "env_01h455vb4pex5vsknk084sn02q",
          user_id: "usr_01h455vb4pex5vsknk084sn02q"
        },
        output: %{cohorts: ["coh_01h455vb4pex5vsknk084sn02q"]},
        note: "cohorts of one user"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    case Regex.match?(~r/\Ausr_[0-9a-z]{26}\z/, input.user_id) do
      true ->
        {:ok,
         %{
           cohorts:
             Ket.Cohorts.member_of(opts[:target].env_id, input.user_id,
               conn: opts[:conn],
               cache: opts[:cache] != false
             )
         }}

      false ->
        {:error, Ket.Error.new(:invalid_input, "user_id must be a usr_ id")}
    end
  end
end
