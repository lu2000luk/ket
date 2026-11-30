defmodule Ket.Ops.FeedbackSettings.Get do
  @moduledoc "Op `feedback_settings.get` (06 §3.6): feedback settings at project or environment scope."

  alias Ket.Ops.FeedbackSettings.Settings
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "FeedbackSettingsGetInput",
      type: :object,
      properties: %{
        project_id: %Schema{type: :string, description: "Project id (`prj_...`)"},
        env_id: %Schema{
          type: :string,
          description: "Environment id (`env_...`) of the project: the env override scope"
        }
      },
      required: [:project_id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "feedback_settings.get",
    summary: "Read feedback settings",
    description: """
    Reads the feedback settings of a project (the project default) or, with env_id, of one of its environments
    (the override): `stored` is what that scope sets, `effective` the resolved values (env override ?? project
    default ?? built-in) that the widget config and the edge use, `source` where the effective sentiment options
    come from (env, project or builtin). Keys: sentiment_options (the configurable sentiment/rating choices
    {value, label, icon, score 0..1}), kinds, email_field, screenshots, consent_text, ai_triage, look (the
    widgets' look from the widget studio).
    """,
    permission: "feedback:read",
    scope: :project,
    input: Input,
    output: Settings,
    http: {:get, "/api/v1/projects/:project_id/feedback-settings"},
    risk: :read,
    toolset: :feedback,
    examples: [
      %{
        input: %{project_id: "prj_01h455vb4pex5vsknk084sn02q"},
        output: Settings.example(),
        note: "a new project: the built-in set"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, project, env} <- scope(opts[:target], input.env_id),
         do: {:ok, Settings.view(project, env)}
  end

  @doc false
  def scope(target, env_id) do
    project = Ket.Tenancy.get_project(target.project_id)

    case env_id do
      nil ->
        {:ok, project, nil}

      id ->
        case Ket.Tenancy.get_environment(id) do
          %{project_id: pid} = env when pid == project.id -> {:ok, project, env}
          _ -> {:error, Ket.Error.new(:not_found, "no such environment in this project")}
        end
    end
  end
end
