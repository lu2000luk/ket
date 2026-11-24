defmodule Ket.Ops.Surveys.Delete do
  @moduledoc "Op `surveys.delete` (06 §3.5, §7): delete a survey and its environment states."

  alias Ket.Feedback.Surveys
  alias Ket.Ops.Surveys.{Item, Ref}

  use Ket.Op,
    name: "surveys.delete",
    summary: "Delete a survey",
    description: """
    Deletes a survey definition and its state in every environment. Stored responses (feedback rows with source
    survey) stay, with their survey_id and answers. To stop a survey but keep it, use surveys.update archived or
    surveys.set_state status paused/completed.
    """,
    permission: "surveys:write",
    scope: :project,
    input: Ref,
    output: Item,
    http: {:delete, "/api/v1/projects/:project_id/surveys/:id"},
    risk: :destructive,
    confirm: :destructive,
    toolset: :feedback,
    undo: :irreversible,
    examples: [
      %{
        input: %{project_id: "prj_01h455vb4pex5vsknk084sn02q", id: "nps-q4"},
        output: Item.example(),
        note: "the deleted survey"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, s} <- Surveys.delete(opts[:target].project_id, input.id),
         do: {:ok, Surveys.render(s), %{id: [s.id, nil]}}
  end
end
