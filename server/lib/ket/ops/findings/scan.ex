defmodule Ket.Ops.Findings.Scan do
  @moduledoc "Op `findings.scan` (07 §8.2): run the anomaly scan of an environment now."

  alias Ket.Agent.{Anomalies, Findings}
  alias Ket.Error
  alias Ket.Ops.Findings.Item
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "FindingsScanInput",
      type: :object,
      properties: %{
        env_id: %Schema{type: :string, description: "Environment id (`env_...`)"},
        daily: %Schema{
          type: :boolean,
          description: "also scan the daily families (daily active users); default false"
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
      title: "FindingsScanResult",
      type: :object,
      properties: %{findings: %Schema{type: :array, items: Item}}
    })
  end

  use Ket.Op,
    name: "findings.scan",
    summary: "Run the anomaly scan now",
    description: """
    Runs the anomaly scan of an environment now (it also runs by itself at :07 every hour where anomaly detection
    is on) and returns the findings it recorded or updated. Checks the last complete hour (and, with daily, the last
    UTC day) against the same window of the previous 6 weeks; an anomaly needs |z| >= 5, a change of at least 30%
    and a volume of at least 50. Runs even where detection is off. One ClickHouse query per metric family.
    """,
    permission: "insights:write",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:post, "/api/v1/environments/:env_id/findings/scan"},
    # sends finding notifications to the project's channels
    risk: :egress,
    toolset: :insights,
    examples: [
      %{
        input: %{env_id: "env_01h455vb4pex5vsknk084sn02q"},
        output: %{findings: [Item.example()]},
        note: "one anomaly found"
      }
    ]

  # ClickHouse and the summary model calls run outside the write transaction
  @impl true
  def prepare(_actor, input, opts), do: {:ok, Keyword.put(opts, :scanned, scan(input, opts))}

  @impl true
  def run(_actor, input, opts) do
    case opts[:scanned] || scan(input, opts) do
      {:ok, found} ->
        {:ok, %{findings: Enum.map(found, &Findings.view/1)},
         %{findings: Enum.map(found, & &1.id)}}

      {:error, e} ->
        {:error, Error.ch_unavailable(__MODULE__, e)}
    end
  end

  defp scan(input, opts) do
    env = Ket.Tenancy.get_environment(opts[:target].env_id)

    Anomalies.scan(
      env,
      Keyword.take(opts, [:conn, :database, :now]) ++ [daily: input.daily == true]
    )
  end
end
