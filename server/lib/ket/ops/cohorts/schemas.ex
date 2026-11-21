defmodule Ket.Ops.Cohorts.Cohort do
  @moduledoc false
  require OpenApiSpex
  alias OpenApiSpex.Schema

  OpenApiSpex.schema(%{
    title: "Cohort",
    type: :object,
    properties: %{
      id: %Schema{type: :string, description: "`coh_` id"},
      project_id: %Schema{type: :string},
      name: %Schema{type: :string},
      description: %Schema{type: :string, nullable: true},
      kind: %Schema{type: :string, enum: ["dynamic", "static"]},
      definition: %Schema{
        type: :object,
        description:
          "the stored definition; in lists a static one shows `id_count` instead of `ids`"
      },
      materializations: %Schema{
        type: :array,
        description:
          "per env (cohorts.get only): version, size, materialized_at, attempted_at, last_error",
        items: %Schema{type: :object}
      },
      created_at: %Schema{type: :string, format: :"date-time"},
      updated_at: %Schema{type: :string, format: :"date-time"}
    }
  })

  @fields [:id, :project_id, :name, :description, :kind, :definition]

  @doc false
  def render(c, full? \\ true) do
    out =
      c |> Map.take(@fields) |> Map.merge(%{created_at: c.inserted_at, updated_at: c.updated_at})

    if full?, do: out, else: %{out | definition: summary(c.definition)}
  end

  @doc false
  # an audit or list view: a static id list is summarized as its count
  def summary(%{"ids" => ids} = d), do: d |> Map.delete("ids") |> Map.put("id_count", length(ids))
  def summary(d), do: d

  @doc false
  def render_state(s),
    do: Map.take(s, [:env_id, :version, :size, :materialized_at, :attempted_at, :last_error])

  @doc false
  def definition_schema,
    do: %Schema{
      type: :object,
      description: """
      dynamic: {"match": "all"|"any", "rules": [rule, ...]} with rules {"scope": "user", "prop", "op", "value"}
      (a user property, any insight filter operator), {"scope": "cohort", "op": "in"|"nin", "value": "coh_..."}
      (nesting depth <= 3) or {"scope": "behavior", "event", "op": "gte"|"gt"|"lt"|"lte"|"eq", "value": count,
      "days": 1..1100} ("did event N times in the last D days"; lt 1 = did not do) or {"scope": "behavior",
      "event", "op": "first", "days"} (first did it in the last D days). static: {"id_type":
      "app_user_id"|"distinct_id", "ids": [...]} (up to 100000).
      """
    }

  @doc false
  def project_properties,
    do: %{
      project_id: %Schema{type: :string, description: "Project id (`prj_...`)"},
      id: %Schema{type: :string, description: "`coh_` id"}
    }
end
