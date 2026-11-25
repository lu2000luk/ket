defmodule Ket.Ops.Docs.Search do
  @moduledoc "Op `docs.search` (07 §3.11): BM25 over the markdown docs bundled with this release."
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "DocsSearchInput",
      type: :object,
      properties: %{
        org_id: %Schema{type: :string, description: "Org id (`org_...`)"},
        query: %Schema{type: :string, minLength: 1, maxLength: 500, description: "search words"},
        limit: %Schema{
          type: :integer,
          minimum: 1,
          maximum: 20,
          description: "results (default 8)"
        }
      },
      required: [:org_id, :query],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "DocsSearchOutput",
      type: :object,
      properties: %{
        results: %Schema{
          type: :array,
          items: %Schema{
            type: :object,
            properties: %{
              path: %Schema{type: :string, description: "pass to docs.read"},
              title: %Schema{type: :string},
              snippet: %Schema{type: :string},
              score: %Schema{type: :number}
            }
          }
        }
      }
    })
  end

  use Ket.Op,
    name: "docs.search",
    summary: "Search the Ket docs",
    description: """
    Full-text search (BM25) over the markdown docs bundled with this server version: guides, references (REST, MCP,
    script API, hooks), compliance and operations. Returns paths for `docs.read`. Use it before answering how-to
    questions about Ket.
    """,
    permission: "mcp:connect",
    scope: :org,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/orgs/:org_id/docs/search"},
    risk: :read,
    toolset: :docs,
    core: true,
    examples: [
      %{
        input: %{org_id: "org_01h455vb4pex5vsknk084sn02q", query: "connect a postgres database"},
        output: %{
          results: [
            %{
              path: "guides/connectors.md",
              title: "Connecting app databases",
              snippet: "Connectors let scripts read your own databases.",
              score: 4.2
            }
          ]
        },
        note: "find a guide"
      }
    ]

  @impl true
  def run(_actor, input, _opts),
    do: {:ok, %{results: Ket.Docs.search(input.query, input.limit || 8)}}
end

defmodule Ket.Ops.Docs.Read do
  @moduledoc "Op `docs.read` (07 §3.11): one bundled markdown file, optionally one section."
  alias Ket.Error
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "DocsReadInput",
      type: :object,
      properties: %{
        org_id: %Schema{type: :string, description: "Org id (`org_...`)"},
        path: %Schema{
          type: :string,
          minLength: 1,
          maxLength: 300,
          description: "docs path from docs.search or llms.txt, e.g. `guides/connectors.md`"
        },
        section: %Schema{
          type: :string,
          maxLength: 200,
          description: "heading anchor (`set-one-up`) or text: only that section"
        }
      },
      required: [:org_id, :path],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "DocsReadOutput",
      type: :object,
      properties: %{path: %Schema{type: :string}, markdown: %Schema{type: :string}}
    })
  end

  use Ket.Op,
    name: "docs.read",
    summary: "Read a Ket docs page",
    description: """
    The markdown of one bundled docs file (a path from `docs.search` or `llms.txt`), or only the section under one
    heading. The docs match this server's version.
    """,
    permission: "mcp:connect",
    scope: :org,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/orgs/:org_id/docs/read"},
    risk: :read,
    toolset: :docs,
    core: true,
    examples: [
      %{
        input: %{
          org_id: "org_01h455vb4pex5vsknk084sn02q",
          path: "guides/connectors.md",
          section: "set-one-up"
        },
        output: %{
          path: "guides/connectors.md",
          markdown: "## Set one up\n\n1. `connectors.create` ..."
        },
        note: "one section"
      }
    ]

  @impl true
  def run(_actor, input, _opts) do
    case Ket.Docs.read(input.path, input.section) do
      {:ok, md} -> {:ok, %{path: input.path, markdown: md}}
      {:error, :not_found} -> {:error, Error.new(:not_found, "no such docs page or section")}
    end
  end
end

defmodule Ket.Ops.Docs.ScriptApi do
  @moduledoc "Op `docs.script_api` (07 §3.11 `script_api_lookup`): one `@ket/script-types` symbol with its JSDoc."
  alias Ket.Error
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "DocsScriptApiInput",
      type: :object,
      properties: %{
        org_id: %Schema{type: :string, description: "Org id (`org_...`)"},
        symbol: %Schema{
          type: :string,
          pattern: "^[A-Za-z_$][A-Za-z0-9_$.]*$",
          maxLength: 200,
          description: "a type, function or member, e.g. `KetEvent` or `utils.kv`"
        }
      },
      required: [:org_id, :symbol],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "DocsScriptApiOutput",
      type: :object,
      properties: %{
        symbol: %Schema{type: :string},
        declaration: %Schema{type: :string, description: "the d.ts text with its JSDoc"}
      }
    })
  end

  use Ket.Op,
    name: "docs.script_api",
    summary: "Look up a script API symbol",
    description: """
    One symbol of `@ket/script-types` (the script runtime's typed API for this server version): its declaration and
    JSDoc. The whole file is the `ket://script-types/index.d.ts` MCP resource.
    """,
    permission: "mcp:connect",
    scope: :org,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/orgs/:org_id/docs/script-api"},
    risk: :read,
    toolset: :docs,
    core: true,
    examples: [
      %{
        input: %{org_id: "org_01h455vb4pex5vsknk084sn02q", symbol: "kv"},
        output: %{
          symbol: "kv",
          declaration: "/** Per-environment key-value store. */\nkv: KetKV;"
        },
        note: "a member"
      }
    ]

  @impl true
  def run(_actor, input, _opts) do
    case Ket.Docs.script_api(input.symbol) do
      {:ok, decl} ->
        {:ok, %{symbol: input.symbol, declaration: decl}}

      {:error, :not_found} ->
        {:error, Error.new(:not_found, "no such symbol in @ket/script-types")}
    end
  end
end
