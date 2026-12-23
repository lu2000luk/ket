defmodule Ket.Ops.Insights.Sources do
  @moduledoc "Op `insights.sources` (12 §9.4, §9.5): the analytics sources a query's `source` can name."

  alias Ket.Actor
  alias Ket.Integrations.Imports
  alias Ket.Peering.Federated
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias OpenApiSpex.Schema

    OpenApiSpex.schema(%{
      title: "InsightsSourcesInput",
      type: :object,
      properties: %{env_id: %Schema{type: :string, description: "Environment id (`env_...`)"}},
      required: [:env_id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex
    alias OpenApiSpex.Schema

    OpenApiSpex.schema(%{
      title: "InsightsSourcesOutput",
      type: :object,
      properties: %{
        sources: %Schema{
          type: :array,
          items: %Schema{
            type: :object,
            properties: %{
              source: %Schema{
                type: :string,
                description:
                  "what a query's `source` takes: sdk, all, import:<kind>, int_... or peer:int_.../env_..."
              },
              name: %Schema{type: :string},
              kind: %Schema{
                type: :string,
                nullable: true,
                description: "integration kind (ket: another Ket instance); null for sdk and all"
              },
              aggregate_only: %Schema{
                type: :boolean,
                description: "only web analytics and trends work: no events, no users"
              },
              status: %Schema{
                type: :string,
                nullable: true,
                description: "of one install: ok, degraded, failing, disabled, ..."
              },
              primary: %Schema{
                type: :boolean,
                description: "what queries without `source` count"
              }
            },
            required: [:source, :name, :kind, :aggregate_only, :status, :primary]
          }
        }
      },
      required: [:sources]
    })
  end

  use Ket.Op,
    name: "insights.sources",
    summary: "Analytics sources",
    description: """
    The analytics sources of one environment that `insights.query` and `insights.web` take as `source`: Ket's SDK
    (`sdk`), everything (`all`), each analytics import kind (`import:umami`, ...) and each import (`int_...`; a
    disabled one too, its history stays), and each environment a connected Ket instance shares events of
    (`peer:int_.../env_...`, asked live by `insights.query` and saved insights; not by `insights.web`).
    `aggregate_only` sources (Plausible; Matomo while its Visits Log is off) answer web analytics and trends of the
    imported numbers only; other insights refuse them with `details.reason: "aggregate_only"`. `primary` is the
    environment's primary analytics source (`ingest.update_settings`).
    """,
    permission: "insights:read",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/environments/:env_id/analytics-sources"},
    risk: :read,
    toolset: :insights,
    examples: [
      %{
        input: %{env_id: "env_01h455vb4pex5vsknk084sn02q"},
        output: %{
          sources: [
            %{
              source: "sdk",
              name: "Ket SDK",
              kind: nil,
              aggregate_only: false,
              status: nil,
              primary: true
            },
            %{
              source: "import:plausible",
              name: "Plausible",
              kind: "plausible",
              aggregate_only: true,
              status: nil,
              primary: false
            },
            %{
              source: "int_01h455vb4pex5vsknk084sn02q",
              name: "Marketing site",
              kind: "plausible",
              aggregate_only: true,
              status: "ok",
              primary: false
            }
          ]
        },
        note: "an environment with one Plausible import"
      }
    ]

  @impl true
  def run(actor, _input, opts),
    do: {:ok, %{sources: Imports.sources(opts[:target]) ++ peers(actor, opts[:target])}}

  # who else shares data with this instance is not a peer's business, and it cannot query them
  defp peers(%Actor{kind: :peer}, _target), do: []
  defp peers(_actor, target), do: Federated.insight_sources(target)
end
