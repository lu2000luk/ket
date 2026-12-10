defmodule Ket.Ops.AI.AliasSchemas do
  @moduledoc false
  require OpenApiSpex
  alias Ket.AI.Aliases
  alias Ket.AI.Catalog
  alias OpenApiSpex.Schema

  @ts "2026-03-01T10:00:00.000Z"
  @prj "prj_01h455vb4pex5vsknk084sn02q"
  @env "env_01h455vb4pex5vsknk084sn02q"
  @prv "prv_01h455vb4pex5vsknk084sn02q"
  @mdl "mdl_01h455vb4pex5vsknk084sn02q"

  def ids, do: %{project_id: @prj, env_id: @env, provider_id: @prv, id: @mdl}

  def ref,
    do: %Schema{type: :string, maxLength: 128, description: "alias id (`mdl_...`) or slug"}

  def kind,
    do: %Schema{
      type: :string,
      enum: Catalog.kinds(),
      description: "model kind served (04 §24.1), default chat"
    }

  def capabilities,
    do: %Schema{
      type: :array,
      items: %Schema{type: :string, enum: Catalog.capabilities()},
      description: "capabilities every target's catalog row must have"
    }

  def params(desc),
    do: %Schema{type: :object, additionalProperties: true, description: desc}

  def definition_input,
    do: %{
      kind: kind(),
      description: %Schema{type: :string, maxLength: 2000, nullable: true},
      usage_description: %Schema{
        type: :string,
        maxLength: 500,
        nullable: true,
        description:
          "free text for model choice, e.g. \"Strong reasoning, slow\" (feeds forDeciding and ket.auto)"
      },
      requires: capabilities(),
      default_params:
        params(
          "request fields applied when the client omits them, by name in the ingress format (not model or stream)"
        ),
      tags: %Schema{type: :array, items: %Schema{type: :string, maxLength: 64}, maxItems: 20}
    }

  def target,
    do: %Schema{
      type: :object,
      properties: %{
        provider_id: %Schema{
          type: :string,
          description: "a provider of the environment's effective set (`prv_...`)"
        },
        upstream_model: %Schema{type: :string, minLength: 1, maxLength: 256},
        weight: %Schema{
          type: :integer,
          minimum: 0,
          maximum: 1000,
          description: "share inside its tier (default 100)"
        },
        priority: %Schema{
          type: :integer,
          minimum: 0,
          maximum: 100,
          description: "tier, 0 first; later tiers are fallbacks (default 0)"
        },
        params_override: params("request fields this target replaces"),
        max_rpm: %Schema{type: :integer, minimum: 1, nullable: true},
        forward_provider_prefs: %Schema{
          type: :boolean,
          description: "openrouter: pass the client's provider{} preferences through"
        }
      },
      required: [:provider_id, :upstream_model]
    }

  def retry,
    do: %Schema{
      type: :object,
      additionalProperties: false,
      properties: %{
        max_attempts: %Schema{type: :integer, minimum: 1, maximum: 10},
        retry_on: %Schema{
          type: :array,
          items: %Schema{
            type: :string,
            enum:
              ~w(rate_limited upstream_error upstream_timeout context_length_exceeded no_healthy_target)
          }
        },
        per_attempt_timeout_ms: %Schema{type: :integer, minimum: 100, maximum: 3_600_000},
        ttfb_timeout_ms: %Schema{type: :integer, minimum: 100, maximum: 3_600_000}
      }
    }

  def response_cache,
    do: %Schema{
      type: :object,
      additionalProperties: false,
      properties: %{
        enabled: %Schema{type: :boolean},
        ttl_s: %Schema{type: :integer, minimum: 1, maximum: 2_592_000},
        semantic: %Schema{
          type: :object,
          additionalProperties: false,
          description:
            "semantic cache (04 §8.8): similar last user messages replay a stored answer; off unless enabled",
          properties: %{
            enabled: %Schema{type: :boolean},
            threshold: %Schema{
              type: :number,
              minimum: 0,
              maximum: 1,
              description: "cosine similarity for a hit, default 0.95"
            },
            ttl_s: %Schema{type: :integer, minimum: 1, maximum: 2_592_000},
            scope: %Schema{
              type: :string,
              enum: ["user", "shared"],
              description: "user (default): per end-user id; shared: env-wide"
            },
            embedding_model: %Schema{
              type: :string,
              maxLength: 512,
              description: "embedding alias or <provider>/<model>, default ket-embedder"
            },
            multi_turn: %Schema{type: :boolean, description: "also cache multi-turn requests"},
            allow_tools: %Schema{type: :boolean, description: "also cache requests with tools"},
            allow_high_temperature: %Schema{
              type: :boolean,
              description: "also cache requests with temperature > 0.5"
            },
            lookup_timeout_ms: %Schema{type: :integer, minimum: 1, maximum: 5000},
            embed_timeout_ms: %Schema{type: :integer, minimum: 100, maximum: 30_000}
          }
        }
      }
    }

  def strategy,
    do: %Schema{
      type: :string,
      enum: ~w(priority_weighted lowest_cost lowest_latency balanced),
      description: "default priority_weighted"
    }

  def mapping,
    do: %Schema{
      type: :object,
      properties: %{
        env_id: %Schema{type: :string},
        targets: %Schema{type: :array, items: target()},
        strategy: strategy(),
        retry: retry(),
        total_timeout_ms: %Schema{type: :integer},
        sticky: %Schema{type: :boolean},
        response_cache: response_cache(),
        on_client_abort: %Schema{type: :string, enum: ["cancel", "drain"]},
        on_client_abort_when: %Schema{type: :string, nullable: true},
        updated_at: %Schema{type: :string, format: :"date-time", nullable: true}
      }
    }

  def view(%{alias: a, mappings: maps}),
    do: %{
      id: a.id,
      project_id: a.project_id,
      slug: a.slug,
      kind: a.kind,
      description: a.description,
      usage_description: a.usage_description,
      requires: a.requires || [],
      default_params: a.default_params || %{},
      tags: a.tags || [],
      reserved: a.slug in Aliases.reserved(),
      mappings: Enum.map(maps, &mapping_view/1),
      inserted_at: a.inserted_at,
      updated_at: a.updated_at
    }

  def mapping_view(nil), do: nil

  def mapping_view(m),
    do: %{
      env_id: m.env_id,
      targets: m.targets,
      strategy: m.strategy,
      retry: m.retry || %{},
      total_timeout_ms: m.total_timeout_ms,
      sticky: m.sticky,
      response_cache: m.response_cache || %{},
      on_client_abort: m.on_client_abort,
      on_client_abort_when: m.on_client_abort_when,
      updated_at: m.updated_at
    }

  def mapping_example,
    do: %{
      env_id: @env,
      targets: [
        %{
          provider_id: @prv,
          upstream_model: "anthropic/claude-sonnet-4.5",
          weight: 100,
          priority: 0,
          params_override: %{},
          max_rpm: nil,
          forward_provider_prefs: false
        }
      ],
      strategy: "priority_weighted",
      retry: %{max_attempts: 3},
      total_timeout_ms: 600_000,
      sticky: true,
      response_cache: %{},
      on_client_abort: "cancel",
      on_client_abort_when: nil,
      updated_at: @ts
    }

  def example(extra \\ %{}),
    do:
      Map.merge(
        %{
          id: @mdl,
          project_id: @prj,
          slug: "smart",
          kind: "chat",
          description: "Our strong model",
          usage_description: "Strong reasoning, slow, use for multi-step analysis",
          requires: ["tools"],
          default_params: %{reasoning_effort: "medium"},
          tags: ["smart"],
          reserved: false,
          mappings: [mapping_example()],
          inserted_at: @ts,
          updated_at: @ts
        },
        extra
      )

  # Op input → context attrs: the project/env scope ids and the alias ref are not attrs
  def attrs(input, drop \\ []),
    do: Map.drop(Ket.Op.params(input), [:project_id, :env_id, :alias] ++ drop)
