defmodule Ket.Ops.AI.AbortBehavior do
  @moduledoc false
  alias OpenApiSpex.Schema

  @doc ~S|`"cancel"`, `"drain"` or `{"when": "<KEX>"}` (04 §3.6).|
  def schema(extra \\ []) do
    struct!(
      %Schema{
        oneOf: [
          %Schema{type: :string, enum: ["cancel", "drain"]},
          %Schema{
            type: :object,
            properties: %{when: %Schema{type: :string, minLength: 1, maxLength: 4096}},
            required: [:when],
            additionalProperties: false
          }
        ],
        description:
          "cancel (default) | drain | {when: KEX}: a KEX boolean evaluated at abort time, true → drain (04 §3.6)"
      },
      extra
    )
  end
end

defmodule Ket.Ops.AI.DirectModel do
  @moduledoc false
  require OpenApiSpex
  alias Ket.AI.AbortPolicy
  alias Ket.Ops.AI.AbortBehavior
  alias OpenApiSpex.Schema

  OpenApiSpex.schema(%{
    title: "AiDirectModel",
    type: :object,
    description:
      "the direct access choice for `<provider slug>/<upstream_model>` in one environment (OD-57)",
    properties: %{
      env_id: %Schema{type: :string},
      provider_id: %Schema{type: :string},
      upstream_model: %Schema{type: :string},
      enabled: %Schema{type: :boolean, description: "whether direct access is on"},
      explicit: %Schema{
        type: :boolean,
        description: "false: no per-model choice, the model follows the project/env default"
      },
      on_client_abort: AbortBehavior.schema(nullable: true),
      updated_at: %Schema{type: :string, format: :"date-time", nullable: true}
    }
  })

  @doc false
  def view(d),
    do: %{
      env_id: d.env_id,
      provider_id: d.provider_id,
      upstream_model: d.upstream_model,
      enabled: d.enabled,
      explicit: true,
      on_client_abort: AbortPolicy.view(d.on_client_abort),
      updated_at: d.updated_at
    }

  @doc false
  def example(extra \\ %{}),
    do:
      Map.merge(
        %{
          env_id: "env_01h455vb4pex5vsknk084sn02q",
          provider_id: "prv_01h455vb4pex5vsknk084sn02q",
          upstream_model: "anthropic/claude-sonnet-5-5",
          enabled: true,
          explicit: true,
          on_client_abort: "cancel",
          updated_at: "2026-03-01T10:00:00.000Z"
        },
        extra
      )
end

