defmodule Ket.Ops.AI.Prompt do
  @moduledoc false
  require OpenApiSpex
  alias Ket.AI.Prompts
  alias Ket.Ops.AI.Guardrail
  alias OpenApiSpex.Schema

  defmodule Label do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AiPromptLabel",
      type: :object,
      description: "a prompt label in one environment, pointing at a version",
      properties: %{
        prompt_id: %Schema{type: :string},
        env_id: %Schema{type: :string},
        label: %Schema{type: :string},
        version_id: %Schema{type: :string},
        version: %Schema{type: :integer, nullable: true},
        previous_version_id: %Schema{type: :string, nullable: true},
        updated_at: %Schema{type: :string, format: :"date-time"}
      }
    })
  end

  defmodule Version do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AiPromptVersion",
      type: :object,
      description: "an immutable prompt version (04 §15.1)",
      properties: %{
        id: %Schema{type: :string},
        prompt_id: %Schema{type: :string},
        number: %Schema{type: :integer},
        template: %Schema{type: :array, items: %Schema{type: :object, additionalProperties: true}},
        variables_schema: %Schema{type: :object, additionalProperties: true},
        model: %Schema{type: :string, nullable: true, description: "null for a basic version"},
        content: %Schema{
          type: :string,
          nullable: true,
          description: "a basic version's text (null for a managed one)"
        },
        params: %Schema{type: :object, additionalProperties: true},
        cache_breakpoints: %Schema{type: :array, items: %Schema{type: :integer}},
        created_by: %Schema{type: :string},
        inserted_at: %Schema{type: :string, format: :"date-time"},
        warnings: %Schema{type: :array, items: %Schema{type: :string}}
      }
    })
  end

  OpenApiSpex.schema(%{
    title: "AiPrompt",
    type: :object,
    description: "a prompt (04 §15.1): managed or basic",
    properties: %{
      id: %Schema{type: :string},
      project_id: %Schema{type: :string},
      slug: %Schema{type: :string},
      type: %Schema{
        type: :string,
        enum: ["managed", "basic"],
        description:
          "managed: messages, variables and a model, called as ket/prompt:<slug>; basic: a text included in system prompts as %{ket:prompts:<slug>}"
      },
      description: %Schema{type: :string, nullable: true},
      latest_version: %Schema{type: :integer},
      labels: %Schema{type: :array, items: Label},
      inserted_at: %Schema{type: :string, format: :"date-time"},
      updated_at: %Schema{type: :string, format: :"date-time"},
      warnings: %Schema{
        type: :array,
        items: %Schema{type: :string},
        description: "what a type change did (ai_prompts.update only)"
      }
    }
  })

  @doc false
  def view(p, details \\ nil) do
    d = details || Prompts.details(p)

    %{
      id: p.id,
      project_id: p.project_id,
      slug: p.slug,
      type: p.type,
      description: p.description,
      latest_version: d.latest,
      labels: Enum.map(d.labels, &Map.put(&1, :prompt_id, p.id)),
      inserted_at: p.inserted_at,
      updated_at: p.updated_at
    }
  end

  @doc false
  def version_view(v, warnings \\ nil) do
    base = %{
      id: v.id,
      prompt_id: v.prompt_id,
      number: v.number,
      template: v.template,
      variables_schema: v.variables_schema,
      model: v.model,
      content: if(Prompts.basic_version?(v), do: Prompts.text(v)),
      params: v.params,
      cache_breakpoints: v.cache_breakpoints,
      created_by: v.created_by,
      inserted_at: v.inserted_at
    }

    if warnings, do: Map.put(base, :warnings, warnings), else: base
  end

  @doc false
  def label_view(l, number \\ nil),
    do: %{
      prompt_id: l.prompt_id,
      env_id: l.env_id,
      label: l.label,
      version_id: l.version_id,
      version: number,
      previous_version_id: l.previous_version_id,
      updated_at: l.updated_at
    }

  @doc false
  def version_fields,
    do: %{
      template: %Schema{
        type: :array,
        minItems: 1,
        maxItems: 100,
        items: %Schema{type: :object, additionalProperties: true},
        description:
          "messages {role: system|developer|user|assistant, content: text with {{variable}} placeholders}"
      },
      variables_schema: %Schema{
        type: :object,
        additionalProperties: true,
        description:
          "JSON Schema (subset) for the variables; properties.*.default fills missing ones"
      },
      model: %Schema{
        type: :string,
        minLength: 1,
        maxLength: 512,
        description: "alias slug or <provider>/<model> the prompt runs on"
      },
      params: %Schema{
        type: :object,
        additionalProperties: true,
        description:
          "request defaults in OpenAI Chat names (temperature, top_p, max_tokens, stop, ...)"
      },
      cache_breakpoints: %Schema{
        type: :array,
        maxItems: 4,
        items: %Schema{type: :integer, minimum: 0},
        description: "template message indexes that end a cached prefix"
      },
      content: %Schema{
        type: :string,
        minLength: 1,
        maxLength: 100_000,
        description: "a basic prompt's text (instead of template and model)"
      }
    }

  @doc false
  def version_attrs(input) do
    input
    |> Ket.Op.params()
    |> Map.take([:template, :variables_schema, :model, :params, :cache_breakpoints, :content])
    |> Map.new(fn {k, v} -> {k, Guardrail.strings(v)} end)
  end

  @doc false
  def ref_property,
    do: %{prompt: %Schema{type: :string, description: "Prompt id (`prm_...`) or slug"}}

  @doc false
  def example(extra \\ %{}),
    do:
      Map.merge(
        %{
          id: "prm_01h455vb4pex5vsknk084sn02q",
          project_id: "prj_01h455vb4pex5vsknk084sn02q",
          slug: "support-reply",
          type: "managed",
          description: "first answer to a support ticket",
          latest_version: 1,
          labels: [label_example()],
          inserted_at: "2026-03-01T10:00:00.000Z",
          updated_at: "2026-03-01T10:00:00.000Z"
        },
        extra
      )

  @doc false
  def version_example(extra \\ %{}),
    do:
      Map.merge(
        %{
          id: "pmv_01h455vb4pex5vsknk084sn02q",
          prompt_id: "prm_01h455vb4pex5vsknk084sn02q",
          number: 1,
          template: [
            %{"role" => "system", "content" => "You answer support tickets for Acme."},
            %{"role" => "user", "content" => "Ticket: {{ticket}}"}
          ],
          variables_schema: %{
            "type" => "object",
            "properties" => %{"ticket" => %{"type" => "string"}},
            "required" => ["ticket"]
          },
          model: "oai/gpt-5-mini",
          content: nil,
          params: %{"temperature" => 0.2},
          cache_breakpoints: [0],
          created_by: "member:mem_01h455vb4pex5vsknk084sn02q",
          inserted_at: "2026-03-01T10:00:00.000Z"
        },
        extra
      )

  @doc false
  def label_example(extra \\ %{}),
    do:
      Map.merge(
        %{
          prompt_id: "prm_01h455vb4pex5vsknk084sn02q",
          env_id: "env_01h455vb4pex5vsknk084sn02q",
          label: "production",
          version_id: "pmv_01h455vb4pex5vsknk084sn02q",
          version: 1,
          previous_version_id: nil,
          updated_at: "2026-03-01T10:00:00.000Z"
        },
        extra
      )

  @doc false
  def basic_example(extra \\ %{}),
    do:
      Map.merge(
        version_example(%{
          number: 1,
          template: [%{"role" => "system", "content" => "Answer in a warm, brief tone."}],
          variables_schema: %{},
          model: nil,
          content: "Answer in a warm, brief tone.",
          params: %{},
          cache_breakpoints: []
        }),
        extra
      )

  @doc false
  def created_by(%Ket.Actor{kind: kind, id: id}), do: "#{kind}:#{id}"
