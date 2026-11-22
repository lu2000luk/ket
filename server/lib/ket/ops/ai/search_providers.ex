defmodule Ket.Ops.AI.SearchProvider do
  @moduledoc false
  require OpenApiSpex
  alias Ket.AI.Search
  alias OpenApiSpex.Schema

  OpenApiSpex.schema(%{
    title: "AiSearchProvider",
    type: :object,
    description: "a search provider of the web plugin (04 §25.2); the apiKey is never shown",
    properties: %{
      project_id: %Schema{type: :string},
      slug: %Schema{type: :string},
      kind: %Schema{type: :string, enum: ["exa", "tavily", "brave", "serper", "searxng"]},
      base_url: %Schema{type: :string},
      has_key: %Schema{type: :boolean},
      price_micros: %Schema{type: :integer, description: "the cost of one search in USD micros"},
      max_results: %Schema{type: :integer, nullable: true},
      disabled: %Schema{type: :boolean},
      updated_at: %Schema{type: :string, format: :"date-time", nullable: true}
    }
  })

  @doc false
  def view(r, names \\ nil) do
    names = names || Search.key_names([r])

    %{
      project_id: r.project_id,
      slug: r.slug,
      kind: to_string(r.kind),
      base_url: r.base_url,
      has_key: r.api_key_secret_id != nil and Map.has_key?(names, r.api_key_secret_id),
      price_micros: r.price_micros || 0,
      max_results: (r.settings || %{})["max_results"],
      disabled: r.disabled_at != nil,
      updated_at: r.updated_at
    }
  end

  @doc false
  def example(extra \\ %{}),
    do:
      Map.merge(
        %{
          project_id: "prj_01h455vb4pex5vsknk084sn02q",
          slug: "exa",
          kind: "exa",
          base_url: "https://api.exa.ai",
          has_key: true,
          price_micros: 5_000,
          max_results: 5,
          disabled: false,
          updated_at: "2026-03-01T10:00:00.000Z"
        },
        extra
      )

  @doc false
  def slug, do: %Schema{type: :string, maxLength: 32, description: "the search provider's slug"}

  @doc false
  def fields,
    do: %{
      kind: %Schema{
        type: :string,
        enum: ["exa", "tavily", "brave", "serper", "searxng"],
        description: "the wire shape"
      },
      base_url: %Schema{
        type: :string,
        maxLength: 2048,
        description:
          "default per kind (exa, tavily, brave, serper); required for a self-hosted searxng"
      },
      api_key: %Schema{
        type: :string,
        maxLength: 4096,
        description:
          "write-only; stored as the project secret ai_search_<slug>_key in every environment"
      },
      api_key_secret: %Schema{
        type: :string,
        maxLength: 64,
        description:
          "use an existing project secret (name or sec_ id) instead, with per-environment values"
      },
      price_micros: %Schema{
        type: :integer,
        minimum: 0,
        maximum: 100_000_000,
        description:
          "what one search costs, USD micros (billed per request in the request's search cost)"
      },
      max_results: %Schema{type: :integer, minimum: 1, maximum: 20, description: "default 5"},
      disabled: %Schema{type: :boolean}
    }

  @doc false
  def attrs(input) do
    input
    |> Map.take([
      :slug,
      :kind,
      :base_url,
      :api_key,
      :api_key_secret,
      :price_micros,
      :disabled,
      :remove_key
    ])
    |> Map.reject(fn {_, v} -> v == nil end)
    |> then(fn a ->
      case Map.get(input, :max_results) do
        nil -> a
        n -> Map.put(a, :settings, %{"max_results" => n})
      end
    end)
  end
end