defmodule Ket.Ops.AI.DirectModels.List do
  @moduledoc "Op `ai_direct_models.list` (OD-57, 04 §2.2)."
  alias Ket.AI.Providers
  alias Ket.Ops.AI.DirectModel
  alias Ket.Ops.Page
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AiDirectModelsListInput",
      type: :object,
      properties:
        Map.merge(
          %{
            env_id: %Schema{type: :string, description: "Environment id (`env_...`)"},
            provider_id: %Schema{
              type: :string,
              description: "only this provider's models (`prv_...`)"
            }
          },
          Page.input()
        ),
      required: [:env_id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AiDirectModelsListOutput",
      type: :object,
      properties: %{models: %Schema{type: :array, items: DirectModel}, next: Page.next()}
    })
  end

  use Ket.Op,
    name: "ai_direct_models.list",
    summary: "List AI models with direct access",
    description: """
    Lists the explicit per-model direct access choices of this environment (OD-57): `<provider slug>/<upstream_model>`
    names set on (enabled) or off, with their client-abort behaviour. Models without a choice follow the default of
    ai_direct_models.get_default (ai_catalog.list shows the effective state). Paged by provider then model, `limit`
    (default 50) and `after`; `provider_id` narrows to one provider.
    """,
    permission: "ai:read",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/environments/:env_id/ai/direct-models"},
    risk: :read,
    toolset: :ai,
    examples: [
      %{
        input: %{env_id: "env_01h455vb4pex5vsknk084sn02q"},
        output: %{models: [DirectModel.example()], next: nil},
        note: "every direct model of the environment"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, {rows, next}} <-
           Providers.list_direct(opts[:target].env_id, input.provider_id, Page.opts(input)),
         do: {:ok, %{models: Enum.map(rows, &DirectModel.view/1), next: next}}
  end
end

defmodule Ket.Ops.AI.DirectModels.Set do
  @moduledoc "Op `ai_direct_models.set` (OD-57, 04 §2.2, §3.6)."
  alias Ket.AI.AbortPolicy
  alias Ket.AI.Providers
  alias Ket.AI.Snapshot
  alias Ket.Ops.AI.AbortBehavior
  alias Ket.Ops.AI.DirectModel
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AiDirectModelsSetInput",
      type: :object,
      properties: %{
        env_id: %Schema{type: :string, description: "Environment id (`env_...`)"},
        provider_id: %Schema{
          type: :string,
          description: "a provider of the environment's effective set (`prv_...`)"
        },
        upstream_model: %Schema{
          type: :string,
          minLength: 1,
          maxLength: 256,
          description: "the provider's model id"
        },
        enabled: %Schema{
          type: :boolean,
          nullable: true,
          description: "true on, false off (even with the default on), null resets to the default"
        },
        on_client_abort: AbortBehavior.schema()
      },
      required: [:env_id, :provider_id, :upstream_model, :enabled],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "ai_direct_models.set",
    summary: "Turn direct access to an AI model on, off or back to the default",
    description: """
    Sets direct access to `<provider slug>/<upstream_model>` in this environment (OD-57): true on, false off, null
    removes the choice so the model follows the default (ai_direct_models.set_default, off unless set). While on, a
    request naming that model goes straight to the provider instead of through an alias. The provider
    must be usable in the environment (a project provider serving it, or an org provider the project has not
    disabled or overridden). on_client_abort sets what happens when the app's client disconnects mid-stream: cancel
    (default, upstream closed, usage estimated), drain (read to the end, exact usage), or {when: "<KEX>"} evaluated
    at abort time, true → drain. Variables: request.model/format/stream/est_input_tokens/messages_length/has_tools,
    request.properties.<k>, client, key.id/kind, provider.slug/api_type, upstream_model, stream.elapsed_ms,
    stream.output_tokens_est (04 §3.6). Left out, the stored value is kept.
    """,
    permission: "ai:admin",
    scope: :environment,
    input: Input,
    output: DirectModel,
    http: {:put, "/api/v1/environments/:env_id/ai/direct-models"},
    risk: :write,
    toolset: :ai,
    confirm: :production,
    undo: :none,
    examples: [
      %{
        input: %{
          env_id: "env_01h455vb4pex5vsknk084sn02q",
          provider_id: "prv_01h455vb4pex5vsknk084sn02q",
          upstream_model: "anthropic/claude-sonnet-5-5",
          enabled: true
        },
        output: DirectModel.example(),
        note: "allow one model directly"
      },
      %{
        input: %{
          env_id: "env_01h455vb4pex5vsknk084sn02q",
          provider_id: "prv_01h455vb4pex5vsknk084sn02q",
          upstream_model: "anthropic/claude-sonnet-5-5",
          enabled: true,
          on_client_abort: %{
            when: "stream.output_tokens_est > 2000 || request.properties.resumable == \"1\""
          }
        },
        output:
          DirectModel.example(%{
            on_client_abort: %{
              when: "stream.output_tokens_est > 2000 || request.properties.resumable == \"1\""
            }
          }),
        note: "drain long or resumable generations, cancel the rest"
      },
      %{
        input: %{
          env_id: "env_01h455vb4pex5vsknk084sn02q",
          provider_id: "prv_01h455vb4pex5vsknk084sn02q",
          upstream_model: "anthropic/claude-sonnet-5-5",
          enabled: nil
        },
        output:
          DirectModel.example(%{
            enabled: false,
            explicit: false,
            on_client_abort: nil,
            updated_at: nil
          }),
        note: "reset to the default (here off)"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, abort} <- abort(input.on_client_abort),
         {:ok, {row, prev}} <-
           Providers.set_direct(
             opts[:target].env_id,
             input.provider_id,
             input.upstream_model,
             input.enabled,
             abort
           ) do
      view = if row, do: DirectModel.view(row), else: default_view(input)

      {:ok, view,
       %{
         model: [nil, "#{input.provider_id}/#{input.upstream_model}"],
         enabled: [prev && prev.enabled, input.enabled],
         on_client_abort: [
           prev && AbortPolicy.view(prev.on_client_abort),
           view.on_client_abort
         ]
       }}
    end
  end

  defp abort(nil), do: {:ok, nil}
  defp abort(v), do: AbortPolicy.parse(v)

  # no explicit choice: the default decides (on only for catalog models)
  defp default_view(input) do
    p = Enum.find(Map.values(Snapshot.get(input.env_id).providers), &(&1.id == input.provider_id))
    on? = p != nil and Providers.default_direct?(input.env_id, p, input.upstream_model)

    Map.merge(Map.take(input, [:env_id, :provider_id, :upstream_model]), %{
      enabled: on?,
      explicit: false,
      on_client_abort: if(on?, do: "cancel"),
      updated_at: nil
    })
  end
end

defmodule Ket.Ops.AI.DirectDefault do
  @moduledoc false
  require OpenApiSpex
  alias Ket.AI.Settings
  alias Ket.Error
  alias OpenApiSpex.Schema

  OpenApiSpex.schema(%{
    title: "AiDirectDefault",
    type: :object,
    description:
      "\"new catalog models allow direct access\" at project and environment scope (OD-57)",
    properties: %{
      project_id: %Schema{type: :string},
      env_id: %Schema{type: :string, nullable: true},
      project: %Schema{type: :boolean, description: "the project's value (default false)"},
      env: %Schema{
        type: :boolean,
        nullable: true,
        description: "the environment's override; null inherits the project's"
      },
      effective: %Schema{type: :boolean, description: "env ?? project"}
    }
  })

  @doc false
  def view(project, env) do
    p = Settings.direct_default_at(project.settings) || false
    e = env && Settings.direct_default_at(env.settings)

    %{
      project_id: project.id,
      env_id: env && env.id,
      project: p,
      env: e,
      effective: if(e == nil, do: p, else: e)
    }
  end

  @doc false
  def example(extra \\ %{}),
    do:
      Map.merge(
        %{
          project_id: "prj_01h455vb4pex5vsknk084sn02q",
          env_id: "env_01h455vb4pex5vsknk084sn02q",
          project: true,
          env: nil,
          effective: true
        },
        extra
      )

  @doc false
  def scope(target, nil), do: {:ok, Ket.Tenancy.get_project(target.project_id), nil}

  def scope(target, env_id) do
    case Ket.Tenancy.get_environment(env_id) do
      %{project_id: pid} = env when pid == target.project_id ->
        {:ok, Ket.Tenancy.get_project(pid), env}

      _ ->
        {:error, Error.new(:not_found, "no such environment in this project")}
    end
  end

  @doc false
  def input_props,
    do: %{
      project_id: %Schema{type: :string, description: "Project id (`prj_...`)"},
      env_id: %Schema{
        type: :string,
        description: "Environment id (`env_...`) of the project: its override"
      }
    }
end

defmodule Ket.Ops.AI.DirectModels.GetDefault do
  @moduledoc "Op `ai_direct_models.get_default` (OD-57, 04 §2.2)."
  alias Ket.Ops.AI.DirectDefault

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AiDirectModelsGetDefaultInput",
      type: :object,
      properties: DirectDefault.input_props(),
      required: [:project_id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "ai_direct_models.get_default",
    summary: "Read the direct access default for new catalog models",
    description: """
    Reads "new catalog models allow direct access" (OD-57): the project's value (default false) and, with env_id,
    that environment's override (null inherits) and the effective value. While effective, every catalog model
    without an explicit per-model choice (ai_direct_models.set) can be requested directly as
    `<provider slug>/<upstream_model>`; an explicit off still blocks. vk keys also need allow_raw_models.
    """,
    permission: "ai:read",
    scope: :project,
    input: Input,
    output: DirectDefault,
    http: {:get, "/api/v1/projects/:project_id/ai/direct-models/default"},
    risk: :read,
    toolset: :ai,
    examples: [
      %{
        input: %{
          project_id: "prj_01h455vb4pex5vsknk084sn02q",
          env_id: "env_01h455vb4pex5vsknk084sn02q"
        },
        output: DirectDefault.example(),
        note: "on for the project, inherited by the environment"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, project, env} <- DirectDefault.scope(opts[:target], input.env_id),
         do: {:ok, DirectDefault.view(project, env)}
  end
end

defmodule Ket.Ops.AI.DirectModels.SetDefault do
  @moduledoc "Op `ai_direct_models.set_default` (OD-57, 04 §2.2)."
  alias Ket.AI.Settings
  alias Ket.Ops.AI.DirectDefault
  alias Ket.Tenancy
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AiDirectModelsSetDefaultInput",
      type: :object,
      properties:
        Map.put(DirectDefault.input_props(), :enabled, %Schema{
          type: :boolean,
          nullable: true,
          description:
            "true or false; null clears the value at this scope (env inherits, project off)"
        }),
      required: [:project_id, :enabled],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "ai_direct_models.set_default",
    summary: "Set the direct access default for new catalog models",
    description: """
    Sets "new catalog models allow direct access" (OD-57) for the project or, with env_id, an environment override;
    null clears it at that scope (an env then inherits the project's, the project falls back to off). While on,
    every catalog model without an explicit per-model choice can be requested directly as
    `<provider slug>/<upstream_model>`; an explicit off (ai_direct_models.set enabled false) still blocks, an
    explicit on stays on, and enabled null there resets a model to this default. vk keys also need
    allow_raw_models. Proxy nodes apply the change within seconds.
    """,
    permission: "ai:admin",
    scope: :project,
    input: Input,
    output: DirectDefault,
    http: {:put, "/api/v1/projects/:project_id/ai/direct-models/default"},
    risk: :write,
    toolset: :ai,
    idempotent: true,
    examples: [
      %{
        input: %{project_id: "prj_01h455vb4pex5vsknk084sn02q", enabled: true},
        output: DirectDefault.example(%{env_id: nil}),
        note: "allow every catalog model directly in the project"
      },
      %{
        input: %{
          project_id: "prj_01h455vb4pex5vsknk084sn02q",
          env_id: "env_01h455vb4pex5vsknk084sn02q",
          enabled: false
        },
        output: DirectDefault.example(%{env: false, effective: false}),
        note: "but not in this environment"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, project, env} <- DirectDefault.scope(opts[:target], input.env_id),
         {:ok, project, env, old} <- put(project, env, input.enabled) do
      {:ok, DirectDefault.view(project, env), %{direct_access_default: [old, input.enabled]}}
    end
  end

  # re-read under lock: `settings` is rewritten whole, a stale copy would revert a concurrent change
  defp put(project, nil, v) do
    project = Tenancy.lock_project(project)
    old = Settings.direct_default_at(project.settings)

    with {:ok, project} <-
           Tenancy.update_project(project, %{
             settings: Settings.put_direct_default(project.settings, v)
           }) do
      Enum.each(Tenancy.list_environments(project.id), &Settings.changed(&1.id))
      {:ok, project, nil, old}
    end
  end

  defp put(project, env, v) do
    env = Tenancy.lock_environment(env)
    old = Settings.direct_default_at(env.settings)

    with {:ok, env} <-
           Tenancy.update_environment(env, %{
             settings: Settings.put_direct_default(env.settings, v)
           }) do
      Settings.changed(env.id)
      {:ok, project, env, old}
    end
  end
end
