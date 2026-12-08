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
      key: %Schema{
        type: :string,
        nullable: true,
        description:
          "`$cohort_key` and the cohorts.entered/left hook key; `$...` = built-in lifecycle"
      },
      emit_events: %Schema{type: :boolean, description: "emits $cohort_entered / $cohort_exited"},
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

  @fields [:id, :project_id, :name, :description, :kind, :key, :emit_events, :definition]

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
      "event", "op": "first", "days"} (first did it in the last D days) or {"scope": "behavior", "event", "op":
      "first_seen_within", "within_days"} or {"scope": "activity", "op": "gte"|..., "value": active days, "days",
      "offset_days"} (distinct days with any event in the D days ending offset_days ago) or {"scope": "activity",
      "op": "first", "days"} (first seen in the last D days). static: {"id_type":
      "app_user_id"|"distinct_id", "ids": [...]} (up to 100000).
      """
    }

  @doc false
  def flag_properties,
    do: %{
      key: %Schema{
        type: :string,
        pattern: "^[A-Za-z0-9][A-Za-z0-9_.-]{0,99}$",
        description: "unique in the project: $cohort_key and the cohorts.entered/left hook key"
      },
      emit_events: %Schema{
        type: :boolean,
        description:
          "emit $cohort_entered / $cohort_exited events ($cohort, $cohort_key) for users who enter or leave"
      }
    }

  @doc false
  def project_properties,
    do: %{
      project_id: %Schema{type: :string, description: "Project id (`prj_...`)"},
      id: %Schema{type: :string, description: "`coh_` id"}
    }
end
