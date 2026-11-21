defmodule Ket.Ops.Computed.List do
  @moduledoc "Op `computed.list` (02 §15)."

  alias Ket.Ops.Computed.Definition
  alias Ket.Ops.Page
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "ComputedListInput",
      type: :object,
      properties:
        Map.put(Page.input(), :env_id, %Schema{
          type: :string,
          description: "Environment id (`env_...`)"
        }),
      required: [:env_id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "ComputedListOutput",
      type: :object,
      properties: %{
        definitions: %Schema{type: :array, items: Definition},
        next: Page.next()
      }
    })
  end

  use Ket.Op,
    name: "computed.list",
    summary: "List computed keys",
    description: """
    Lists the computed key definitions of the environment's project (key, scope, visibility, ttl, webhook), sorted by
    key, `limit` per page (default 50; pass `next` as `after`). Read a value with computed.get.
    """,
    permission: "computed:read",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/environments/:env_id/computed"},
    risk: :read,
    toolset: :computed,
    examples: [
      %{
        input: %{env_id: "env_01h455vb4pex5vsknk084sn02q"},
        output: %{
          definitions: [
            %{
              id: "cmp_01h455vb4pex5vsknk084sn02q",
              project_id: "prj_01h455vb4pex5vsknk084sn02q",
              key: "leaderboard",
              scope: "global",
              visibility: "public",
              ttl_seconds: nil,
              value_schema: nil,
              description: "top 10 players",
              webhook: false
            }
          ],
          next: nil
        },
        note: "every key"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, {defs, next}} <-
           Ket.Computed.page_definitions(opts[:target].project_id, Page.opts(input)),
         do: {:ok, %{definitions: Enum.map(defs, &Definition.render/1), next: next}}
  end
end
