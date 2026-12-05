defmodule Ket.Ops.Attribution.Run do
  @moduledoc false
  # the shared run and inputs of attribution.report, campaigns.report and landing_pages.report
  alias Ket.{Insights, Op, Tenancy}
  alias Ket.Ops.Insights.Query
  alias Ket.Query.Attribution
  alias OpenApiSpex.Schema

  @doc false
  def properties(extra \\ %{}),
    do:
      Attribution.properties()
      |> Map.merge(extra)
      |> Map.merge(%{
        env_id: %Schema{type: :string, description: "Environment id (`env_...`)"},
        refresh: %Schema{
          type: :boolean,
          nullable: true,
          description: "Skip the result cache read and store the new result (default false)"
        }
      })

  @doc false
  def run(kind, actor, input, opts, shape_keys) do
    target = opts[:target]
    params = input |> Op.params() |> Map.drop([:env_id, :refresh])
    {shape, query} = Map.split(params, shape_keys)

    Insights.attribution(
      kind,
      query,
      # `:canon_fn`: tests migrate their own function name
      Keyword.merge(Keyword.take(opts, [:conn, :canon_fn]),
        cache: if(input.refresh, do: :refresh, else: true),
        group_types: Ket.Groups.type_indexes(target.project_id),
        config_version: target.env.config_version,
        env_id: target.env_id,
        timezone: Tenancy.get_project(target.project_id).timezone,
        database: Query.database(),
        request_id: actor.request_id
      ) ++ Enum.to_list(shape)
    )
  end
end
