defmodule Ket.Ops.AI.PresetSchemas do
  @moduledoc false
  alias Ket.AI.RequestPresets
  alias OpenApiSpex.Schema

  @ts "2026-03-01T10:00:00.000Z"
  @prj "prj_01h455vb4pex5vsknk084sn02q"
  @env "env_01h455vb4pex5vsknk084sn02q"
  @pst "pst_01h455vb4pex5vsknk084sn02q"

  def ids, do: %{project_id: @prj, env_id: @env, id: @pst}

  def project, do: %Schema{type: :string, description: "Project id (`prj_...`)"}
  def env, do: %Schema{type: :string, description: "Environment id (`env_...`)"}

  def ref,
    do: %Schema{type: :string, maxLength: 128, description: "preset id (`pst_...`) or name"}

  def label,
    do: %Schema{
      type: :string,
      pattern: "^[a-z][a-z0-9_-]{0,63}$",
      description: "an env label, e.g. production or staging"
    }

  def template_fields,
    do: %{
      model: %Schema{
        type: :string,
        maxLength: 512,
        description:
          "alias, <provider>/<model> or ket.auto, variant suffixes allowed (smart:nitro); used by model @preset/<name>"
      },
      provider: %Schema{
        type: :object,
        additionalProperties: true,
        description: "OpenRouter provider{} preferences; the request's keys win"
      },
      params: %Schema{
        type: :object,
        additionalProperties: true,
        description:
          "request fields applied when the request omits them (not model, stream, preset)"
      },
      system: %Schema{
        type: :string,
        maxLength: 32_768,
        description: "system prompt when the request has none"
      },
      plugins: %Schema{
        type: :array,
        maxItems: 20,
        items: %Schema{type: :object, additionalProperties: true, required: [:id]},
        description: "OpenRouter plugins [{id, ...}] when the request has none"
      },
      transforms: %Schema{type: :array, maxItems: 20, items: %Schema{type: :string}},
      guardrails: %Schema{
        type: :array,
        maxItems: 50,
        items: %Schema{type: :string, maxLength: 128},
        description: "guardrail ids or names; a request cannot remove them"
      },
      log_level: %Schema{type: :string, enum: RequestPresets.log_levels()}
    }

  def template,
    do: %Schema{type: :object, additionalProperties: false, properties: template_fields()}

  def label_view,
    do: %Schema{
      type: :object,
      properties: %{
        env_id: %Schema{type: :string},
        label: %Schema{type: :string},
        version: %Schema{type: :integer},
        updated_at: %Schema{type: :string, format: :"date-time"}
      }
    }

  def version_view,
    do: %Schema{
      type: :object,
      properties: %{
        version: %Schema{type: :integer},
        template: template(),
        note: %Schema{type: :string, nullable: true},
        inserted_at: %Schema{type: :string, format: :"date-time"}
      }
    }

  def view(%{preset: p, version: v, labels: ls}),
    do: %{
      id: p.id,
      project_id: p.project_id,
      name: p.name,
      description: p.description,
      version: v.version,
      latest_version: p.latest_version,
      template: v.template,
      note: v.note,
      labels: Enum.map(ls, &label_row/1),
      inserted_at: p.inserted_at,
      updated_at: p.updated_at
    }

  def label_row(l),
    do: %{env_id: l.env_id, label: l.label, version: l.version, updated_at: l.updated_at}

  def version_row(v),
    do: %{version: v.version, template: v.template, note: v.note, inserted_at: v.inserted_at}

  def template_example,
    do: %{
      model: "smart:nitro",
      params: %{temperature: 0.2},
      system: "You are a terse support agent.",
      guardrails: ["pii"],
      log_level: "metadata"
    }

  def example(extra \\ %{}),
    do:
      Map.merge(
        %{
          id: @pst,
          project_id: @prj,
          name: "support",
          description: "the support bot's request settings",
          version: 1,
          latest_version: 1,
          template: template_example(),
          note: nil,
          labels: [%{env_id: @env, label: "production", version: 1, updated_at: @ts}],
          inserted_at: @ts,
          updated_at: @ts
        },
        extra
      )

  # Op input → context attrs; `unset` lists template fields to remove
  def attrs(input) do
    unset = Map.get(input, :unset) || []

    input
    |> Ket.Op.params()
    |> Map.drop([:project_id, :env_id, :preset, :unset])
    |> Map.merge(Map.new(unset, &{&1, nil}))
  end
end

