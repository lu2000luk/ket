defmodule Ket.Ops.Annotations.SettingsView do
  @moduledoc false
  # the annotations.settings_* output (22 §19)
  require OpenApiSpex
  alias Ket.Annotations
  alias Ket.Annotations.{Annotation, Settings}
  alias OpenApiSpex.Schema

  OpenApiSpex.schema(%{
    title: "AnnotationSettings",
    type: :object,
    properties: %{
      kinds: %Schema{
        type: :object,
        additionalProperties: true,
        description:
          "per automatic kind {enabled, envs (null: the default), applies_to (env ids its rows show in; null: " <>
            "every env), default (no override stored)}"
      },
      retention_days: %Schema{
        type: :integer,
        description: "automatic annotations are kept this long"
      }
    }
  })

  @doc false
  def view(%Settings{} = s) do
    rules = Annotations.rules(s.project_id)

    kinds =
      Map.new(Annotation.auto_kinds(), fn k ->
        {enabled, envs} = Map.fetch!(rules, k)
        stored = Map.get(s.kinds, k)

        {k,
         %{
           "enabled" => enabled,
           "envs" => stored && stored["envs"],
           "applies_to" => if(envs == :all, do: nil, else: envs),
           "default" => stored == nil
         }}
      end)

    %{kinds: kinds, retention_days: s.retention_days}
  end

  @doc false
  def example do
    entry = fn enabled, applies ->
      %{"enabled" => enabled, "envs" => nil, "applies_to" => applies, "default" => true}
    end

    prod = ["env_01h455vb4pex5vsknk084sn02q"]

    %{
      kinds: %{
        "deploy" => entry.(true, prod),
        "release" => entry.(true, nil),
        "flag" => entry.(true, prod),
        "experiment" => entry.(true, nil),
        "incident" => entry.(true, nil),
        "broadcast" => entry.(true, nil),
        "script_deploy" => entry.(true, prod),
        "ai_routing" => entry.(false, nil),
        "infra" => entry.(true, nil)
      },
      retention_days: 730
    }
  end
end

defmodule Ket.Ops.Annotations.SettingsGet do
  @moduledoc "Op `annotations.settings_get` (22 §19)."

  alias Ket.Annotations
  alias Ket.Ops.Annotations.{Common, SettingsView}

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Annotations.Common

    OpenApiSpex.schema(%{
      title: "AnnotationsSettingsGetInput",
      type: :object,
      properties: %{project_id: Common.project()},
      required: [:project_id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "annotations.settings_get",
    summary: "Get annotation settings",
    description: """
    Returns the project's automatic annotation settings: per kind (deploy, release, flag, experiment, incident,
    broadcast, script_deploy, ai_routing, infra) whether it shows and in which envs (default: production-kind envs for
    deploy, flag and script_deploy, every env for the rest; ai_routing is off by default), and how long automatic
    annotations are kept (retention_days, default 730).
    """,
    permission: "insights:read",
    scope: :project,
    input: Input,
    output: SettingsView,
    http: {:get, "/api/v1/projects/:project_id/annotation-settings"},
    risk: :read,
    toolset: :insights,
    examples: [
      %{
        input: %{project_id: Common.ids().project},
        output: SettingsView.example(),
        note: "the defaults"
      }
    ]

  @impl true
  def run(_actor, _input, opts),
    do: {:ok, SettingsView.view(Annotations.settings(opts[:target].project_id))}
end

defmodule Ket.Ops.Annotations.SettingsUpdate do
  @moduledoc "Op `annotations.settings_update` (22 §19)."

  alias Ket.Annotations
  alias Ket.Ops.Annotations.{Common, SettingsView}

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Annotations.Common
    alias OpenApiSpex.Schema

    OpenApiSpex.schema(%{
      title: "AnnotationsSettingsUpdateInput",
      type: :object,
      properties: %{
        project_id: Common.project(),
        kinds: %Schema{
          type: :object,
          additionalProperties: true,
          description:
            "merged per kind: {kind: {enabled?: boolean, envs?: [env id] | null}}; a kind set to null drops " <>
              "its override (back to the defaults)"
        },
        retention_days: %Schema{type: :integer, minimum: 30, maximum: 3650}
      },
      required: [:project_id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "annotations.settings_update",
    summary: "Change annotation settings",
    description: """
    Turns automatic annotation kinds on or off and sets the envs each shows in (kinds, merged per kind; envs null
    restores the default), and the retention of automatic annotations (retention_days, 30..3650). Turning a kind
    off hides its annotations; they stay and come back when it is turned on.
    """,
    permission: "insights:admin",
    scope: :project,
    input: Input,
    output: SettingsView,
    http: {:patch, "/api/v1/projects/:project_id/annotation-settings"},
    risk: :write,
    toolset: :insights,
    idempotent: true,
    examples: [
      %{
        input: %{project_id: Common.ids().project, kinds: %{"ai_routing" => %{"enabled" => true}}},
        output:
          put_in(
            SettingsView.example(),
            [:kinds, "ai_routing"],
            %{"enabled" => true, "envs" => nil, "applies_to" => nil, "default" => false}
          ),
        note: "show AI routing changes"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    patch = Map.take(Ket.Op.params(input), [:kinds, :retention_days])

    with {:ok, {old, new}} <- Annotations.update_settings(opts[:target].project_id, patch) do
      {:ok, SettingsView.view(new),
       %{
         annotation_settings: %{
           kinds: [old.kinds, new.kinds],
           retention_days: [old.retention_days, new.retention_days]
         }
       }}
    end
  end
end