end

defmodule Ket.Ops.AI.Alias do
  @moduledoc false
  require OpenApiSpex
  alias Ket.Ops.AI.AliasSchemas, as: S
  alias OpenApiSpex.Schema

  OpenApiSpex.schema(%{
    title: "AiAlias",
    type: :object,
    description:
      "a model alias: project definition plus one mapping per environment (04 §6.2); id null = a reserved alias not stored yet",
    properties:
      Map.merge(S.definition_input(), %{
        id: %Schema{type: :string, nullable: true},
        project_id: %Schema{type: :string},
        slug: %Schema{type: :string},
        reserved: %Schema{type: :boolean, description: "default and ket.decider"},
        mappings: %Schema{type: :array, items: S.mapping()},
        inserted_at: %Schema{type: :string, format: :"date-time", nullable: true},
        updated_at: %Schema{type: :string, format: :"date-time", nullable: true}
      })
  })
end

defmodule Ket.Ops.AI.Aliases.List do
  @moduledoc "Op `ai_aliases.list` (04 §6.2, §18.1)."
  alias Ket.AI.Aliases
  alias Ket.Ops.AI.Alias
  alias Ket.Ops.AI.AliasSchemas, as: S
  alias Ket.Ops.Page
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AiAliasesListInput",
      type: :object,
      properties:
        Map.merge(
          %{
            project_id: %Schema{type: :string, description: "Project id (`prj_...`)"},
            kind: %Schema{type: :string, maxLength: 32, description: "only aliases of this kind"}
          },
          Page.search_input("slug, description or a tag")
        ),
      required: [:project_id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AiAliasesListOutput",
      type: :object,
      properties: %{
        aliases: %Schema{type: :array, items: Alias},
        next: Page.next(),
        total: Page.total()
      }
    })
  end

  use Ket.Op,
    name: "ai_aliases.list",
    summary: "List AI model aliases",
    description: """
    Lists the project's model aliases (04 §6.2) with each environment's mapping (targets, strategy, retry,
    timeouts, client-abort action). The reserved aliases default (requests without a model) and ket.decider (Ket's
    decision model) are always listed, with id null until first written. Paged by slug, `limit` (default 50) and
    `after`; `q` searches slug, description and tags, `kind` narrows to one kind, `total` counts the matches.
    """,
    permission: "ai:read",
    scope: :project,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/projects/:project_id/ai/aliases"},
    risk: :read,
    toolset: :ai,
    examples: [
      %{
        input: %{project_id: S.ids().project_id},
        output: %{aliases: [S.example()], next: nil, total: 1},
        note: "every alias of the project"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, {rows, next, total}} <-
           Aliases.list(opts[:target].project_id, [kind: input.kind] ++ Page.opts(input)),
         do: {:ok, %{aliases: Enum.map(rows, &S.view/1), next: next, total: total}}
  end
end

defmodule Ket.Ops.AI.Aliases.Get do
  @moduledoc "Op `ai_aliases.get` (04 §6.2)."
  alias Ket.AI.Aliases
  alias Ket.Ops.AI.Alias
  alias Ket.Ops.AI.AliasSchemas, as: S
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AiAliasesGetInput",
      type: :object,
      properties: %{
        project_id: %Schema{type: :string, description: "Project id (`prj_...`)"},
        alias: S.ref()
      },
      required: [:project_id, :alias],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "ai_aliases.get",
    summary: "Get an AI model alias",
    description: """
    Reads one alias by id or slug (case-sensitive), with its per-environment mappings.
    """,
    permission: "ai:read",
    scope: :project,
    input: Input,
    output: Alias,
    http: {:get, "/api/v1/projects/:project_id/ai/aliases/:alias"},
    risk: :read,
    toolset: :ai,
    examples: [
      %{
        input: %{project_id: S.ids().project_id, alias: "smart"},
        output: S.example(),
        note: "by slug"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, v} <- Aliases.get(opts[:target].project_id, input.alias),
         do: {:ok, S.view(v)}
  end
end

defmodule Ket.Ops.AI.Aliases.Create do
  @moduledoc "Op `ai_aliases.create` (04 §6.2)."
  alias Ket.AI.Aliases
  alias Ket.Ops.AI.Alias
  alias Ket.Ops.AI.AliasSchemas, as: S
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AiAliasesCreateInput",
      type: :object,
      properties:
        Map.merge(S.definition_input(), %{
          project_id: %Schema{type: :string, description: "Project id (`prj_...`)"},
          slug: %Schema{
            type: :string,
            maxLength: 128,
            description:
              "`[A-Za-z0-9][A-Za-z0-9_.-]{0,127}`, unique in the project, case-sensitive; `ket.` is reserved"
          }
        }),
      required: [:project_id, :slug],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "ai_aliases.create",
    summary: "Create an AI model alias",
    description: """
    Creates a model alias in the project (04 §6.2): the name clients put in `model`. It serves one kind (chat by
    default, or embedding, rerank, image, video, tts, stt, decision); `requires` lists capabilities every target
    must have; `default_params` fill request fields the client omits; `usage_description` (≤ 500 chars) tells
    smartDecide and ket.auto when to pick it. The alias has no targets until ai_aliases.set_targets maps it in an
    environment. Slugs starting with `ket.` are reserved (invalid_input, reason reserved_alias).
    """,
    permission: "ai:write",
    scope: :project,
    input: Input,
    output: Alias,
    http: {:post, "/api/v1/projects/:project_id/ai/aliases"},
    risk: :write,
    toolset: :ai,
    undo: {:inverse, "ai_aliases.delete"},
    examples: [
      %{
        input: %{
          project_id: S.ids().project_id,
          slug: "smart",
          usage_description: "Strong reasoning, slow, use for multi-step analysis",
          requires: ["tools"]
        },
        output: S.example(%{mappings: []}),
        note: "a chat alias"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, v} <- Aliases.create(opts[:target].project_id, S.attrs(input)) do
      view = S.view(v)
      {:ok, view, Map.new([:slug, :kind, :requires], &{&1, [nil, Map.get(view, &1)]})}
    end
  end
end

defmodule Ket.Ops.AI.Aliases.Update do
  @moduledoc "Op `ai_aliases.update` (04 §6.2)."
  alias Ket.AI.Aliases
  alias Ket.Ops.AI.Alias
  alias Ket.Ops.AI.AliasSchemas, as: S
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AiAliasesUpdateInput",
      type: :object,
      properties:
        Map.merge(S.definition_input(), %{
          project_id: %Schema{type: :string, description: "Project id (`prj_...`)"},
          alias: S.ref(),
          slug: %Schema{
            type: :string,
            maxLength: 128,
            description: "rename (not reserved aliases)"
          }
        }),
      required: [:project_id, :alias],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "ai_aliases.update",
    summary: "Update an AI model alias",
    description: """
    Changes an alias's definition: slug (not default or ket.decider), kind, description, usage_description,
    requires, default_params, tags. A kind or requires change is refused while an environment's targets would no
    longer fit it; change those targets first. Reserved aliases can be described and given default params.
    """,
    permission: "ai:write",
    scope: :project,
    input: Input,
    output: Alias,
    http: {:patch, "/api/v1/projects/:project_id/ai/aliases/:alias"},
    risk: :write,
    toolset: :ai,
    undo: :none,
    examples: [
      %{
        input: %{project_id: S.ids().project_id, alias: "smart", tags: ["smart"]},
        output: S.example(),
        note: "retag"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, v, changes} <-
           Aliases.update(opts[:target].project_id, input.alias, S.attrs(input)),
         do: {:ok, S.view(v), changes}
  end
end

defmodule Ket.Ops.AI.Aliases.Delete do
  @moduledoc "Op `ai_aliases.delete` (04 §6.2)."
  alias Ket.AI.Aliases
  alias Ket.Ops.AI.Alias
  alias Ket.Ops.AI.AliasSchemas, as: S
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AiAliasesDeleteInput",
      type: :object,
      properties: %{
        project_id: %Schema{type: :string, description: "Project id (`prj_...`)"},
        alias: S.ref()
      },
      required: [:project_id, :alias],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "ai_aliases.delete",
    summary: "Delete an AI model alias",
    description: """
    Deletes an alias and its mapping in every environment; requests naming it then get unknown_model (404). The
    reserved aliases default and ket.decider cannot be deleted.
    """,
    permission: "ai:write",
    scope: :project,
    input: Input,
    output: Alias,
    http: {:delete, "/api/v1/projects/:project_id/ai/aliases/:alias"},
    risk: :destructive,
    toolset: :ai,
    confirm: :destructive,
    undo: :irreversible,
    examples: [
      %{
        input: %{project_id: S.ids().project_id, alias: "smart"},
        output: S.example(),
        note: "remove an alias"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, v} <- Aliases.delete(opts[:target].project_id, input.alias),
         do: {:ok, S.view(v), %{slug: [v.alias.slug, nil]}}
  end
end

defmodule Ket.Ops.AI.Aliases.SetTargets do
  @moduledoc "Op `ai_aliases.set_targets` (04 §6.2)."
  alias Ket.AI.Aliases
  alias Ket.Ops.AI.AliasSchemas, as: S
  alias Ket.Ops.AI.RuleSchemas
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AiAliasesSetTargetsInput",
      type: :object,
      properties: %{
        env_id: %Schema{type: :string, description: "Environment id (`env_...`)"},
        alias: S.ref(),
        targets: %Schema{
          type: :array,
          items: S.target(),
          maxItems: 50,
          description: "an empty list removes the alias from this environment"
        },
        strategy: S.strategy(),
        retry: S.retry(),
        total_timeout_ms: %Schema{type: :integer, minimum: 1000, maximum: 3_600_000},
        sticky: %Schema{type: :boolean},
        response_cache: S.response_cache(),
        on_client_abort: %Schema{type: :string, enum: ["cancel", "drain"]},
        on_client_abort_when: %Schema{
          type: :string,
          maxLength: 4096,
          description: "a KEX: drain when true, else cancel (04 §3.6)"
        }
      },
      required: [:env_id, :alias, :targets],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AiAliasesSetTargetsOutput",
      type: :object,
      properties: %{
        alias: %Schema{type: :string},
        mapping: %Schema{S.mapping() | nullable: true},
        warnings: %Schema{type: :array, items: %Schema{type: :string}}
      }
    })
  end

  use Ket.Op,
    name: "ai_aliases.set_targets",
    summary: "Set an AI alias's targets in an environment",
    description: """
    Maps an alias in one environment (04 §6.2): targets `{provider_id, upstream_model, weight 0-1000, priority (0 =
    first tier, later tiers are fallbacks), params_override, max_rpm}`, plus strategy, retry, total_timeout_ms,
    sticky, response_cache and on_client_abort. Each provider must be in the environment's effective set and not
    disabled; each model must serve the alias kind (catalog kind, adapter formats; a decision alias also takes chat
    models with json_schema) and have every required capability. Models the catalog does not know pass with a
    warning. Omitted settings keep their values; an empty targets list removes the mapping.
    """,
    permission: "ai:write",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:put, "/api/v1/environments/:env_id/ai/aliases/:alias/targets"},
    risk: :write,
    toolset: :ai,
    confirm: :production,
    undo: :none,
    examples: [
      %{
        input: %{
          env_id: S.ids().env_id,
          alias: "smart",
          targets: [
            %{provider_id: S.ids().provider_id, upstream_model: "anthropic/claude-sonnet-4.5"}
          ]
        },
        output: %{alias: "smart", mapping: S.mapping_example(), warnings: []},
        note: "one target"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    attrs =
      case S.attrs(input, [:on_client_abort_when]) do
        a when is_binary(input.on_client_abort_when) ->
          Map.put(a, :on_client_abort, %{"when" => input.on_client_abort_when})

        a ->
          a
      end

    with {:ok, {row, prev, warnings}} <-
           Aliases.set_targets(opts[:target].env_id, input.alias, attrs) do
      RuleSchemas.changed(
        actor,
        opts[:target].env_id,
        "alias_targets_set",
        nil,
        input.alias,
        "targets of alias #{input.alias} " <> if(row, do: "set", else: "removed")
      )

      {:ok, %{alias: input.alias, mapping: S.mapping_view(row), warnings: warnings},
       %{
         alias: [nil, input.alias],
         targets: [prev && prev.targets, row && row.targets]
       }}
    end
  end
end

defmodule Ket.Ops.AI.Aliases.Resolve do
  @moduledoc "Op `ai_aliases.resolve` (04 §2.2, §6.2): the targets a model name resolves to."
  alias Ket.AI.AbortPolicy
  alias Ket.AI.Snapshot
  alias Ket.Ops.AI.AliasSchemas, as: S
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AiAliasesResolveInput",
      type: :object,
      properties: %{
        env_id: %Schema{type: :string, description: "Environment id (`env_...`)"},
        model: %Schema{
          type: :string,
          maxLength: 512,
          description: "an alias slug, `<slug>/<model>`, or empty for default"
        }
      },
      required: [:env_id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AiAliasesResolveOutput",
      type: :object,
      properties: %{
        model: %Schema{type: :string},
        targets: %Schema{
          type: :array,
          items: %Schema{
            type: :object,
            properties: %{
              provider_id: %Schema{type: :string},
              provider_slug: %Schema{type: :string},
              upstream_model: %Schema{type: :string},
              kind: %Schema{type: :string},
              route_reason: %Schema{type: :string, enum: ["alias", "direct"]},
              alias: %Schema{type: :string, nullable: true},
              weight: %Schema{type: :integer, nullable: true},
              priority: %Schema{type: :integer, nullable: true},
              on_client_abort: %Schema{type: :string, enum: ["cancel", "drain", "when"]}
            }
          }
        }
      }
    })
  end

  use Ket.Op,
    name: "ai_aliases.resolve",
    summary: "Resolve an AI model name to its targets",
    description: """
    Shows what the proxy would call for a model name in this environment (04 §2.2): an alias's usable targets in
    fallback order (priority tier, then weight, then listed order; ket.decider without a mapping uses the catalog's
    cheapest json_schema model), or a direct `<slug>/<model>` name with its toggle. Errors as the proxy: unknown_model
    (404), model_not_allowed (403), no_healthy_target (503).
    """,
    permission: "ai:read",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/environments/:env_id/ai/route"},
    risk: :read,
    toolset: :ai,
    examples: [
      %{
        input: %{env_id: S.ids().env_id, model: "smart"},
        output: %{
          model: "smart",
          targets: [
            %{
              provider_id: S.ids().provider_id,
              provider_slug: "openrouter",
              upstream_model: "anthropic/claude-sonnet-4.5",
              kind: "chat",
              route_reason: "alias",
              alias: "smart",
              weight: 100,
              priority: 0,
              on_client_abort: "cancel"
            }
          ]
        },
        note: "an alias with one target"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    snap = Snapshot.get(opts[:target].env_id)

    with {:ok, targets} <- Snapshot.resolve(snap, input.model, :sk) do
      {:ok,
       %{
         model: input.model || "default",
         targets:
           Enum.map(targets, fn t ->
             %{
               provider_id: t.provider.id,
               provider_slug: t.provider.slug,
               upstream_model: t.upstream_model,
               kind: t[:kind] || :chat,
               route_reason: t[:route_reason] || :direct,
               alias: t[:alias],
               weight: t[:weight],
               priority: t[:priority],
               on_client_abort: AbortPolicy.label(t.on_client_abort)
             }
           end)
       }}
    end
  end
end
