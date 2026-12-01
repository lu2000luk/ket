defmodule Ket.Ops.AI.CatalogModel do
  @moduledoc false
  require OpenApiSpex
  alias OpenApiSpex.Schema

  OpenApiSpex.schema(%{
    title: "AiCatalogModel",
    type: :object,
    description:
      "one model of a provider in the catalog (04 §6.1), with its direct access state here (OD-57)",
    properties: %{
      provider_id: %Schema{type: :string},
      provider_slug: %Schema{type: :string},
      upstream_model: %Schema{type: :string},
      model: %Schema{type: :string, description: "the direct name `<slug>/<upstream_model>`"},
      origin: %Schema{type: :string, enum: ["shipped", "sync", "override"]},
      overridden: %Schema{type: :boolean},
      effective_from: %Schema{type: :string, format: :"date-time", nullable: true},
      direct_access: %Schema{type: :boolean, description: "the effective direct access state"},
      direct_access_source: %Schema{
        type: :string,
        enum: ["explicit", "default"],
        description:
          "explicit: a per-model choice (ai_direct_models.set); default: follows get_default"
      },
      on_client_abort: %Schema{
        type: :string,
        enum: ["cancel", "drain", "when"],
        nullable: true,
        description: "when: a KEX policy, its source in ai_direct_models.list"
      },
      effort_levels: %Schema{
        type: :array,
        items: %Schema{type: :string, enum: ~w(none minimal low medium high xhigh max)},
        nullable: true,
        description:
          "the reasoning efforts the model takes, lowest first (data.effort_levels, else the param matrix); " <>
            "null: not known (any effort is sent) or efforts become thinking budgets"
      },
      default_effort: %Schema{
        type: :string,
        enum: ~w(none minimal low medium high xhigh max),
        nullable: true,
        description:
          "the effort the model uses when a request sets none (data.default_effort, else the matrix)"
      },
      data: %Schema{
        type: :object,
        additionalProperties: true,
        description:
          "kind, name, context_window, max_output, default_max_tokens, price_input, price_output, price_cache_read, " <>
            "price_cache_write_5m/1h/30m/12h (micro-USD per million tokens), price_request, price_image, " <>
            "price_audio_second_in/out, price_video_second, price_char_in, price_search_unit (micro-USD per unit), " <>
            "unit_prices, cache_mode, cache_min_tokens, max_documents, capabilities, effort_levels, default_effort, " <>
            "formats, " <>
            "max_tokens_param, drop_params, force_reasoning_effort (openai request params)"
      }
    }
  })

  @doc false
  def example(extra \\ %{}),
    do:
      Map.merge(
        %{
          provider_id: "prv_01h455vb4pex5vsknk084sn02q",
          provider_slug: "openrouter",
          upstream_model: "anthropic/claude-sonnet-4.5",
          model: "openrouter/anthropic/claude-sonnet-4.5",
          origin: "sync",
          overridden: false,
          effective_from: "2026-03-01T10:00:00.000Z",
          direct_access: false,
          direct_access_source: "default",
          on_client_abort: nil,
          effort_levels: nil,
          default_effort: nil,
          data: %{
            kind: "chat",
            context_window: 1_000_000,
            price_input: 3_000_000,
            price_output: 15_000_000,
            capabilities: ["json_schema", "tools", "vision"]
          }
        },
        extra
      )
end

