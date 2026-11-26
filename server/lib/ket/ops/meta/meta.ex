defmodule Ket.Ops.Meta.Search do
  @moduledoc "Op `ops.search` (07 §2.4): find tools by intent among the ones the caller's token reaches."
  alias Ket.Ops.Catalog
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "OpsSearchInput",
      type: :object,
      properties: %{
        org_id: %Schema{type: :string, description: "Org id (`org_...`)"},
        query: %Schema{
          type: :string,
          minLength: 1,
          maxLength: 500,
          description: "what you want to do"
        },
        toolset: %Schema{
          type: :string,
          maxLength: 64,
          description: "only this toolset, e.g. `flags`"
        },
        limit: %Schema{
          type: :integer,
          minimum: 1,
          maximum: 20,
          description: "results (default 10)"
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
      title: "OpsSearchOutput",
      type: :object,
      properties: %{
        results: %Schema{
          type: :array,
          items: %Schema{
            type: :object,
            properties: %{
              name: %Schema{
                type: :string,
                description: "tool name (call it, or pass to ops.describe)"
              },
              title: %Schema{type: :string},
              summary: %Schema{type: :string},
              risk: %Schema{type: :string},
              toolset: %Schema{type: :string}
            }
          }
        }
      }
    })
  end

  use Ket.Op,
    name: "ops.search",
    summary: "Search Ket's tools",
    description: """
    Finds Ket operations (tools) by what they do, among those your token's scopes reach: BM25 over tool names,
    summaries and descriptions. Use it when the tool you need is not in your loaded list, then `ops.describe` for its
    input schema and `ops.call` to run it.
    """,
    permission: "mcp:connect",
    scope: :org,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/orgs/:org_id/ops/search"},
    risk: :read,
    toolset: :meta,
    core: true,
    examples: [
      %{
        input: %{org_id: "org_01h455vb4pex5vsknk084sn02q", query: "roll out a feature flag"},
        output: %{
          results: [
            %{
              name: "flags_set_state",
              title: "Set a flag's state in one environment",
              summary: "Set a flag's state in one environment",
              risk: "write",
              toolset: "flags"
            }
          ]
        },
        note: "find the flag tools"
      }
    ]

  @impl true
  def run(actor, input, _opts),
    do: {:ok, %{results: Catalog.search(actor, input.query, input.toolset, input.limit || 10)}}
end

defmodule Ket.Ops.Meta.Describe do
  @moduledoc "Op `ops.describe` (07 §2.4): one tool's full description, schemas and examples."
  alias Ket.Error
  alias Ket.Ops.Catalog
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "OpsDescribeInput",
      type: :object,
      properties: %{
        org_id: %Schema{type: :string, description: "Org id (`org_...`)"},
        name: %Schema{
          type: :string,
          maxLength: 128,
          description: "tool name (`flags_list`) or op name (`flags.list`)"
        }
      },
      required: [:org_id, :name],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "OpsDescribeOutput",
      type: :object,
      properties: %{
        name: %Schema{type: :string},
        op: %Schema{type: :string},
        title: %Schema{type: :string},
        description: %Schema{type: :string},
        input_schema: %Schema{type: :object, description: "JSON Schema of the input"},
        output_schema: %Schema{type: :object, nullable: true},
        examples: %Schema{type: :array, items: %Schema{type: :object}},
        risk: %Schema{type: :string},
        confirm: %Schema{type: :string},
        permission: %Schema{type: :string},
        toolset: %Schema{type: :string}
      }
    })
  end

  use Ket.Op,
    name: "ops.describe",
    summary: "Describe a Ket tool",
    description: """
    The full description, JSON Schema input and output, examples, risk, confirmation policy and permission of one
    tool (by tool or op name), so it can be called directly or through `ops.call`.
    """,
    permission: "mcp:connect",
    scope: :org,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/orgs/:org_id/ops/describe"},
    risk: :read,
    toolset: :meta,
    core: true,
    examples: [
      %{
        input: %{org_id: "org_01h455vb4pex5vsknk084sn02q", name: "projects_list"},
        output: %{
          name: "projects_list",
          op: "projects.list",
          title: "List the projects of an organization",
          description: "List the projects of an organization. ...",
          input_schema: %{type: "object", properties: %{}},
          output_schema: nil,
          examples: [%{input: %{org_id: "org_01h455vb4pex5vsknk084sn02q"}, note: "one project"}],
          risk: "read",
          confirm: "never",
          permission: "projects:read",
          toolset: "projects"
        },
        note: "a list tool"
      }
    ]

  @impl true
  def run(_actor, input, _opts) do
    case Catalog.fetch(input.name) do
      {:ok, tool, op} ->
        {:ok,
         %{
           name: tool["name"],
           op: op.name,
           title: tool["title"],
           description: tool["description"],
           input_schema: tool["inputSchema"],
           output_schema: tool["outputSchema"],
           examples: Enum.map(op.examples, &Catalog.json(Map.take(&1, [:input, :note]))),
           risk: to_string(op.risk),
           confirm: to_string(op.confirm),
           permission: op.permission,
           toolset: to_string(op.toolset)
         }}

      :error ->
        {:error, Error.new(:not_found, "no tool named #{inspect(input.name)}")}
    end
  end
