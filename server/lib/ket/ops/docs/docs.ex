defmodule Ket.Ops.Docs.Schemas do
  @moduledoc false
  # the source and version fields every docs Op shares (30 §14.2)
  alias OpenApiSpex.Schema

  def org, do: %Schema{type: :string, description: "Org id (`org_...`)"}

  def source,
    do: %Schema{
      type: :string,
      enum: ["auto", "local", "remote"],
      description:
        "auto (default): the docs MCP when one is set and healthy, else the local tree; local: the docs this " <>
          "server holds; remote: the docs MCP only"
    }

  def version,
    do: %Schema{
      type: :string,
      pattern: "^([0-9]+\\.[0-9]+|latest|next)$",
      description: "release line `x.y` (remote only; default the remote's latest)"
    }

  def out_source,
    do: %Schema{
      type: :string,
      enum: ["local", "remote"],
      description: "where the answer came from"
    }

  def out_version,
    do: %Schema{type: :string, description: "release line of the docs that answered"}

  @doc false
  # the cast input as a plain map (Ket.Docs.Source reads optional keys with Access)
  def plain(input), do: Map.from_struct(input)
end

defmodule Ket.Ops.Docs.Search do
  @moduledoc "Op `docs.search` (07 §3.11, 30 §14.2): search the docs of the active source."
  alias Ket.Docs.Source
  alias Ket.Ops.Docs.Schemas
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Docs.Schemas

    OpenApiSpex.schema(%{
      title: "DocsSearchInput",
      type: :object,
      properties: %{
        org_id: Schemas.org(),
        query: %Schema{type: :string, minLength: 1, maxLength: 500, description: "search words"},
        limit: %Schema{
          type: :integer,
          minimum: 1,
          maximum: 20,
          description: "results (default 8)"
        },
        source: Schemas.source(),
        version: Schemas.version()
      },
      required: [:org_id, :query],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Docs.Schemas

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
              score: %Schema{type: :number},
              section: %Schema{type: :string, description: "heading anchor of the hit (remote)"},
              url: %Schema{
                type: :string,
                description: "the page on the docs site, when reachable"
              }
            }
          }
        },
        source: Schemas.out_source(),
        version: Schemas.out_version()
      }
    })
  end

  use Ket.Op,
    name: "docs.search",
    summary: "Search the Ket docs",
    description: """
    Full-text search over the Ket docs: guides, references (REST, MCP, script API, hooks), compliance and
    operations. Returns paths for `docs.read`. Use it before answering how-to questions about Ket. source auto reads
    the docs MCP the instance admin set (KET_DOCS_MCP) when it is healthy, else the docs this server holds (its
    release line, or a refreshed bundle of it); every answer names its source and version.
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
          ],
          source: "local",
          version: "1.0"
        },
        note: "find a guide"
      }
    ]

  @impl true
  def run(actor, input, _opts), do: Source.run(:search, Schemas.plain(input), actor == nil)
end

defmodule Ket.Ops.Docs.Read do
  @moduledoc "Op `docs.read` (07 §3.11, 30 §14.2): one docs page, optionally one section."
  alias Ket.Docs.Source
  alias Ket.Ops.Docs.Schemas
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Docs.Schemas

    OpenApiSpex.schema(%{
      title: "DocsReadInput",
      type: :object,
      properties: %{
        org_id: Schemas.org(),
        path: %Schema{
          type: :string,
          minLength: 1,
          maxLength: 300,
          description:
            "docs path from docs.search, docs.sections or llms.txt, e.g. `guides/connectors.md`"
        },
        section: %Schema{
          type: :string,
          maxLength: 200,
          description: "heading anchor (`set-one-up`) or text: only that section"
        },
        source: Schemas.source(),
        version: Schemas.version()
      },
      required: [:org_id, :path],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Docs.Schemas

    OpenApiSpex.schema(%{
      title: "DocsReadOutput",
      type: :object,
      properties: %{
        path: %Schema{type: :string},
        markdown: %Schema{type: :string},
        title: %Schema{type: :string, description: "page title (remote)"},
        url: %Schema{type: :string, description: "the page on the docs site, when reachable"},
        source: Schemas.out_source(),
        version: Schemas.out_version()
      }
    })
  end

  use Ket.Op,
    name: "docs.read",
    summary: "Read a Ket docs page",
    description: """
    The markdown of one docs page (a path from `docs.search`, `docs.sections` or `llms.txt`), or only the section
    under one heading. source auto reads the docs MCP the instance admin set when it is healthy, else the docs this
    server holds, which match its release line.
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
          markdown: "## Set one up\n\n1. `connectors.create` ...",
          source: "local",
          version: "1.0"
        },
        note: "one section"
      }
    ]

  @impl true
  def run(actor, input, _opts), do: Source.run(:read, Schemas.plain(input), actor == nil)