defmodule Ket.Ops.AI.Catalog.List do
  @moduledoc "Op `ai_catalog.list` (04 §6.1, §18.1)."
  alias Ket.AI.Catalog
  alias Ket.Ops.AI.CatalogModel
  alias Ket.Ops.Page
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AiCatalogListInput",
      type: :object,
      properties:
        Map.merge(
          %{
            env_id: %Schema{type: :string, description: "Environment id (`env_...`)"},
            provider_id: %Schema{type: :string, description: "only this provider (`prv_...`)"},
            kind: %Schema{type: :string, enum: Catalog.kinds()},
            capability: %Schema{type: :string, enum: Catalog.capabilities()},
            q: %Schema{
              type: :string,
              maxLength: 200,
              description: "substring of the model id or name"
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
      title: "AiCatalogListOutput",
      type: :object,
      properties: %{
        models: %Schema{type: :array, items: CatalogModel},
        next: Page.next(),
        total: Page.total()
      }
    })
  end

  use Ket.Op,
    name: "ai_catalog.list",
    summary: "Browse the AI model catalog",
    description: """
    Lists the models of every provider this environment can use (04 §6.1): kind, context window, prices (integer
    micro-USD per million tokens, per-unit prices per unit), cache mode and capabilities, from the project's
    overrides, then the daily OpenRouter sync, then the shipped catalog; origin says which. direct_access is the
    effective state, direct_access_source says whether it is a per-model choice (ai_direct_models.set) or the
    default (ai_direct_models.get_default). Filters provider_id, kind, capability, q. Paged by the direct name,
    `limit` (default 50) and `after`; `total` counts the matches.
    """,
    permission: "ai:read",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/environments/:env_id/ai/catalog"},
    risk: :read,
    toolset: :ai,
    examples: [
      %{
        input: %{env_id: "env_01h455vb4pex5vsknk084sn02q", capability: "json_schema"},
        output: %{models: [CatalogModel.example()], next: nil, total: 1},
        note: "models with structured output"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    filters = Map.take(Ket.Op.params(input), [:provider_id, :kind, :capability, :q])
    rows = Catalog.browse(opts[:target].env_id, filters)

    with {:ok, {page, next}} <- Ket.Repo.Page.list(rows, & &1.model, input.limit, input.after),
         do: {:ok, %{models: page, next: next, total: length(rows)}}
  end
end

defmodule Ket.Ops.AI.Catalog.Get do
  @moduledoc "Op `ai_catalog.get` (04 §6.1)."
  alias Ket.AI.Catalog
  alias Ket.Ops.AI.CatalogModel
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AiCatalogGetInput",
      type: :object,
      properties: %{
        env_id: %Schema{type: :string, description: "Environment id (`env_...`)"},
        provider_id: %Schema{type: :string, description: "`prv_...`"},
        upstream_model: %Schema{type: :string, minLength: 1, maxLength: 256}
      },
      required: [:env_id, :provider_id, :upstream_model],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "ai_catalog.get",
    summary: "Get one AI catalog model",
    description: """
    Reads one model of a provider in this environment's catalog (04 §6.1), with overrides merged and its direct
    access state. not_found when the provider is not in the environment's effective set or no source lists the
    model (declare it with ai_catalog.override).
    """,
    permission: "ai:read",
    scope: :environment,
    input: Input,
    output: CatalogModel,
    http: {:get, "/api/v1/environments/:env_id/ai/catalog/model"},
    risk: :read,
    toolset: :ai,
    examples: [
      %{
        input: %{
          env_id: "env_01h455vb4pex5vsknk084sn02q",
          provider_id: "prv_01h455vb4pex5vsknk084sn02q",
          upstream_model: "anthropic/claude-sonnet-4.5"
        },
        output: CatalogModel.example(),
        note: "one model"
      }
    ]

  @impl true
  def run(_actor, input, opts),
    do: Catalog.get(opts[:target].env_id, input.provider_id, input.upstream_model)
end

defmodule Ket.Ops.AI.Catalog.Override do
  @moduledoc "Op `ai_catalog.override` (04 §6.1)."
  alias Ket.AI.Catalog
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AiCatalogOverrideInput",
      type: :object,
      properties: %{
        project_id: %Schema{type: :string, description: "Project id (`prj_...`)"},
        provider_id: %Schema{
          type: :string,
          description: "a provider of the project or its org (`prv_...`)"
        },
        upstream_model: %Schema{type: :string, minLength: 1, maxLength: 256},
        data: %Schema{
          type: :object,
          additionalProperties: true,
          description:
            "catalog fields to override (see ai_catalog.list data); null clears a field; replaces the previous override"
        },
        reset: %Schema{type: :boolean, description: "true removes the override"},
        merge: %Schema{
          type: :boolean,
          default: false,
          description:
            "true merges data into the existing override (its other fields stay) instead of replacing it"
        }
      },
      required: [:project_id, :provider_id, :upstream_model],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AiCatalogOverrideOutput",
      type: :object,
      properties: %{
        project_id: %Schema{type: :string},
        provider_id: %Schema{type: :string},
        upstream_model: %Schema{type: :string},
        data: %Schema{type: :object, additionalProperties: true, nullable: true},
        updated_at: %Schema{type: :string, format: :"date-time", nullable: true}
      }
    })
  end

  use Ket.Op,
    name: "ai_catalog.override",
    summary: "Override an AI catalog model",
    description: """
    Sets the project's override of one provider model (04 §6.1): fields such as kind, prices, context window,
    cache_mode and capabilities, merged over the synced or shipped row (null clears a field). A model no source
    lists, e.g. on a self-hosted or custom provider, is declared this way; aliases then check its kind and
    capabilities and the proxy prices it. reset: true removes the override; merge: true sets only the given fields
    and keeps the override's others.
    """,
    permission: "ai:admin",
    scope: :project,
    input: Input,
    output: Output,
    http: {:put, "/api/v1/projects/:project_id/ai/catalog/overrides"},
    risk: :write,
    toolset: :ai,
    undo: :none,
    examples: [
      %{
        input: %{
          project_id: "prj_01h455vb4pex5vsknk084sn02q",
          provider_id: "prv_01h455vb4pex5vsknk084sn02q",
          upstream_model: "llama-3.3-70b",
          data: %{
            kind: "chat",
            context_window: 131_072,
            price_input: 0,
            price_output: 0,
            capabilities: ["tools"]
          }
        },
        output: %{
          project_id: "prj_01h455vb4pex5vsknk084sn02q",
          provider_id: "prv_01h455vb4pex5vsknk084sn02q",
          upstream_model: "llama-3.3-70b",
          data: %{
            kind: "chat",
            context_window: 131_072,
            price_input: 0,
            price_output: 0,
            capabilities: ["tools"]
          },
          updated_at: "2026-03-01T10:00:00.000Z"
        },
        note: "declare a self-hosted model"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    data = if input.reset == true, do: nil, else: input.data || %{}
    pid = opts[:target].project_id

    with {:ok, {row, prev}} <-
           Catalog.override(pid, input.provider_id, input.upstream_model, data,
             merge: input.merge == true
           ) do
      {:ok,
       %{
         project_id: pid,
         provider_id: input.provider_id,
         upstream_model: input.upstream_model,
         data: row && row.data,
         updated_at: row && row.updated_at
       },
       %{
         model: [nil, "#{input.provider_id}/#{input.upstream_model}"],
         data: [prev && prev.data, row && row.data]
       }}
    end
  end
end

defmodule Ket.Ops.AI.Catalog.Sync do
  @moduledoc "Op `ai_catalog.sync` (04 §6.1)."
  alias Ket.AI.Catalog
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AiCatalogSyncInput",
      type: :object,
      properties: %{org_id: %Schema{type: :string, description: "Org id (`org_...`)"}},
      required: [:org_id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AiCatalogSyncOutput",
      type: :object,
      properties: %{
        source: %Schema{type: :string},
        models: %Schema{type: :integer, description: "models listed by the source"},
        changed: %Schema{type: :integer, description: "new or changed rows stored"},
        removed: %Schema{type: :integer, description: "models no longer listed"}
      }
    })
  end

  use Ket.Op,
    name: "ai_catalog.sync",
    summary: "Sync the AI model catalog now",
    description: """
    Runs the daily catalog sync now (04 §6.1): fetches OpenRouter's public models list, stores a new price version
    for every changed model (history kept, so past costs stay exact) and refreshes every environment. Refused with
    invalid_input when the install disables sync (KET_AI_CATALOG_SYNC=false, air-gapped); upstream_error when the
    source cannot be read, leaving the catalog as it was. The catalog is install-wide.
    """,
    permission: "ai:admin",
    scope: :org,
    input: Input,
    output: Output,
    http: {:post, "/api/v1/orgs/:org_id/ai/catalog/sync"},
    risk: :egress,
    toolset: :ai,
    undo: :none,
    examples: [
      %{
        input: %{org_id: "org_01h455vb4pex5vsknk084sn02q"},
        output: %{source: "openrouter", models: 412, changed: 3, removed: 0},
        note: "a sync with three price changes"
      }
    ]

  # the fetch runs outside the write transaction; called inside an outer one, run/3 fetches itself
  @impl true
  def prepare(_actor, _input, opts) do
    with {:ok, models} <- Catalog.fetch_sync(),
         do: {:ok, Keyword.put(opts, :models, models)}
  end

  @impl true
  def run(_actor, _input, opts) do
    with {:ok, models} <-
           if(opts[:models], do: {:ok, opts[:models]}, else: Catalog.fetch_sync()),
         do: Catalog.store("openrouter", models)
  end
end
