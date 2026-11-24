defmodule Ket.Ops.Releases.Health do
  @moduledoc "Op `release_health.get` (06 §2.7.4): crash-free sessions and users and adoption per release."

  alias Ket.Crashes.ReleaseHealth
  alias Ket.Ops.Insights.Query
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "ReleaseHealthGetInput",
      type: :object,
      properties: %{
        env_id: %Schema{type: :string, description: "Environment id (`env_...`)"},
        from: %Schema{
          type: :string,
          format: :date,
          description: "first day (UTC), default 6 days before to"
        },
        to: %Schema{type: :string, format: :date, description: "last day (UTC), default today"},
        release: %Schema{type: :string, maxLength: 200},
        client_id: %Schema{type: :string, maxLength: 64, description: "`cli_` id"},
        exact: %Schema{
          type: :boolean,
          description: "uniqExact on raw sessions; ranges of at most 7 days"
        },
        limit: %Schema{
          type: :integer,
          minimum: 1,
          maximum: 200,
          description: "releases, default 50"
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
      title: "ReleaseHealthGetOutput",
      type: :object,
      properties: %{
        from: %Schema{type: :string, format: :date},
        to: %Schema{type: :string, format: :date},
        approximate: %Schema{type: :boolean, description: "uniq sketches (about 1-2 % error)"},
        releases: %Schema{
          type: :array,
          items: %Schema{
            type: :object,
            properties: %{
              release: %Schema{type: :string},
              sessions: %Schema{type: :integer},
              errored_sessions: %Schema{type: :integer},
              abnormal_sessions: %Schema{type: :integer},
              crashed_sessions: %Schema{type: :integer},
              users: %Schema{type: :integer},
              crashed_users: %Schema{type: :integer},
              crash_free_sessions: %Schema{type: :number, nullable: true, description: "0..1"},
              crash_free_users: %Schema{type: :number, nullable: true, description: "0..1"},
              adoption: %Schema{
                type: :number,
                description: "share of the env's sessions in the last 24 h"
              }
            }
          }
        }
      }
    })
  end

  use Ket.Op,
    name: "release_health.get",
    summary: "Release health: crash-free sessions and users",
    description: """
    Per release over a day range (default the last 7 days): sessions, errored, abnormal and crashed sessions,
    users and crashed users, crash-free sessions and users (0..1, null without sessions) and adoption (the
    release's share of the environment's sessions in the last 24 h), most sessions first. Values are approximate
    (approximate: true, about 1-2 %) unless exact: true, allowed for ranges up to 7 days. Sessions come from the SDKs'
    session items (Ket and Sentry SDKs). Filter by release or client_id.
    """,
    permission: "releases:read",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/environments/:env_id/release-health"},
    risk: :read,
    toolset: :crashes,
    examples: [
      %{
        input: %{env_id: "env_01h455vb4pex5vsknk084sn02q", release: "web@1.4.3"},
        output: %{
          from: "2026-11-15",
          to: "2026-11-21",
          approximate: true,
          releases: [
            %{
              release: "web@1.4.3",
              sessions: 1200,
              errored_sessions: 40,
              abnormal_sessions: 2,
              crashed_sessions: 12,
              users: 800,
              crashed_users: 10,
              crash_free_sessions: 0.99,
              crash_free_users: 0.9875,
              adoption: 0.62
            }
          ]
        },
        note: "one release's health"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    params = Ket.Op.params(input)

    ReleaseHealth.get(
      opts[:target].env_id,
      params,
      [database: Query.database()] ++ Keyword.take(opts, [:conn])
    )
  end
end