defmodule Ket.Ops.AI.SearchProviders.List do
  @moduledoc "Op `ai_search_providers.list` (04 §25.2)."
  alias Ket.AI.Search
  alias Ket.Ops.AI.SearchProvider
  alias Ket.Ops.Page
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AiSearchProvidersListInput",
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
      title: "AiSearchProvidersListOutput",
      type: :object,
      properties: %{
        search_providers: %Schema{type: :array, items: SearchProvider},
        next: Page.next()
      }
    })
  end

  use Ket.Op,
    name: "ai_search_providers.list",
    summary: "List AI search providers",
    description: """
    Lists the project's search providers, which the web plugin of the AI proxy uses when the target model has no
    native web search (04 §25.2): kind (exa, tavily, brave, serper, searxng), base URL, price per search, default
    result count, whether a key is set (never the key). Paged by slug, `limit` (default 50) and `after`.
    """,
    permission: "ai:read",
    scope: :project,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/projects/:project_id/ai/search-providers"},
    risk: :read,
    toolset: :ai,
    examples: [
      %{
        input: %{project_id: "prj_01h455vb4pex5vsknk084sn02q"},
        output: %{search_providers: [SearchProvider.example()], next: nil},
        note: "every search provider of the project"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    rows = Search.list(opts[:target].project_id)
    names = Search.key_names(rows)

    with {:ok, {page, next}} <- Ket.Repo.Page.list(rows, & &1.slug, input.limit, input.after),
         do:
           {:ok, %{search_providers: Enum.map(page, &SearchProvider.view(&1, names)), next: next}}
  end
end

defmodule Ket.Ops.AI.SearchProviders.Get do
  @moduledoc "Op `ai_search_providers.get` (04 §25.2)."
  alias Ket.AI.Search
  alias Ket.Ops.AI.SearchProvider
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AiSearchProvidersGetInput",
      type: :object,
      properties: %{
        project_id: %Schema{type: :string, description: "Project id (`prj_...`)"},
        slug: SearchProvider.slug()
      },
      required: [:project_id, :slug],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "ai_search_providers.get",
    summary: "Get an AI search provider",
    description:
      "Reads one search provider of the project's web plugin (04 §25.2), never its key.",
    permission: "ai:read",
    scope: :project,
    input: Input,
    output: SearchProvider,
    http: {:get, "/api/v1/projects/:project_id/ai/search-providers/:slug"},
    risk: :read,
    toolset: :ai,
    examples: [
      %{
        input: %{project_id: "prj_01h455vb4pex5vsknk084sn02q", slug: "exa"},
        output: SearchProvider.example(),
        note: "one provider"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, r} <- Search.get(opts[:target].project_id, input.slug),
         do: {:ok, SearchProvider.view(r)}
  end
end

defmodule Ket.Ops.AI.SearchProviders.Create do
  @moduledoc "Op `ai_search_providers.create` (04 §25.2)."
  alias Ket.AI.Search
  alias Ket.Ops.AI.SearchProvider
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AiSearchProvidersCreateInput",
      type: :object,
      properties:
        Map.merge(SearchProvider.fields(), %{
          project_id: %Schema{type: :string, description: "Project id (`prj_...`)"},
          slug: %Schema{
            type: :string,
            maxLength: 32,
            description:
              "`[a-z0-9][a-z0-9_-]{0,31}`, unique in the project; the web plugin's `engine` names it"
          }
        }),
      required: [:project_id, :slug, :kind],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "ai_search_providers.create",
    summary: "Create an AI search provider",
    description: """
    Adds a search provider to the project for the AI proxy's web plugin (04 §25.2), used when the target model has
    no native web search (or when a request's plugin names it as engine). kind picks the API shape: exa, tavily,
    brave, serper or a self-hosted searxng (base_url required, key optional). api_key is stored as the project
    secret ai_search_<slug>_key in every environment; api_key_secret uses an existing secret instead. price_micros
    is what one search costs, recorded per request. Searches follow the project's script egress policy.
    """,
    permission: "ai:admin",
    scope: :project,
    input: Input,
    output: SearchProvider,
    sensitive_inputs: [:api_key],
    http: {:post, "/api/v1/projects/:project_id/ai/search-providers"},
    risk: :write,
    toolset: :ai,
    undo: {:inverse, "ai_search_providers.delete"},
    examples: [
      %{
        input: %{
          project_id: "prj_01h455vb4pex5vsknk084sn02q",
          slug: "exa",
          kind: "exa",
          api_key: "exa-key",
          price_micros: 5_000
        },
        output: SearchProvider.example(),
        note: "an Exa account"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    with {:ok, r} <-
           Search.create(opts[:target].project_id, SearchProvider.attrs(input), by(actor)) do
      view = SearchProvider.view(r)
      {:ok, view, Map.new([:slug, :kind, :base_url, :has_key], &{&1, [nil, Map.get(view, &1)]})}
    end
  end

  @doc false
  def by(%Ket.Actor{kind: kind, id: id}), do: "#{kind}:#{id}"
end

defmodule Ket.Ops.AI.SearchProviders.Update do
  @moduledoc "Op `ai_search_providers.update` (04 §25.2)."
  alias Ket.AI.Search
  alias Ket.Ops.AI.SearchProvider
  alias Ket.Ops.AI.SearchProviders.Create
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AiSearchProvidersUpdateInput",
      type: :object,
      properties:
        Map.merge(SearchProvider.fields(), %{
          project_id: %Schema{type: :string, description: "Project id (`prj_...`)"},
          slug: SearchProvider.slug(),
          remove_key: %Schema{
            type: :boolean,
            description: "true drops the key (a keyless searxng)"
          }
        }),
      required: [:project_id, :slug],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "ai_search_providers.update",
    summary: "Update an AI search provider",
    description: """
    Changes a search provider of the web plugin (04 §25.2): kind, base_url, price_micros, max_results, disabled, or
    its key (api_key rotates the value in every environment, api_key_secret points at another secret, remove_key
    drops it). The slug cannot change; create a new provider instead.
    """,
    permission: "ai:admin",
    scope: :project,
    input: Input,
    output: SearchProvider,
    sensitive_inputs: [:api_key],
    http: {:patch, "/api/v1/projects/:project_id/ai/search-providers/:slug"},
    risk: :write,
    toolset: :ai,
    undo: :none,
    examples: [
      %{
        input: %{project_id: "prj_01h455vb4pex5vsknk084sn02q", slug: "exa", price_micros: 4_000},
        output: SearchProvider.example(%{price_micros: 4_000}),
        note: "new price"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    attrs = input |> SearchProvider.attrs() |> Map.delete(:slug)

    with {:ok, r, changes} <-
           Search.update(opts[:target].project_id, input.slug, attrs, Create.by(actor)),
         do: {:ok, SearchProvider.view(r), changes}
  end
end

defmodule Ket.Ops.AI.SearchProviders.Delete do
  @moduledoc "Op `ai_search_providers.delete` (04 §25.2)."
  alias Ket.AI.Search
  alias Ket.Ops.AI.SearchProvider

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AiSearchProvidersDeleteInput",
      type: :object,
      properties: %{
        project_id: %OpenApiSpex.Schema{type: :string, description: "Project id (`prj_...`)"},
        slug: SearchProvider.slug()
      },
      required: [:project_id, :slug],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "ai_search_providers.delete",
    summary: "Delete an AI search provider",
    description: """
    Deletes a search provider of the web plugin (04 §25.2) and its own key secret (ai_search_<slug>_key; a shared
    secret stays). Requests whose web plugin names it get invalid_input; others fall back to another provider.
    """,
    permission: "ai:admin",
    scope: :project,
    input: Input,
    output: SearchProvider,
    http: {:delete, "/api/v1/projects/:project_id/ai/search-providers/:slug"},
    risk: :destructive,
    toolset: :ai,
    confirm: :destructive,
    undo: :irreversible,
    examples: [
      %{
        input: %{project_id: "prj_01h455vb4pex5vsknk084sn02q", slug: "exa"},
        output: SearchProvider.example(%{has_key: false}),
        note: "retire a provider"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, r} <- Search.delete(opts[:target].project_id, input.slug),
         do: {:ok, SearchProvider.view(r, %{}), %{slug: [r.slug, nil]}}
  end
end

defmodule Ket.Ops.AI.SearchProviders.Test do
  @moduledoc "Op `ai_search_providers.test` (04 §25.2): the test button."
  alias Ket.AI.Search
  alias Ket.Ops.AI.SearchProvider
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AiSearchProvidersTestInput",
      type: :object,
      properties: %{
        env_id: %Schema{
          type: :string,
          description: "Environment id (`env_...`): whose key value to use"
        },
        slug: SearchProvider.slug()
      },
      required: [:env_id, :slug],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AiSearchProvidersTestOutput",
      type: :object,
      properties: %{
        ok: %Schema{type: :boolean},
        results: %Schema{
          type: :integer,
          description: "results returned for the query `ket` (at most 3)"
        },
        latency_ms: %Schema{type: :integer},
        error: %Schema{type: :string, nullable: true}
      }
    })
  end

  use Ket.Op,
    name: "ai_search_providers.test",
    summary: "Test an AI search provider",
    description: """
    Runs one search for `ket` (at most 3 results) on the provider with the key of this environment and returns ok,
    the result count and latency, never the results or the key. A failed search is still a successful call with ok
    false and the error (e.g. the provider's status, a timeout, or an egress-policy block).
    """,
    permission: "ai:admin",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:post, "/api/v1/environments/:env_id/ai/search-providers/:slug/test"},
    # :read so the network call runs outside a write transaction; models still need an approval
    risk: :read,
    confirm: :always,
    toolset: :ai,
    examples: [
      %{
        input: %{env_id: "env_01h455vb4pex5vsknk084sn02q", slug: "exa"},
        output: %{ok: true, results: 3, latency_ms: 240, error: nil},
        note: "check the production key"
      }
    ]

  @impl true
  def run(_actor, input, opts),
    do: Search.test(opts[:target].project_id, opts[:target].env_id, input.slug)
end
