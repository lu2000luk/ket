defmodule Ket.Ops.AI.Templating do
  @moduledoc false
  require OpenApiSpex
  alias Ket.AI.Settings
  alias OpenApiSpex.Schema

  @modes ["off", "on", "reject"]

  OpenApiSpex.schema(%{
    title: "AiRequestTemplating",
    type: :object,
    description:
      "AI request templating (04 §15.1): whether %{ket:prompts:<slug>} in system text includes a basic prompt",
    properties: %{
      project_id: %Schema{type: :string},
      env_id: %Schema{type: :string, nullable: true},
      project: %Schema{
        type: :string,
        enum: @modes,
        description: "the project's mode (default off)"
      },
      env: %Schema{
        type: :string,
        enum: @modes,
        nullable: true,
        description: "the environment's override; null inherits the project's"
      },
      effective: %Schema{type: :string, enum: @modes, description: "env ?? project"}
    }
  })

  @doc false
  def modes, do: @modes

  @doc false
  def view(project, env) do
    p = Settings.templating_at(project.settings) || "off"
    e = env && Settings.templating_at(env.settings)
    %{project_id: project.id, env_id: env && env.id, project: p, env: e, effective: e || p}
  end

  @doc false
  def example(extra \\ %{}),
    do:
      Map.merge(
        %{
          project_id: "prj_01h455vb4pex5vsknk084sn02q",
          env_id: "env_01h455vb4pex5vsknk084sn02q",
          project: "on",
          env: nil,
          effective: "on"
        },
        extra
      )
end

defmodule Ket.Ops.AI.Prompts.GetTemplating do
  @moduledoc "Op `ai_prompts.get_templating` (04 §15.1)."
  alias Ket.Ops.AI.{DirectDefault, Templating}

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AiPromptsGetTemplatingInput",
      type: :object,
      properties: DirectDefault.input_props(),
      required: [:project_id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "ai_prompts.get_templating",
    summary: "Read the AI request templating setting",
    description: """
    Reads "AI request templating": the project's mode (default off) and, with env_id, that environment's override
    (null inherits) and the effective mode. on: a %{ket:prompts:<slug>[@label|@version]} placeholder in a system
    or developer message (Responses instructions, Anthropic system, Gemini systemInstruction) is replaced by that
    basic prompt's text; user messages are never expanded; %%{ket:prompts: writes it literally. off: placeholders
    are sent as written. reject: a request with one fails.
    """,
    permission: "ai:read",
    scope: :project,
    input: Input,
    output: Templating,
    http: {:get, "/api/v1/projects/:project_id/ai/templating"},
    risk: :read,
    toolset: :ai,
    examples: [
      %{
        input: %{
          project_id: "prj_01h455vb4pex5vsknk084sn02q",
          env_id: "env_01h455vb4pex5vsknk084sn02q"
        },
        output: Templating.example(),
        note: "on for the project, inherited by the environment"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, project, env} <- DirectDefault.scope(opts[:target], input.env_id),
         do: {:ok, Templating.view(project, env)}
  end
end

defmodule Ket.Ops.AI.Prompts.SetTemplating do
  @moduledoc "Op `ai_prompts.set_templating` (04 §15.1)."
  alias Ket.AI.Settings
  alias Ket.Ops.AI.{DirectDefault, Templating}
  alias Ket.Tenancy
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AiPromptsSetTemplatingInput",
      type: :object,
      properties:
        Map.put(DirectDefault.input_props(), :mode, %Schema{
          type: :string,
          enum: Templating.modes(),
          nullable: true,
          description: "off, on or reject; null clears the value at this scope"
        }),
      required: [:project_id, :mode],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "ai_prompts.set_templating",
    summary: "Set the AI request templating setting",
    description: """
    Sets "AI request templating" for the project or, with env_id, an environment override; null clears it at that
    scope (an env then inherits the project's, the project falls back to off). on expands
    %{ket:prompts:<slug>[@label|@version]} in system text with that basic prompt's text (an unknown or managed
    prompt fails the request; vk keys need ket/prompt:<slug> in their allowed models); off sends placeholders as
    written; reject fails requests that carry one. Proxy nodes apply the change within seconds.
    """,
    permission: "ai:admin",
    scope: :project,
    input: Input,
    output: Templating,
    http: {:put, "/api/v1/projects/:project_id/ai/templating"},
    risk: :write,
    toolset: :ai,
    idempotent: true,
    examples: [
      %{
        input: %{project_id: "prj_01h455vb4pex5vsknk084sn02q", mode: "on"},
        output: Templating.example(%{env_id: nil}),
        note: "expand basic prompts in every environment of the project"
      },
      %{
        input: %{
          project_id: "prj_01h455vb4pex5vsknk084sn02q",
          env_id: "env_01h455vb4pex5vsknk084sn02q",
          mode: "reject"
        },
        output: Templating.example(%{env: "reject", effective: "reject"}),
        note: "but refuse placeholders in this environment"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, project, env} <- DirectDefault.scope(opts[:target], input.env_id),
         {:ok, project, env, old} <- put(project, env, input.mode) do
      {:ok, Templating.view(project, env), %{request_templating: [old, input.mode]}}
    end
  end

  # re-read under lock: `settings` is rewritten whole, a stale copy would revert a concurrent change
  defp put(project, nil, v) do
    project = Tenancy.lock_project(project)
    old = Settings.templating_at(project.settings)

    with {:ok, project} <-
           Tenancy.update_project(project, %{
             settings: Settings.put_templating(project.settings, v)
           }) do
      Enum.each(Tenancy.list_environments(project.id), &Settings.changed(&1.id))
      {:ok, project, nil, old}
    end
  end

  defp put(project, env, v) do
    env = Tenancy.lock_environment(env)
    old = Settings.templating_at(env.settings)

    with {:ok, env} <-
           Tenancy.update_environment(env, %{settings: Settings.put_templating(env.settings, v)}) do
      Settings.changed(env.id)
      {:ok, project, env, old}
    end
  end
end