end

defmodule Ket.Ops.AI.Prompts.List do
  @moduledoc "Op `ai_prompts.list` (04 §15.1)."
  alias Ket.AI.Prompts
  alias Ket.Ops.AI.Prompt
  alias Ket.Ops.Page
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AiPromptsListInput",
      type: :object,
      properties:
        Map.merge(
          %{project_id: %Schema{type: :string, description: "Project id (`prj_...`)"}},
          Page.input()
        ),
      required: [:project_id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AiPromptsListOutput",
      type: :object,
      properties: %{prompts: %Schema{type: :array, items: Prompt}, next: Page.next()}
    })
  end

  use Ket.Op,
    name: "ai_prompts.list",
    summary: "List AI prompts",
    description: """
    Lists the prompts of a project (04 §15.1) by slug, each with its type, latest version number and labels per
    environment (production, staging, custom). Paged by slug, limit (default 50) and after. A labelled managed
    prompt is called through the AI proxy as model "ket/prompt:<slug>@<label>"; a basic prompt is included in a
    system message as %{ket:prompts:<slug>@<label>} when AI request templating is on.
    """,
    permission: "ai:read",
    scope: :project,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/projects/:project_id/ai/prompts"},
    risk: :read,
    toolset: :ai,
    examples: [
      %{
        input: %{project_id: "prj_01h455vb4pex5vsknk084sn02q"},
        output: %{prompts: [Prompt.example()], next: nil},
        note: "every prompt of the project"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, {rows, next}} <- Prompts.list(opts[:target].project_id, Page.opts(input)),
         do: {:ok, %{prompts: Enum.map(rows, &Prompt.view/1), next: next}}
  end
end

defmodule Ket.Ops.AI.Prompts.Get do
  @moduledoc "Op `ai_prompts.get` (04 §15.1)."
  alias Ket.AI.Prompts
  alias Ket.Ops.AI.Prompt
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AiPromptsGetInput",
      type: :object,
      properties:
        Map.merge(Prompt.ref_property(), %{
          project_id: %Schema{type: :string, description: "Project id (`prj_...`)"},
          version: %Schema{
            type: :integer,
            minimum: 1,
            description: "also return this version (default latest)"
          }
        }),
      required: [:project_id, :prompt],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AiPromptsGetOutput",
      type: :object,
      properties: %{
        prompt: Prompt,
        version: %OpenApiSpex.Schema{allOf: [Prompt.Version], nullable: true}
      }
    })
  end

  use Ket.Op,
    name: "ai_prompts.get",
    summary: "Get an AI prompt",
    description: """
    One prompt by id or slug with its type and labels, and one version in full: the given version number or the
    latest, null when it has none yet. A managed version has template, variables schema, model, params and cache
    breakpoints; a basic version has content (its text) and no model.
    """,
    permission: "ai:read",
    scope: :project,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/projects/:project_id/ai/prompts/:prompt"},
    risk: :read,
    toolset: :ai,
    examples: [
      %{
        input: %{project_id: "prj_01h455vb4pex5vsknk084sn02q", prompt: "support-reply"},
        output: %{prompt: Prompt.example(), version: Prompt.version_example()},
        note: "a prompt and its latest version"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, p} <- Prompts.fetch(opts[:target].project_id, input.prompt) do
      version =
        case Prompts.version(p, input.version) do
          {:ok, v} -> Prompt.version_view(v)
          {:error, _} when is_nil(input.version) -> nil
          {:error, _} = e -> e
        end

      case version do
        {:error, _} = e -> e
        v -> {:ok, %{prompt: Prompt.view(p), version: v}}
      end
    end
  end
end

defmodule Ket.Ops.AI.Prompts.Create do
  @moduledoc "Op `ai_prompts.create` (04 §15.1)."
  alias Ket.AI.Prompts
  alias Ket.Ops.AI.Prompt
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AiPromptsCreateInput",
      type: :object,
      properties:
        Map.merge(Prompt.version_fields(), %{
          project_id: %Schema{type: :string, description: "Project id (`prj_...`)"},
          slug: %Schema{type: :string, pattern: "^[a-z0-9][a-z0-9_-]{0,63}$"},
          type: %Schema{type: :string, enum: ["managed", "basic"], description: "default managed"},
          description: %Schema{type: :string, maxLength: 2000}
        }),
      required: [:project_id, :slug],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AiPromptsCreateOutput",
      type: :object,
      properties: %{
        prompt: Prompt,
        version: %OpenApiSpex.Schema{allOf: [Prompt.Version], nullable: true}
      }
    })
  end

  use Ket.Op,
    name: "ai_prompts.create",
    summary: "Create an AI prompt",
    description: """
    Creates a prompt in a project (04 §15.1). type managed (default): with template (and model, optional
    variables_schema, params, cache_breakpoints) it also creates version 1, and the output carries editor warnings,
    such as a {{variable}} inside the cached prefix. type basic: a plain versioned text; with content it creates
    version 1. Point a label at a version with ai_prompts.set_label, then call a managed prompt as model
    "ket/prompt:<slug>@<label>", or include a basic one in a system message as %{ket:prompts:<slug>@<label>} (needs
    AI request templating on, ai_prompts.set_templating). Scripts read either with ai.prompts.get.
    """,
    permission: "ai:write",
    scope: :project,
    input: Input,
    output: Output,
    http: {:post, "/api/v1/projects/:project_id/ai/prompts"},
    risk: :write,
    toolset: :ai,
    undo: {:inverse, "ai_prompts.delete"},
    examples: [
      %{
        input: %{
          project_id: "prj_01h455vb4pex5vsknk084sn02q",
          slug: "support-reply",
          description: "first answer to a support ticket",
          template: [
            %{"role" => "system", "content" => "You answer support tickets for Acme."},
            %{"role" => "user", "content" => "Ticket: {{ticket}}"}
          ],
          model: "oai/gpt-5-mini",
          cache_breakpoints: [0]
        },
        output: %{
          prompt: Prompt.example(%{labels: []}),
          version: Prompt.version_example(%{warnings: []})
        },
        note: "a prompt with its first version"
      },
      %{
        input: %{
          project_id: "prj_01h455vb4pex5vsknk084sn02q",
          slug: "tone",
          type: "basic",
          content: "Answer in a warm, brief tone."
        },
        output: %{
          prompt: Prompt.example(%{slug: "tone", type: "basic", description: nil, labels: []}),
          version: Prompt.basic_example(%{warnings: []})
        },
        note: "a basic prompt (a text for system prompts)"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    attrs =
      Map.merge(
        %{slug: input.slug, description: input.description, type: input.type},
        Prompt.version_attrs(input)
      )

    with {:ok, {p, v, warnings}} <-
           Prompts.create(opts[:target].project_id, attrs, Prompt.created_by(actor)) do
      {:ok, %{prompt: Prompt.view(p), version: v && Prompt.version_view(v, warnings)}}
    end
  end
end

defmodule Ket.Ops.AI.Prompts.Update do
  @moduledoc "Op `ai_prompts.update` (04 §15.1)."
  alias Ket.AI.Prompts
  alias Ket.Ops.AI.Prompt
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AiPromptsUpdateInput",
      type: :object,
      properties:
        Map.merge(Prompt.ref_property(), %{
          project_id: %Schema{type: :string, description: "Project id (`prj_...`)"},
          description: %Schema{type: :string, maxLength: 2000, nullable: true},
          type: %Schema{
            type: :string,
            enum: ["managed", "basic"],
            description:
              "convert the prompt; the latest version is copied as a version of the new type"
          },
          model: %Schema{
            type: :string,
            minLength: 1,
            maxLength: 512,
            description: "the model of the copied version when converting to managed"
          }
        }),
      required: [:project_id, :prompt],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "ai_prompts.update",
    summary: "Update an AI prompt",
    description: """
    Changes a prompt's description, or converts its type. Its slug is fixed, and its content changes only through
    new versions (ai_prompts.create_version) so that labels keep pointing at exactly what was reviewed. Converting
    copies the latest version as the next one: to basic, its system and developer messages become the text (model,
    params, variables and other messages are dropped); to managed, the text becomes one system message on model
    (required then). Labels do not move: requests for the old kind fail until they point at a new version. The
    output's warnings say what was dropped and which labels to move.
    """,
    permission: "ai:write",
    scope: :project,
    input: Input,
    output: Prompt,
    http: {:patch, "/api/v1/projects/:project_id/ai/prompts/:prompt"},
    risk: :write,
    toolset: :ai,
    examples: [
      %{
        input: %{
          project_id: "prj_01h455vb4pex5vsknk084sn02q",
          prompt: "support-reply",
          description: "first answer to a support ticket"
        },
        output: Prompt.example(),
        note: "describe a prompt"
      },
      %{
        input: %{
          project_id: "prj_01h455vb4pex5vsknk084sn02q",
          prompt: "support-reply",
          type: "basic"
        },
        output:
          Prompt.example(%{
            type: "basic",
            latest_version: 2,
            warnings: [
              "version 2 is a basic copy of version 1 without its model, params, variables schema, non-system messages",
              "labels still point at the managed versions; move them to version 2"
            ]
          }),
        note: "convert to basic"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    attrs =
      input
      |> Ket.Op.params()
      |> Map.merge(Ket.Op.nulls(opts, [:description]))
      |> Map.take([:description, :type, :model])

    with {:ok, {p, old, warnings}} <-
           Prompts.update(opts[:target].project_id, input.prompt, attrs, Prompt.created_by(actor)) do
      view = Prompt.view(p)
      view = if warnings == [], do: view, else: Map.put(view, :warnings, warnings)
      {:ok, view, %{description: [old.description, p.description], type: [old.type, p.type]}}
    end
  end
end

defmodule Ket.Ops.AI.Prompts.Delete do
  @moduledoc "Op `ai_prompts.delete` (04 §15.1)."
  alias Ket.AI.Prompts
  alias Ket.Ops.AI.Prompt
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AiPromptsDeleteInput",
      type: :object,
      properties:
        Map.merge(Prompt.ref_property(), %{
          project_id: %Schema{type: :string, description: "Project id (`prj_...`)"}
        }),
      required: [:project_id, :prompt],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "ai_prompts.delete",
    summary: "Delete an AI prompt",
    description: """
    Deletes a managed prompt and removes its labels in every environment: requests for "ket/prompt:<slug>" fail
    with unknown_model from then on. Its versions stay for the audit trail; the slug can be reused.
    """,
    permission: "ai:write",
    scope: :project,
    input: Input,
    output: Prompt,
    http: {:delete, "/api/v1/projects/:project_id/ai/prompts/:prompt"},
    risk: :destructive,
    toolset: :ai,
    confirm: :destructive,
    undo: :soft_delete,
    examples: [
      %{
        input: %{project_id: "prj_01h455vb4pex5vsknk084sn02q", prompt: "support-reply"},
        output: Prompt.example(%{labels: []}),
        note: "delete a prompt"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, p} <- Prompts.delete(opts[:target].project_id, input.prompt),
         do: {:ok, Prompt.view(p), %{id: [p.id, nil]}}
  end
end

defmodule Ket.Ops.AI.Prompts.CreateVersion do
  @moduledoc "Op `ai_prompts.create_version` (04 §15.1)."
  alias Ket.AI.Prompts
  alias Ket.Ops.AI.Prompt
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AiPromptsCreateVersionInput",
      type: :object,
      properties:
        Prompt.version_fields()
        |> Map.merge(Prompt.ref_property())
        |> Map.merge(%{project_id: %Schema{type: :string, description: "Project id (`prj_...`)"}}),
      required: [:project_id, :prompt],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "ai_prompts.create_version",
    summary: "Add a version to an AI prompt",
    description: """
    Adds the next immutable version of a prompt. Managed: template messages with {{variable}} placeholders and the
    model (alias or <provider>/<model>), both required, optional variables_schema, params and cache_breakpoints
    (template message indexes ending a cached prefix, at most 4); the output lists editor warnings (variables inside
    the cached prefix, variables missing from the schema). Basic: content, the text (at most 100 KB). Labels do not
    move: use ai_prompts.set_label.
    """,
    permission: "ai:write",
    scope: :project,
    input: Input,
    output: Prompt.Version,
    http: {:post, "/api/v1/projects/:project_id/ai/prompts/:prompt/versions"},
    risk: :write,
    toolset: :ai,
    examples: [
      %{
        input: %{
          project_id: "prj_01h455vb4pex5vsknk084sn02q",
          prompt: "support-reply",
          template: [
            %{"role" => "system", "content" => "You answer support tickets for Acme."},
            %{"role" => "user", "content" => "Ticket: {{ticket}}"}
          ],
          model: "oai/gpt-5-mini"
        },
        output: Prompt.version_example(%{number: 2, cache_breakpoints: [], warnings: []}),
        note: "a second version"
      },
      %{
        input: %{
          project_id: "prj_01h455vb4pex5vsknk084sn02q",
          prompt: "tone",
          content: "Answer in a warm, brief tone. Never use emoji."
        },
        output:
          Prompt.basic_example(%{
            number: 2,
            template: [
              %{"role" => "system", "content" => "Answer in a warm, brief tone. Never use emoji."}
            ],
            content: "Answer in a warm, brief tone. Never use emoji.",
            warnings: []
          }),
        note: "a new version of a basic prompt"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    with {:ok, {v, warnings}} <-
           Prompts.create_version(
             opts[:target].project_id,
             input.prompt,
             Prompt.version_attrs(input),
             Prompt.created_by(actor)
           ),
         do: {:ok, Prompt.version_view(v, warnings), %{version: [nil, v.number], id: [nil, v.id]}}
  end
end

defmodule Ket.Ops.AI.Prompts.ListVersions do
  @moduledoc "Op `ai_prompts.list_versions` (04 §15.1)."
  alias Ket.AI.Prompts
  alias Ket.Ops.AI.Prompt
  alias Ket.Ops.Page
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AiPromptsListVersionsInput",
      type: :object,
      properties:
        Prompt.ref_property()
        |> Map.merge(%{project_id: %Schema{type: :string, description: "Project id (`prj_...`)"}})
        |> Map.merge(Page.input()),
      required: [:project_id, :prompt],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AiPromptsListVersionsOutput",
      type: :object,
      properties: %{versions: %Schema{type: :array, items: Prompt.Version}, next: Page.next()}
    })
  end

  use Ket.Op,
    name: "ai_prompts.list_versions",
    summary: "List versions of an AI prompt",
    description:
      "The versions of a prompt, newest first, paged with limit (default 50) and after.",
    permission: "ai:read",
    scope: :project,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/projects/:project_id/ai/prompts/:prompt/versions"},
    risk: :read,
    toolset: :ai,
    examples: [
      %{
        input: %{project_id: "prj_01h455vb4pex5vsknk084sn02q", prompt: "support-reply"},
        output: %{versions: [Prompt.version_example()], next: nil},
        note: "every version"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, {rows, next}} <-
           Prompts.list_versions(opts[:target].project_id, input.prompt, Page.opts(input)),
         do: {:ok, %{versions: Enum.map(rows, &Prompt.version_view/1), next: next}}
  end
end

defmodule Ket.Ops.AI.Prompts.Render do
  @moduledoc "Op `ai_prompts.render` (04 §15.1)."
  alias Ket.AI.Prompts
  alias Ket.Ops.AI.{Guardrail, Prompt}
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AiPromptsRenderInput",
      type: :object,
      properties:
        Map.merge(Prompt.ref_property(), %{
          env_id: %Schema{type: :string, description: "Environment id (`env_...`)"},
          label: %Schema{
            type: :string,
            description: "default production; ignored when version is given"
          },
          version: %Schema{
            type: :integer,
            minimum: 1,
            description: "render this version instead of a label's"
          },
          variables: %Schema{type: :object, additionalProperties: true},
          format: %Schema{
            type: :string,
            enum: ["oa_chat", "oa_resp", "an_msg", "gm_gen"],
            description: "also build the request body of this wire format (default oa_chat)"
          },
          messages: %Schema{
            type: :array,
            items: %Schema{type: :object, additionalProperties: true},
            description: "extra turns appended after the prompt, in the format's own shape"
          }
        }),
      required: [:env_id, :prompt],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AiPromptsRenderOutput",
      type: :object,
      properties: %{
        version_id: %Schema{type: :string},
        version: %Schema{type: :integer},
        type: %Schema{type: :string, enum: ["managed", "basic"]},
        model: %Schema{type: :string, nullable: true},
        content: %Schema{
          type: :string,
          nullable: true,
          description: "a basic prompt's text (null for a managed one)"
        },
        messages: %Schema{type: :array, items: %Schema{type: :object, additionalProperties: true}},
        body: %Schema{
          type: :object,
          additionalProperties: true,
          nullable: true,
          description: "null for a basic prompt"
        }
      }
    })
  end

  use Ket.Op,
    name: "ai_prompts.render",
    summary: "Render an AI prompt",
    description: """
    Renders a prompt without calling a model: the version a label points at in this environment (default
    production) or a given version number. Managed: variables are validated against its variables_schema, and the
    output has the rendered messages and the request body of one wire format (oa_chat, oa_resp, an_msg, gm_gen)
    with the version's model and params, ready to send to the AI proxy or a provider. Basic: the output has content
    (the text, to insert into a system prompt yourself) and no body. Scripts call this as ai.prompts.get.
    """,
    permission: "ai:write",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:post, "/api/v1/environments/:env_id/ai/prompts/:prompt/render"},
    risk: :read,
    toolset: :ai,
    examples: [
      %{
        input: %{
          env_id: "env_01h455vb4pex5vsknk084sn02q",
          prompt: "support-reply",
          variables: %{"ticket" => "My invoice is wrong"}
        },
        output: %{
          version_id: "pmv_01h455vb4pex5vsknk084sn02q",
          version: 1,
          type: "managed",
          model: "oai/gpt-5-mini",
          content: nil,
          messages: [
            %{"role" => "system", "content" => "You answer support tickets for Acme."},
            %{"role" => "user", "content" => "Ticket: My invoice is wrong"}
          ],
          body: %{
            "model" => "oai/gpt-5-mini",
            "temperature" => 0.2,
            "messages" => [
              %{"role" => "system", "content" => "You answer support tickets for Acme."},
              %{"role" => "user", "content" => "Ticket: My invoice is wrong"}
            ]
          }
        },
        note: "render the production version"
      },
      %{
        input: %{env_id: "env_01h455vb4pex5vsknk084sn02q", prompt: "tone"},
        output: %{
          version_id: "pmv_01h455vb4pex5vsknk084sn02q",
          version: 1,
          type: "basic",
          model: nil,
          content: "Answer in a warm, brief tone.",
          messages: [%{"role" => "system", "content" => "Answer in a warm, brief tone."}],
          body: nil
        },
        note: "a basic prompt's text"
      }
    ]

  @formats %{
    "oa_chat" => :oa_chat,
    "oa_resp" => :oa_resp,
    "an_msg" => :an_msg,
    "gm_gen" => :gm_gen
  }

  @impl true
  def run(_actor, input, opts) do
    t = opts[:target]
    format = @formats[input.format || "oa_chat"]
    vars = Guardrail.strings(input.variables || %{})

    with {:ok, v} <- pick(t, input) do
      if Prompts.basic_version?(v),
        do: {:ok, basic(v)},
        else: managed(v, format, input, vars)
    end
  end

  defp basic(v) do
    text = Prompts.text(v)

    %{
      version_id: v.id,
      version: v.number,
      type: "basic",
      model: nil,
      content: text,
      messages: [%{"role" => "system", "content" => text}],
      body: nil
    }
  end

  defp managed(v, format, input, vars) do
    with {:ok, msgs} <- Prompts.messages(v, vars),
         {:ok, body} <- Prompts.render(v, format, extra(format, input.messages, vars), nil) do
      {:ok,
       %{
         version_id: v.id,
         version: v.number,
         type: "managed",
         model: v.model,
         content: nil,
         messages: msgs,
         body: body
       }}
    end
  end

  defp extra(format, messages, vars) do
    key =
      if format == :gm_gen,
        do: "contents",
        else: if(format == :oa_resp, do: "input", else: "messages")

    base = %{"ket_prompt_variables" => vars}
    if messages, do: Map.put(base, key, Guardrail.strings(messages)), else: base
  end

  defp pick(t, %{version: n} = input) when is_integer(n) do
    with {:ok, p} <- Prompts.fetch(t.project_id, input.prompt),
         do: Prompts.version(p, n)
  end

  defp pick(t, input) do
    label = input.label || Prompts.default_label()

    with {:ok, p} <- Prompts.fetch(t.project_id, input.prompt) do
      case Enum.find(
             Prompts.details(p).labels,
             &(&1.env_id == t.env_id and &1.label == label)
           ) do
        nil ->
          {:error, Ket.Error.new(:not_found, "label #{label} is not set in this environment")}

        l ->
          Prompts.version(p, l.version_id)
      end
    end
  end
end

defmodule Ket.Ops.AI.Prompts.SetLabel do
  @moduledoc "Op `ai_prompts.set_label` (04 §15.1)."
  alias Ket.AI.Prompts
  alias Ket.Ops.AI.Prompt
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AiPromptsSetLabelInput",
      type: :object,
      properties:
        Map.merge(Prompt.ref_property(), %{
          env_id: %Schema{type: :string, description: "Environment id (`env_...`)"},
          label: %Schema{type: :string, pattern: "^[a-z0-9][a-z0-9_.-]{0,63}$"},
          version: %Schema{type: :integer, minimum: 1, description: "version number"},
          version_id: %Schema{type: :string, description: "or the version id (`pmv_...`)"}
        }),
      required: [:env_id, :prompt, :label],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "ai_prompts.set_label",
    summary: "Point a prompt label at a version",
    description: """
    Points a label of a managed prompt (production, staging or a custom name) in this environment at a version
    (by number or id; default latest). Requests for "ket/prompt:<slug>@<label>" use it within seconds. The version
    it replaced is kept, so ai_prompts.rollback_label moves it back. Audited; in production it needs a human
    confirmation for agents.
    """,
    permission: "ai:write",
    scope: :environment,
    input: Input,
    output: Prompt.Label,
    http: {:put, "/api/v1/environments/:env_id/ai/prompts/:prompt/labels/:label"},
    risk: :write,
    toolset: :ai,
    confirm: :production,
    undo: {:inverse, "ai_prompts.rollback_label"},
    examples: [
      %{
        input: %{
          env_id: "env_01h455vb4pex5vsknk084sn02q",
          prompt: "support-reply",
          label: "production",
          version: 1
        },
        output: Prompt.label_example(),
        note: "ship version 1"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    t = opts[:target]

    with {:ok, {l, prev}} <-
           Prompts.set_label(
             t.env_id,
             t.project_id,
             input.prompt,
             input.label,
             input.version_id || input.version
           ),
         {:ok, p} <- Prompts.fetch(t.project_id, input.prompt),
         {:ok, v} <- Prompts.version(p, l.version_id) do
      {:ok, Prompt.label_view(l, v.number),
       %{label: [nil, l.label], version_id: [prev, l.version_id]}}
    end
  end
end

defmodule Ket.Ops.AI.Prompts.RollbackLabel do
  @moduledoc "Op `ai_prompts.rollback_label` (04 §15.1)."
  alias Ket.AI.Prompts
  alias Ket.Ops.AI.Prompt
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AiPromptsRollbackLabelInput",
      type: :object,
      properties:
        Map.merge(Prompt.ref_property(), %{
          env_id: %Schema{type: :string, description: "Environment id (`env_...`)"},
          label: %Schema{type: :string}
        }),
      required: [:env_id, :prompt, :label],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "ai_prompts.rollback_label",
    summary: "Roll a prompt label back",
    description: """
    Moves a prompt label in this environment back to the version it pointed at before its last move (like a script
    deployment rollback). Rolling back twice returns to where it started.
    """,
    permission: "ai:write",
    scope: :environment,
    input: Input,
    output: Prompt.Label,
    http: {:post, "/api/v1/environments/:env_id/ai/prompts/:prompt/labels/:label/rollback"},
    risk: :write,
    toolset: :ai,
    confirm: :production,
    examples: [
      %{
        input: %{
          env_id: "env_01h455vb4pex5vsknk084sn02q",
          prompt: "support-reply",
          label: "production"
        },
        output: Prompt.label_example(%{previous_version_id: "pmv_01h455vb4pex5vsknk084sn02r"}),
        note: "undo the last label move"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    t = opts[:target]

    with {:ok, {l, was}} <-
           Prompts.rollback_label(t.env_id, t.project_id, input.prompt, input.label),
         {:ok, p} <- Prompts.fetch(t.project_id, input.prompt),
         {:ok, v} <- Prompts.version(p, l.version_id) do
      {:ok, Prompt.label_view(l, v.number), %{version_id: [was, l.version_id]}}
    end
  end
end

defmodule Ket.Ops.AI.Prompts.DeleteLabel do
  @moduledoc "Op `ai_prompts.delete_label` (04 §15.1)."
  alias Ket.AI.Prompts
  alias Ket.Ops.AI.Prompt
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AiPromptsDeleteLabelInput",
      type: :object,
      properties:
        Map.merge(Prompt.ref_property(), %{
          env_id: %Schema{type: :string, description: "Environment id (`env_...`)"},
          label: %Schema{type: :string}
        }),
      required: [:env_id, :prompt, :label],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "ai_prompts.delete_label",
    summary: "Remove a prompt label",
    description: """
    Removes a prompt label from this environment: requests for "ket/prompt:<slug>@<label>" fail with unknown_model
    until it is set again.
    """,
    permission: "ai:write",
    scope: :environment,
    input: Input,
    output: Prompt.Label,
    http: {:delete, "/api/v1/environments/:env_id/ai/prompts/:prompt/labels/:label"},
    risk: :destructive,
    toolset: :ai,
    confirm: :destructive,
    undo: :irreversible,
    examples: [
      %{
        input: %{
          env_id: "env_01h455vb4pex5vsknk084sn02q",
          prompt: "support-reply",
          label: "staging"
        },
        output: Prompt.label_example(%{label: "staging", version: nil}),
        note: "remove the staging label"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    t = opts[:target]

    with {:ok, l} <-
           Prompts.delete_label(t.env_id, t.project_id, input.prompt, input.label),
         do:
           {:ok, Prompt.label_view(l), %{label: [l.label, nil], version_id: [l.version_id, nil]}}
  end
end
