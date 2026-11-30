defmodule Ket.Ops.FeedbackSettings.Update do
  @moduledoc "Op `feedback_settings.update` (06 §3.6): change feedback settings at project or environment scope."

  alias Ket.Feedback.Settings, as: Stored
  alias Ket.Ops.FeedbackSettings.{Get, Settings}
  alias OpenApiSpex.Schema

  @thumbs [
    %{"value" => "bad", "label" => "Bad", "icon" => "😞", "score" => 0.0},
    %{"value" => "good", "label" => "Good", "icon" => "🙂", "score" => 1.0}
  ]
  @nullable [
    :sentiment_options,
    :kinds,
    :email_field,
    :screenshots,
    :consent_text,
    :ai_triage,
    :ai_triage_daily_cap,
    :cluster_threshold,
    :survey_cooldown_days,
    :look
  ]

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "FeedbackSettingsUpdateInput",
      type: :object,
      properties:
        Map.merge(Settings.fields(), %{
          project_id: %Schema{type: :string, description: "Project id (`prj_...`)"},
          env_id: %Schema{
            type: :string,
            description: "Environment id (`env_...`) of the project: write the env override"
          }
        }),
      required: [:project_id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "feedback_settings.update",
    summary: "Change feedback settings",
    description: """
    Sets feedback settings for a project (the default) or, with env_id, an environment override; omitted keys are
    kept, null clears a key at this scope (the env then falls back to the project, the project to the built-in).
    sentiment_options: 2..10 options {value ^[a-z][a-z0-9_]{0,31}$ unique, label 1..40 chars, icon <= 16 chars,
    score 0..1 unique}, list order = display order; an env list replaces the project's whole. Stored feedback keeps
    its value, label and score; a removed value is still accepted from widgets for 24 h. Also kinds (1..20 keys),
    email_field, screenshots, consent_text (<= 500 chars), ai_triage (sends feedback text to your AI provider
    through the feedback_triage and embeddings model aliases), ai_triage_daily_cap, cluster_threshold,
    survey_cooldown_days and look (the widgets' look: scheme, accent/background/contrast, radius, font, z,
    branding, vars, trigger, strings by locale; served to the SDK, code options win).
    """,
    permission: "feedback:write",
    scope: :project,
    input: Input,
    output: Settings,
    http: {:patch, "/api/v1/projects/:project_id/feedback-settings"},
    risk: :write,
    toolset: :feedback,
    idempotent: true,
    examples: [
      %{
        input: %{
          project_id: "prj_01h455vb4pex5vsknk084sn02q",
          sentiment_options: @thumbs
        },
        output:
          Settings.example(%{
            stored: %{sentiment_options: @thumbs},
            effective: Map.put(Settings.example().effective, :sentiment_options, @thumbs),
            source: "project"
          }),
        note: "a two-option thumbs set for the project"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    patch =
      input
      |> Ket.Op.params()
      |> Map.drop([:project_id, :env_id])
      |> Map.merge(Ket.Op.nulls(opts, @nullable))
      |> Map.new(fn {k, v} -> {k, plain(v)} end)

    with {:ok, project, env} <- Get.scope(opts[:target], input.env_id),
         {:ok, {old, new}} <- Stored.update(project, env, patch) do
      {project, env} = reload(project, env)

      changes =
        for k <- Map.keys(patch), into: %{}, do: {k, [old[to_string(k)], new[to_string(k)]]}

      {:ok, Settings.view(project, env), %{feedback_settings: changes}}
    end
  end

  # cast nested objects are structs or atom-keyed maps: back to plain JSON values
  defp plain(v) when is_list(v), do: Enum.map(v, &plain/1)
  defp plain(%_{} = s), do: s |> Map.from_struct() |> plain()
  defp plain(%{} = m), do: Map.new(m, fn {k, v} -> {to_string(k), plain(v)} end)
  defp plain(v), do: v

  defp reload(project, nil), do: {Ket.Tenancy.get_project(project.id), nil}
  defp reload(project, env), do: {project, Ket.Tenancy.get_environment(env.id)}
end
