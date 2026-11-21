defmodule Ket.Ops.Insights.ReleaseAdoption do
  @moduledoc "Op `insights.release_adoption` (02 §3.3): share of active users per `app_version` per bucket."

  alias Ket.{Insights, Op, Tenancy}
  alias Ket.Ops.Insights.Query
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias OpenApiSpex.Schema

    @web Ket.Query.Web.schema()

    OpenApiSpex.schema(%{
      title: "InsightsReleaseAdoptionInput",
      type: :object,
      properties:
        @web.properties
        |> Map.take([
          :date_range,
          :interval,
          :filters,
          :path_prefix,
          :exclude_bots,
          :bots,
          :exclude_test_accounts,
          :limit
        ])
        |> Map.merge(%{
          env_id: %Schema{type: :string, description: "Environment id (`env_...`)"},
          refresh: %Schema{type: :boolean, nullable: true}
        }),
      required: [:env_id, :date_range],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "InsightsReleaseAdoptionOutput",
      type: :object,
      properties: %{
        kind: %Schema{type: :string},
        interval: %Schema{type: :string},
        timezone: %Schema{type: :string},
        versions: %Schema{type: :array, items: %Schema{type: :string}},
        buckets: %Schema{type: :array, items: %Schema{type: :object}},
        meta: %Schema{type: :object}
      },
      required: [:kind, :versions, :buckets, :meta]
    })
  end

  use Ket.Op,
    name: "insights.release_adoption",
    summary: "Release adoption",
    description: """
    Share of active users per `app_version` per `interval` bucket (default day) over `date_range`: each merged
    user counts once per bucket, with the version of their last event in it; users whose events carry no
    `app_version` are left out. The top `limit` versions (default 10) by user-buckets are listed, the rest are
    `$other`. `buckets[].versions[]` has `users` and `share` (of the bucket's users). Takes `filters`,
    `path_prefix`, `bots` and `exclude_test_accounts` like `insights.web`; `refresh` skips the cache.
    """,
    permission: "insights:read",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:post, "/api/v1/environments/:env_id/release_adoption"},
    risk: :read,
    toolset: :insights,
    examples: [
      %{
        input: %{env_id: "env_01h455vb4pex5vsknk084sn02q", date_range: %{from: "-30d"}},
        output: %{
          kind: "release_adoption",
          interval: "day",
          timezone: "UTC",
          versions: ["2.1.0", "2.0.0"],
          buckets: [
            %{
              bucket: "2026-03-01T00:00:00Z",
              ts: 1_772_323_200,
              users: 10,
              versions: [
                %{version: "2.1.0", users: 7, share: 0.7},
                %{version: "2.0.0", users: 3, share: 0.3}
              ]
            }
          ],
          meta: %{query_ms: 42, rows_read: 10_000, cached: false}
        },
        note: "daily adoption, last 30 days"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    target = opts[:target]

    Insights.release_adoption(
      input |> Op.params() |> Map.drop([:env_id, :refresh]),
      Keyword.merge(Keyword.take(opts, [:conn, :canon_fn]),
        cache: if(input.refresh, do: :refresh, else: true),
        config_version: target.env.config_version,
        env_id: target.env_id,
        timezone: Tenancy.get_project(target.project_id).timezone,
        group_types: Ket.Groups.type_indexes(target.project_id),
        database: Query.database(),
        request_id: actor.request_id
      )
    )
  end
end