defmodule Ket.Ops.AI.RequestPreset do
  @moduledoc false
  require OpenApiSpex
  alias Ket.Ops.AI.PresetSchemas, as: S
  alias OpenApiSpex.Schema

  OpenApiSpex.schema(%{
    title: "AiPreset",
    type: :object,
    description:
      "a request preset (04 §25.1) at one version, with its env labels (label → version per environment)",
    properties: %{
      id: %Schema{type: :string},
      project_id: %Schema{type: :string},
      name: %Schema{type: :string},
      description: %Schema{type: :string, nullable: true},
      version: %Schema{type: :integer, description: "the version shown"},
      latest_version: %Schema{type: :integer},
      template: S.template(),
      note: %Schema{type: :string, nullable: true, description: "the version's change note"},
      labels: %Schema{type: :array, items: S.label_view()},
      inserted_at: %Schema{type: :string, format: :"date-time"},
      updated_at: %Schema{type: :string, format: :"date-time"}
    }
  })
end

defmodule Ket.Ops.AI.RequestPresets.List do
  @moduledoc "Op `ai_presets.list` (04 §25.1)."
  alias Ket.AI.RequestPresets
  alias Ket.Ops.AI.PresetSchemas, as: S
  alias Ket.Ops.AI.RequestPreset
  alias Ket.Ops.Page
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AiPresetsListInput",
      type: :object,
      properties: Map.merge(%{project_id: S.project()}, Page.search_input("name or description")),
      required: [:project_id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AiPresetsListOutput",
      type: :object,
      properties: %{
        presets: %Schema{type: :array, items: RequestPreset},
        next: Page.next(),
        total: Page.total()
      }
    })
  end

  use Ket.Op,
    name: "ai_presets.list",
    summary: "List AI request presets",
    description: """
    Lists the project's request presets (04 §25.1) by name, each at its latest version with every environment's
    labels. A preset is a named request template (model or alias, provider{} preferences, params, system prompt,
    plugins, transforms, guardrails, log level) used as model "@preset/<name>" or as the body field preset next
    to a model. Paged by `limit` and `after`; `q` searches name and description, `total` counts the matches.
    """,
    permission: "ai:read",
    scope: :project,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/projects/:project_id/ai/presets"},
    risk: :read,
    toolset: :ai,
    examples: [
      %{
        input: %{project_id: S.ids().project_id},
        output: %{presets: [S.example()], next: nil, total: 1},
        note: "every preset of the project"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, {rows, next, total}} <-
           RequestPresets.list(opts[:target].project_id, Page.opts(input)),
         do: {:ok, %{presets: Enum.map(rows, &S.view/1), next: next, total: total}}
  end
end

defmodule Ket.Ops.AI.RequestPresets.Get do
  @moduledoc "Op `ai_presets.get` (04 §25.1)."
  alias Ket.AI.RequestPresets
  alias Ket.Ops.AI.PresetSchemas, as: S
  alias Ket.Ops.AI.RequestPreset
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AiPresetsGetInput",
      type: :object,
      properties: %{
        project_id: S.project(),
        preset: S.ref(),
        version: %Schema{type: :integer, minimum: 1, description: "default the latest"}
      },
      required: [:project_id, :preset],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "ai_presets.get",
    summary: "Get an AI request preset",
    description:
      "Reads one request preset by id or name at a version (default the latest), with its env labels.",
    permission: "ai:read",
    scope: :project,
    input: Input,
    output: RequestPreset,
    http: {:get, "/api/v1/projects/:project_id/ai/presets/:preset"},
    risk: :read,
    toolset: :ai,
    examples: [
      %{
        input: %{project_id: S.ids().project_id, preset: "support"},
        output: S.example(),
        note: "by name"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, v} <-
           RequestPresets.get(opts[:target].project_id, input.preset, input.version),
         do: {:ok, S.view(v)}
  end
end

defmodule Ket.Ops.AI.RequestPresets.Create do
  @moduledoc "Op `ai_presets.create` (04 §25.1)."
  alias Ket.AI.RequestPresets
  alias Ket.Ops.AI.PresetSchemas, as: S
  alias Ket.Ops.AI.RequestPreset
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AiPresetsCreateInput",
      type: :object,
      properties:
        Map.merge(S.template_fields(), %{
          project_id: S.project(),
          name: %Schema{
            type: :string,
            pattern: "^[A-Za-z0-9][A-Za-z0-9_.-]{0,127}$",
            description: "used as @preset/<name>"
          },
          description: %Schema{type: :string, maxLength: 2000},
          note: %Schema{type: :string, maxLength: 2000, description: "version 1's change note"}
        }),
      required: [:project_id, :name],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "ai_presets.create",
    summary: "Create an AI request preset",
    description: """
    Creates a request preset (04 §25.1) at version 1. Template fields: model (an alias, <provider>/<model> or
    ket.auto, variant suffixes like :nitro allowed), provider (OpenRouter provider{} preferences), params (request
    fields used when the request omits them), system (system prompt when the request has none), plugins,
    transforms, guardrails (always applied: a request cannot remove them) and log_level (none, metadata, full).
    Requests use it as model "@preset/<name>[@<label>|@<version>]" or body preset "<name>" next to their own
    model; request fields override the preset. Names are unique in the project (conflict).
    """,
    permission: "ai:write",
    scope: :project,
    input: Input,
    output: RequestPreset,
    http: {:post, "/api/v1/projects/:project_id/ai/presets"},
    risk: :write,
    toolset: :ai,
    undo: {:inverse, "ai_presets.delete"},
    examples: [
      %{
        input:
          Map.merge(S.template_example(), %{
            project_id: S.ids().project_id,
            name: "support",
            description: "the support bot's request settings"
          }),
        output: S.example(%{labels: []}),
        note: "a preset with a model variant, a system prompt and a guardrail"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, v} <- RequestPresets.create(opts[:target].project_id, S.attrs(input)) do
      {:ok, S.view(v), %{name: [nil, v.preset.name], template: [nil, v.version.template]}}
    end
  end
end

defmodule Ket.Ops.AI.RequestPresets.Update do
  @moduledoc "Op `ai_presets.update` (04 §25.1)."
  alias Ket.AI.RequestPresets
  alias Ket.Ops.AI.PresetSchemas, as: S
  alias Ket.Ops.AI.RequestPreset
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AiPresetsUpdateInput",
      type: :object,
      properties:
        Map.merge(S.template_fields(), %{
          project_id: S.project(),
          preset: S.ref(),
          name: %Schema{type: :string, pattern: "^[A-Za-z0-9][A-Za-z0-9_.-]{0,127}$"},
          description: %Schema{type: :string, maxLength: 2000},
          note: %Schema{type: :string, maxLength: 2000, description: "the new version's note"},
          unset: %Schema{
            type: :array,
            items: %Schema{type: :string, enum: RequestPresets.fields()},
            description: "template fields to remove"
          }
        }),
      required: [:project_id, :preset],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "ai_presets.update",
    summary: "Update an AI request preset",
    description: """
    Changes a request preset's name or description, and its template: each given template field replaces the
    latest version's, `unset` removes fields. A changed template is stored as a new immutable version (latest);
    environment labels keep pointing at their versions until moved with ai_presets.set_label, so pinned
    environments do not change.
    """,
    permission: "ai:write",
    scope: :project,
    input: Input,
    output: RequestPreset,
    http: {:patch, "/api/v1/projects/:project_id/ai/presets/:preset"},
    risk: :write,
    toolset: :ai,
    undo: :none,
    examples: [
      %{
        input: %{project_id: S.ids().project_id, preset: "support", model: "smart:floor"},
        output:
          S.example(%{
            version: 2,
            latest_version: 2,
            template: Map.put(S.template_example(), :model, "smart:floor")
          }),
        note: "a new version with another model"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, v, changes} <-
           RequestPresets.update(opts[:target].project_id, input.preset, S.attrs(input)),
         do: {:ok, S.view(v), changes}
  end
end

defmodule Ket.Ops.AI.RequestPresets.Delete do
  @moduledoc "Op `ai_presets.delete` (04 §25.1)."
  alias Ket.AI.RequestPresets
  alias Ket.Ops.AI.PresetSchemas, as: S
  alias Ket.Ops.AI.RequestPreset

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AiPresetsDeleteInput",
      type: :object,
      properties: %{project_id: S.project(), preset: S.ref()},
      required: [:project_id, :preset],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "ai_presets.delete",
    summary: "Delete an AI request preset",
    description:
      "Deletes a request preset and its env labels; requests naming it then fail with unknown_model.",
    permission: "ai:write",
    scope: :project,
    input: Input,
    output: RequestPreset,
    http: {:delete, "/api/v1/projects/:project_id/ai/presets/:preset"},
    risk: :destructive,
    toolset: :ai,
    confirm: :destructive,
    undo: :irreversible,
    examples: [
      %{
        input: %{project_id: S.ids().project_id, preset: "support"},
        output: S.example(),
        note: "remove"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, v} <- RequestPresets.delete(opts[:target].project_id, input.preset),
         do: {:ok, S.view(v), %{name: [v.preset.name, nil]}}
  end
end

defmodule Ket.Ops.AI.RequestPresets.Versions do
  @moduledoc "Op `ai_presets.versions` (04 §25.1)."
  alias Ket.AI.RequestPresets
  alias Ket.Ops.AI.PresetSchemas, as: S
  alias Ket.Ops.Page
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AiPresetsVersionsInput",
      type: :object,
      properties: Map.merge(%{project_id: S.project(), preset: S.ref()}, Page.input()),
      required: [:project_id, :preset],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AiPresetsVersionsOutput",
      type: :object,
      properties: %{versions: %Schema{type: :array, items: S.version_view()}, next: Page.next()}
    })
  end

  use Ket.Op,
    name: "ai_presets.versions",
    summary: "List an AI request preset's versions",
    description:
      "Lists a request preset's immutable versions, newest first, with templates and notes. Paged by `limit` and `after`.",
    permission: "ai:read",
    scope: :project,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/projects/:project_id/ai/presets/:preset/versions"},
    risk: :read,
    toolset: :ai,
    examples: [
      %{
        input: %{project_id: S.ids().project_id, preset: "support"},
        output: %{
          versions: [
            %{
              version: 1,
              template: S.template_example(),
              note: nil,
              inserted_at: "2026-03-01T10:00:00.000Z"
            }
          ],
          next: nil
        },
        note: "one version"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, {rows, next}} <-
           RequestPresets.versions(
             opts[:target].project_id,
             input.preset,
             Page.opts(input)
           ),
         do: {:ok, %{versions: Enum.map(rows, &S.version_row/1), next: next}}
  end
end

defmodule Ket.Ops.AI.RequestPresets.SetLabel do
  @moduledoc "Op `ai_presets.set_label` (04 §25.1)."
  alias Ket.AI.RequestPresets
  alias Ket.Ops.AI.PresetSchemas, as: S
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AiPresetsSetLabelInput",
      type: :object,
      properties: %{
        env_id: S.env(),
        preset: S.ref(),
        label: S.label(),
        version: %Schema{type: :integer, minimum: 1}
      },
      required: [:env_id, :preset, :label, :version],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AiPresetsSetLabelOutput",
      type: :object,
      properties: %{
        preset: %Schema{type: :string},
        env_id: %Schema{type: :string},
        label: %Schema{type: :string},
        version: %Schema{type: :integer},
        previous_version: %Schema{type: :integer, nullable: true}
      }
    })
  end

  use Ket.Op,
    name: "ai_presets.set_label",
    summary: "Point an AI preset label at a version",
    description: """
    Moves (or creates) a label of a request preset in one environment to a version (04 §25.1). Requests naming
    "@preset/<name>@<label>" (or preset "<name>@<label>") in this environment use that version. Moving the label
    back to the previous version is the rollback; the audit row keeps both versions.
    """,
    permission: "ai:write",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:put, "/api/v1/environments/:env_id/ai/presets/:preset/labels/:label"},
    risk: :write,
    toolset: :ai,
    confirm: :production,
    undo: :none,
    examples: [
      %{
        input: %{env_id: S.ids().env_id, preset: "support", label: "production", version: 2},
        output: %{
          preset: "support",
          env_id: S.ids().env_id,
          label: "production",
          version: 2,
          previous_version: 1
        },
        note: "promote version 2"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    env_id = opts[:target].env_id

    with {:ok, {row, prev}} <-
           RequestPresets.set_label(env_id, input.preset, input.label, input.version) do
      {:ok,
       %{
         preset: input.preset,
         env_id: env_id,
         label: row.label,
         version: row.version,
         previous_version: prev
       }, %{label: [nil, row.label], version: [prev, row.version]}}
    end
  end
end

defmodule Ket.Ops.AI.RequestPresets.DeleteLabel do
  @moduledoc "Op `ai_presets.delete_label` (04 §25.1)."
  alias Ket.AI.RequestPresets
  alias Ket.Ops.AI.PresetSchemas, as: S
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AiPresetsDeleteLabelInput",
      type: :object,
      properties: %{env_id: S.env(), preset: S.ref(), label: S.label()},
      required: [:env_id, :preset, :label],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AiPresetsDeleteLabelOutput",
      type: :object,
      properties: %{
        preset: %Schema{type: :string},
        env_id: %Schema{type: :string},
        label: %Schema{type: :string},
        version: %Schema{type: :integer}
      }
    })
  end

  use Ket.Op,
    name: "ai_presets.delete_label",
    summary: "Remove an AI preset label",
    description:
      "Removes a label of a request preset in one environment; requests naming that label then fail with unknown_model.",
    permission: "ai:write",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:delete, "/api/v1/environments/:env_id/ai/presets/:preset/labels/:label"},
    risk: :destructive,
    toolset: :ai,
    confirm: :production,
    undo: :none,
    examples: [
      %{
        input: %{env_id: S.ids().env_id, preset: "support", label: "staging"},
        output: %{preset: "support", env_id: S.ids().env_id, label: "staging", version: 1},
        note: "drop a label"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    env_id = opts[:target].env_id

    with {:ok, row} <- RequestPresets.delete_label(env_id, input.preset, input.label) do
      {:ok, %{preset: input.preset, env_id: env_id, label: row.label, version: row.version},
       %{label: [row.label, nil], version: [row.version, nil]}}
    end
  end
end

defmodule Ket.Ops.AI.RequestPresets.Render do
  @moduledoc "Op `ai_presets.render` (04 §25.1): what a request becomes after its preset and variants."
  alias Ket.AI.Router
  alias Ket.AI.Snapshot
  alias Ket.AI.Variants
  alias Ket.Ops.AI.PresetSchemas, as: S
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AiPresetsRenderInput",
      type: :object,
      properties: %{
        env_id: S.env(),
        format: %Schema{
          type: :string,
          enum: ["oa_chat", "oa_resp", "an_msg"],
          description: "the ingress format of body (default oa_chat)"
        },
        body: %Schema{
          type: :object,
          additionalProperties: true,
          description: "a request body, e.g. {model: \"@preset/support\", messages: [...]}"
        }
      },
      required: [:env_id, :body],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AiPresetsRenderOutput",
      type: :object,
      properties: %{
        model: %Schema{type: :string, nullable: true, description: "the model routing resolves"},
        variant: %Schema{type: :string, nullable: true},
        preset: %Schema{
          type: :object,
          nullable: true,
          properties: %{
            id: %Schema{type: :string},
            name: %Schema{type: :string},
            version: %Schema{type: :integer},
            label: %Schema{type: :string, nullable: true}
          }
        },
        guardrails: %Schema{type: :array, items: %Schema{type: :string}},
        log_level: %Schema{type: :string, nullable: true},
        body: %Schema{type: :object, additionalProperties: true}
      }
    })
  end

  use Ket.Op,
    name: "ai_presets.render",
    summary: "Render an AI request through its preset",
    description: """
    Shows what the proxy does with a request body before routing (04 §25.1), without calling a model: the preset
    it names (model "@preset/<name>[@label]" or field preset) merged in with request fields winning, the variant
    suffixes split off the model (:nitro, :floor, :free, :online, :thinking, :extended), the guardrails that will
    run (the preset's plus the request's) and the resulting body. Unknown presets or labels are unknown_model;
    an unknown suffix is invalid_model_variant.
    """,
    permission: "ai:read",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:post, "/api/v1/environments/:env_id/ai/presets/render"},
    risk: :read,
    toolset: :ai,
    examples: [
      %{
        input: %{
          env_id: S.ids().env_id,
          body: %{model: "@preset/support", messages: [%{role: "user", content: "hi"}]}
        },
        output: %{
          model: "smart",
          variant: "nitro",
          preset: %{id: S.ids().id, name: "support", version: 1, label: nil},
          guardrails: ["pii"],
          log_level: "metadata",
          body: %{
            model: "smart",
            temperature: 0.2,
            provider: %{sort: "throughput"},
            messages: [
              %{role: "system", content: "You are a terse support agent."},
              %{role: "user", content: "hi"}
            ]
          }
        },
        note: "a preset with a :nitro model"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    env_id = opts[:target].env_id
    body = stringify(input.body)
    format = String.to_existing_atom(input.format || "oa_chat")

    req = %{
      format: format,
      op: :chat,
      model: if(is_binary(body["model"]), do: body["model"]),
      stream: body["stream"] == true,
      body: body,
      raw: "",
      est_input_tokens: 0
    }

    snap = Snapshot.get(env_id)

    with {:ok, %{req: req}, pre} <-
           Router.prelude(snap, %{env_id: env_id, req: req, auth: %{kind: :sk}}) do
      {:ok,
       %{
         model: req.model,
         variant: Variants.label(pre.variants),
         preset: pre.preset,
         guardrails: pre.guardrails,
         log_level: pre.log_mode,
         body: Map.drop(req.body, ["preset"])
       }}
    end
  end

  # the cast body may carry atom keys at the top level only when built in Elixir; JSON input is string-keyed
  defp stringify(m), do: m |> Jason.encode!() |> Jason.decode!()
end