end

defmodule Ket.Ops.Docs.Sections do
  @moduledoc "Op `docs.sections` (30 §14.2): the docs nav tree of the active source."
  alias Ket.Docs.Source
  alias Ket.Ops.Docs.Schemas
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Docs.Schemas

    OpenApiSpex.schema(%{
      title: "DocsSectionsInput",
      type: :object,
      properties: %{
        org_id: Schemas.org(),
        path: %Schema{
          type: :string,
          maxLength: 300,
          description: "a folder or tab, e.g. `guides`; the root when absent"
        },
        source: Schemas.source(),
        version: Schemas.version()
      },
      required: [:org_id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Docs.Schemas

    OpenApiSpex.schema(%{
      title: "DocsSectionsOutput",
      type: :object,
      properties: %{
        path: %Schema{type: :string, description: "the folder listed (empty: the root)"},
        sections: %Schema{
          type: :array,
          description: "the entries under path, two levels deep",
          items: %Schema{
            type: :object,
            properties: %{
              path: %Schema{
                type: :string,
                description: "pass to docs.read (a file) or docs.sections"
              },
              title: %Schema{type: :string, description: "the page or folder title"},
              description: %Schema{
                type: :string,
                nullable: true,
                description: "its first paragraph, up to 200 characters"
              },
              children: %Schema{
                type: :array,
                items: %Schema{type: :object},
                description: "the next level, same shape"
              },
              more: %Schema{
                type: :boolean,
                description: "deeper entries: list them with this path"
              }
            }
          }
        },
        source: Schemas.out_source(),
        version: Schemas.out_version()
      }
    })
  end

  use Ket.Op,
    name: "docs.sections",
    summary: "Browse the Ket docs tree",
    description: """
    The docs navigation under a folder (the root when path is absent), two levels deep: each entry's path, title,
    one-line description and children; deeper folders say more (list them with their path). Use it to see what
    the docs cover before docs.search or docs.read. Same source rules as docs.search.
    """,
    permission: "mcp:connect",
    scope: :org,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/orgs/:org_id/docs/sections"},
    risk: :read,
    toolset: :docs,
    core: true,
    examples: [
      %{
        input: %{org_id: "org_01h455vb4pex5vsknk084sn02q", path: "guides"},
        output: %{
          path: "guides",
          sections: [
            %{
              path: "guides/connectors.md",
              title: "Connecting app databases",
              description: "Connectors let scripts read your own databases."
            },
            %{
              path: "guides/self-hosting",
              title: "Self-hosting",
              description: "Run Ket on your own machines.",
              children: [
                %{
                  path: "guides/self-hosting/docs.md",
                  title: "Docs on your instance",
                  description: "Every Ket instance serves its own docs."
                }
              ]
            }
          ],
          source: "local",
          version: "1.0"
        },
        note: "one folder"
      }
    ]

  @impl true
  def run(actor, input, _opts), do: Source.run(:sections, Schemas.plain(input), actor == nil)
end

defmodule Ket.Ops.Docs.ScriptApi do
  @moduledoc "Op `docs.script_api` (07 §3.11 `script_api_lookup`): one `@ket/script-types` symbol with its JSDoc."
  alias Ket.Docs.Source
  alias Ket.Ops.Docs.Schemas
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Docs.Schemas

    OpenApiSpex.schema(%{
      title: "DocsScriptApiInput",
      type: :object,
      properties: %{
        org_id: Schemas.org(),
        symbol: %Schema{
          type: :string,
          pattern: "^[A-Za-z_$][A-Za-z0-9_$.]*$",
          maxLength: 200,
          description: "a type, function or member, e.g. `KetEvent` or `utils.kv`"
        },
        source: Schemas.source(),
        version: Schemas.version()
      },
      required: [:org_id, :symbol],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Docs.Schemas

    OpenApiSpex.schema(%{
      title: "DocsScriptApiOutput",
      type: :object,
      properties: %{
        symbol: %Schema{type: :string},
        declaration: %Schema{type: :string, description: "the d.ts text with its JSDoc"},
        source: Schemas.out_source(),
        version: Schemas.out_version()
      }
    })
  end

  use Ket.Op,
    name: "docs.script_api",
    summary: "Look up a script API symbol",
    description: """
    One symbol of `@ket/script-types` (the script runtime's typed API): its declaration and JSDoc. The local source
    is this server version's; the whole file is the `ket://script-types/index.d.ts` MCP resource. Same source rules
    as docs.search.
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
          declaration: "/** Per-environment key-value store. */\nkv: KetKV;",
          source: "local",
          version: "1.0"
        },
        note: "a member"
      }
    ]

  @impl true
  def run(actor, input, _opts), do: Source.run(:script_api, Schemas.plain(input), actor == nil)
end
