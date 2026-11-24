defmodule Ket.Ops.Issues.Trends do
  @moduledoc "Op `issues.trends` (added #103, 06 §2.13): occurrence counts per issue and hour or day, for sparklines."

  alias Ket.Crashes.Occurrences
  alias Ket.Ops.Insights.Query
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "IssuesTrendsInput",
      type: :object,
      properties: %{
        env_id: %Schema{type: :string, description: "Environment id (`env_...`)"},
        ids: %Schema{
          type: :array,
          items: %Schema{type: :string, maxLength: 64},
          minItems: 1,
          maxItems: 200,
          description: "`iss_` ids"
        },
        period: %Schema{
          type: :string,
          enum: ~w(24h 14d),
          description: "24h: 24 hourly buckets (default); 14d: 14 UTC days"
        }
      },
      required: [:env_id, :ids],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "IssuesTrendsOutput",
      type: :object,
      properties: %{
        period: %Schema{type: :string, enum: ~w(24h 14d)},
        buckets: %Schema{
          type: :array,
          items: %Schema{type: :string, format: :"date-time"},
          description: "bucket starts, oldest first, the current one last"
        },
        issues: %Schema{
          type: :array,
          items: %Schema{
            type: :object,
            properties: %{
              id: %Schema{type: :string},
              counts: %Schema{
                type: :array,
                items: %Schema{type: :integer},
                description: "occurrences per bucket"
              }
            }
          }
        }
      }
    })
  end

  use Ket.Op,
    name: "issues.trends",
    summary: "Occurrence trends of crash issues",
    description: """
    Occurrence counts of up to 200 crash issues per bucket, for the issue list sparkline: period 24h (24 hourly
    buckets, the current hour last, default) or 14d (14 UTC days, today last). Every requested id is returned with one
    count per bucket, zeros included; ids of other environments count nothing. Counts are exact (ClickHouse); issues
    merged into an issue keep their older occurrences under their own id.
    """,
    permission: "issues:read",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:post, "/api/v1/environments/:env_id/issues/trends"},
    risk: :read,
    toolset: :crashes,
    examples: [
      %{
        input: %{
          env_id: "env_01h455vb4pex5vsknk084sn02q",
          ids: ["iss_01h455vb4pex5vsknk084sn02q"],
          period: "24h"
        },
        output: %{
          period: "24h",
          buckets: ["2026-11-21T08:00:00Z", "2026-11-21T09:00:00Z"],
          issues: [%{id: "iss_01h455vb4pex5vsknk084sn02q", counts: [3, 5]}]
        },
        note: "hourly counts (shortened to two buckets)"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    period = input.period || "24h"
    ids = Enum.uniq(input.ids)
    ch = [database: Query.database()] ++ Keyword.take(opts, [:conn])

    with {:ok, %{buckets: b, series: s}} <-
           Occurrences.issue_trends(opts[:target].env_id, ids, period, ch) do
      {:ok, %{period: period, buckets: b, issues: Enum.map(ids, &%{id: &1, counts: s[&1]})}}
    end
  end
end
