defmodule Ket.Ops.Surveys.Get do
  @moduledoc "Op `surveys.get` (06 §3.5, §7): one survey with its environment states."

  alias Ket.Feedback.Surveys
  alias Ket.Ops.Surveys.{Item, Ref, State}

  use Ket.Op,
    name: "surveys.get",
    summary: "Read one survey",
    description: """
    Reads one survey by `srv_` id or key: its questions (with any per-question sentiment_options override) and its
    state in each environment (status draft, active, paused or completed; targeting when, a KEX condition like a
    flag rule, and percentage; the starts_at / ends_at window).
    """,
    permission: "surveys:read",
    scope: :project,
    input: Ref,
    output: Item,
    http: {:get, "/api/v1/projects/:project_id/surveys/:id"},
    risk: :read,
    toolset: :feedback,
    examples: [
      %{
        input: %{project_id: "prj_01h455vb4pex5vsknk084sn02q", id: "nps-q4"},
        output: Item.example(%{states: [State.example()]}),
        note: "by key"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, s} <- Surveys.get(opts[:target].project_id, input.id),
         do: {:ok, Surveys.render(s, Surveys.states(s.id))}
  end
end
