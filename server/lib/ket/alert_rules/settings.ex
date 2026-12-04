defmodule Ket.AlertRules.Settings do
  @moduledoc """
  Alert settings of one scope (`alert_settings`, `als_`, 12 §4.4): `default_routes` (used by rules without
  routes) and `quiet_hours` (`{tz, days, from, to, mode: suppress | defer, except_severity}`), at org (project_id
  nil), project (env_id nil) or env level. The most specific level with a value wins for a rule.
  """
  use Ket.ID.Schema, prefix: "als"

  @type t :: %__MODULE__{}

  schema "alert_settings" do
    field :org_id, Ket.ID.Type, prefix: "org"
    field :project_id, Ket.ID.Type, prefix: "prj"
    field :env_id, Ket.ID.Type, prefix: "env"
    field :default_routes, Ket.Types.JSON, default: []
    field :quiet_hours, Ket.Types.JSON
    timestamps()
  end
end
