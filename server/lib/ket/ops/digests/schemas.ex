defmodule Ket.Ops.Digests.Item do
  @moduledoc false
  # the digests.* output shape (07 §8.3)
  require OpenApiSpex
  alias OpenApiSpex.Schema

  OpenApiSpex.schema(%{
    title: "Digest",
    type: :object,
    properties: %{
      id: %Schema{type: :string, description: "`dig_` id"},
      project_id: %Schema{type: :string},
      period_start: %Schema{type: :string, format: :"date-time"},
      period_end: %Schema{type: :string, format: :"date-time"},
      facts: %Schema{
        type: :object,
        additionalProperties: true,
        description:
          "the fact sheet: per env users, events, ai, crashes, changes, findings, feedback_topics"
      },
      narrative: %Schema{
        type: :string,
        description: "generated (number-validated) or the fact template"
      },
      validator: %Schema{
        type: :object,
        additionalProperties: true,
        description: "{source: model | template, attempts, checked, unmatched}"
      },
      delivered: %Schema{
        type: :object,
        additionalProperties: true,
        description: "{in_app: true, channels: [{type, ok, error?}]}"
      },
      inserted_at: %Schema{type: :string, format: :"date-time"}
    }
  })

  @doc false
  def example(over \\ %{}),
    do:
      Map.merge(
        %{
          id: "dig_01h455vb4pex5vsknk084sn02q",
          project_id: "prj_01h455vb4pex5vsknk084sn02q",
          period_start: "2026-11-16T00:00:00.000000Z",
          period_end: "2026-11-23T00:00:00.000000Z",
          facts: %{
            "envs" => [
              %{"env" => "prod", "users" => %{"dau_avg" => 1204, "wau" => 5310}}
            ]
          },
          narrative: "Users: average DAU 1204, WAU 5310.",
          validator: %{
            "source" => "model",
            "attempts" => 1,
            "checked" => 2,
            "unmatched" => []
          },
          delivered: %{"in_app" => true, "channels" => []},
          inserted_at: "2026-11-23T08:03:00.000000Z"
        },
        over
      )
end

defmodule Ket.Ops.Digests.Settings do
  @moduledoc false
  require OpenApiSpex
  alias OpenApiSpex.Schema

  OpenApiSpex.schema(%{
    title: "DigestSettings",
    type: :object,
    properties: %{
      enabled: %Schema{
        type: :boolean,
        description: "the weekly digest (Monday 08:00 project time)"
      },
      channels: %Schema{type: :array, items: %Schema{type: :object, additionalProperties: true}}
    }
  })

  @doc false
  def view(s), do: %{enabled: s["enabled"], channels: s["channels"]}
end

defmodule Ket.Ops.Digests.Reach do
  @moduledoc false
  # Project-wide insight data (digest fact sheets of every production env) and project-wide settings (notify,
  # channels) need the permission on every env of the project: an env-restricted key or grant passes project-scope
  # authz (authz.ex: a project resource is in reach of one of its envs) but must not read or redirect the others.

  alias Ket.Error

  @spec check(Ket.Actor.t(), String.t(), map()) :: :ok | {:error, Error.t()}
  def check(actor, perm, target) do
    reach_all? =
      target.project_id
      |> Ket.Tenancy.list_environments()
      |> Enum.all?(
        &Ket.Authz.can?(actor, perm, %{
          org_id: target.org_id,
          project_id: target.project_id,
          env_id: &1.id
        })
      )

    if reach_all?,
      do: :ok,
      else:
        {:error, Error.new(:forbidden, "#{perm} on every environment of the project is required")}
  end
end