end

defmodule Ket.Ops.Meta.Call do
  @moduledoc """
  Op `ops.call` (07 §2.4): runs another tool by name, for clients that load only a few tools. The inner call is
  authorized, confirmation-gated and audited as if called directly (`Ket.Ops.run/4` with the same actor).
  """
  alias Ket.Error
  alias Ket.Ops.Catalog
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "OpsCallInput",
      type: :object,
      properties: %{
        org_id: %Schema{type: :string, description: "Org id (`org_...`)"},
        name: %Schema{
          type: :string,
          maxLength: 128,
          description: "tool name (`flags_list`) or op name"
        },
        input: %Schema{type: :object, description: "the tool's input (see ops.describe)"},
        dry_run: %Schema{type: :boolean, description: "for tools that support it: simulate only"}
      },
      required: [:org_id, :name],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "OpsCallOutput",
      type: :object,
      properties: %{
        op: %Schema{type: :string},
        result: %Schema{description: "the tool's output"}
      }
    })
  end

  use Ket.Op,
    name: "ops.call",
    summary: "Call a Ket tool by name",
    description: """
    Runs any tool your token reaches by name with its input (see `ops.describe`): validated against the tool's schema
    first (`invalid_input` lists JSON-pointer paths to fix), then authorized, confirmation-gated and audited exactly
    as a direct call. `org_id` (and `env_id` for a single-environment token) default from the token.
    """,
    permission: "mcp:connect",
    scope: :org,
    input: Input,
    output: Output,
    http: {:post, "/api/v1/orgs/:org_id/ops/call"},
    risk: :read,
    toolset: :meta,
    core: true,
    examples: [
      %{
        input: %{
          org_id: "org_01h455vb4pex5vsknk084sn02q",
          name: "projects_list",
          input: %{limit: 10}
        },
        output: %{op: "projects.list", result: %{projects: [], next: nil}},
        note: "call a list tool"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    with {:ok, _tool, op} <- tool(input.name),
         :ok <- reachable(actor, op) do
      args =
        (input.input || %{})
        |> Catalog.json()
        |> then(&if(input.dry_run != nil, do: Map.put(&1, "dry_run", input.dry_run), else: &1))
        |> then(&Catalog.defaults(op, actor, &1))

      with {:ok, result} <-
             Ket.Ops.run(op.name, actor, args, Keyword.take(opts, [:ip, :user_agent, :proposal])),
           do: {:ok, %{op: op.name, result: result}}
    end
  end

  defp tool(name) do
    case Catalog.fetch(name) do
      {:ok, _, %{name: "ops.call"}} ->
        {:error, Error.new(:invalid_input, "ops.call cannot call itself")}

      {:ok, _, _} = ok ->
        ok

      :error ->
        {:error, Error.new(:not_found, "no tool named #{inspect(name)}")}
    end
  end

  defp reachable(actor, op) do
    if Catalog.visible?(actor, op),
      do: :ok,
      else:
        {:error,
         Error.new(:forbidden, "the token's scopes do not cover #{op.permission}", %{
           permission: op.permission,
           scope: op.permission
         })}
  end
end
