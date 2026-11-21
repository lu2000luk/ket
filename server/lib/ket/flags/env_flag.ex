defmodule Ket.Flags.EnvFlag do
  @moduledoc """
  A flag as one environment sees it: the `flags` columns and that environment's `flag_env_states` columns in one flat
  struct, field names = the 05 §2.1 column names (`id` is the flag id, `updated_at` the state's). Top-level fields
  use atoms (`value_type`, `lifecycle`, `locality` are atoms); JSON columns (`variants`, `rules`, `default_serve`,
  `targets`, `prerequisites`, `enum_values`, `tags`, `value_schema`) hold string-keyed JSON.

  `locality` covers the flag's own rules and settings; a prerequisite's locality is not folded in (it changes
  when the prerequisite changes), the snapshot ORs it in. An environment without a state row (created after the
  flag's last change) gets the default state with `version` 0. A stored rule is `%{"id", "expr", "kir", "locality",
  "regex", "cohorts", "serve" | "rollout" + "split", "salt"?, "name"?, "description"?}` (`kir`/`regex`/`cohorts`
  as `Ket.Flags.Expr.compile/2` returns them).
  """

  @flag_fields [
    :id,
    :project_id,
    :key,
    :name,
    :description,
    :value_type,
    :variants,
    :value_schema,
    :enum_values,
    :branch_scope,
    :branch_priority,
    :salt,
    :lifecycle,
    :owner_member_id,
    :tags,
    :expires_on,
    :client_visible,
    :archived_at
  ]

  @state_fields [
    :env_id,
    :version,
    :enabled,
    :off_variant,
    :default_serve,
    :rules,
    :targets,
    :prerequisites,
    :bucket_by,
    :track_exposures,
    :hook_enabled,
    :allow_user_overrides,
    :allow_script_control,
    :locality,
    :updated_by,
    :updated_at
  ]

  defstruct @flag_fields ++ @state_fields

  @type t :: %__MODULE__{}

  @doc false
  def state_fields, do: @state_fields

  @doc false
  def new(flag, state),
    do:
      struct(__MODULE__, Map.merge(Map.take(flag, @flag_fields), Map.take(state, @state_fields)))
end
