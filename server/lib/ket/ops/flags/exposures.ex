defmodule Ket.Ops.Flags.Exposures do
  @moduledoc "Op `flags.exposures` (05 §7.1): a flag's daily exposures per variant in one environment."

  alias Ket.Flags.Lifecycle
  alias Ket.Ops.Flags.Definition
  alias Ket.Ops.Insights.Query
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "FlagsExposuresInput",
      type: :object,
      properties: %{
        env_id: %Schema{type: :string, description: "Environment id (`env_...`)"},
        key: Definition.key_property(),
        days: %Schema{
          type: :integer,
          minimum: 1,
          maximum: 90,
          description: "how many days back, today included (default 30)"
        }
      },
      required: [:env_id, :key],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "FlagsExposuresOutput",
      type: :object,
      properties: %{
        days: %Schema{type: :integer},
        series: %Schema{
          type: :array,
          description: "one row per day and variant that had exposures, by day then variant",
          items: %Schema{
            type: :object,
            properties: %{
              day: %Schema{type: :string, format: :date},
              variant: %Schema{type: :string},
              units: %Schema{type: :integer, description: "distinct users exposed"},
              exposures: %Schema{type: :integer}
            }
          }
        }
      }
    })
  end

  use Ket.Op,
    name: "flags.exposures",
    summary: "A flag's daily exposures per variant",
    description: """
    Counts the $flag_exposure events of one flag in this environment per day and variant over the last days
    days (1..90, default 30, today included): units = distinct users exposed, exposures = exposure count (SDKs
    dedupe per user, flag and variant for an hour). Days without exposures are absent. A flag with exposure
    tracking off (remote config by default) has none.
    """,
    permission: "flags:read",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/environments/:env_id/flags/:key/exposures"},
    risk: :read,
    toolset: :flags,
    examples: [
      %{
        input: %{env_id: "env_01h455vb4pex5vsknk084sn02q", key: "new-checkout", days: 7},
        output: %{
          days: 7,
          series: [
            %{day: "2026-03-01", variant: "off", units: 120, exposures: 180},
            %{day: "2026-03-01", variant: "on", units: 118, exposures: 171}
          ]
        },
        note: "last week"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    days = input.days || 30
    o = Keyword.take(opts, [:conn, :now]) ++ [database: Query.database()]

    with {:ok, series} <- Lifecycle.exposures(opts[:target].env_id, input.key, days, o),
         do: {:ok, %{days: days, series: series}}
  end
end
