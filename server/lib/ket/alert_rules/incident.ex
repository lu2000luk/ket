defmodule Ket.AlertRules.Incident do
  @moduledoc """
  An alert incident (`alert_incidents`, `inc_`, 12 §4.2) of any source: `ket_rule` (an ops rule, `rule_id` = its
  `alr_` id), `crash_rule` (a crash alert rule firing for an issue), or an external alert source (`grafana`,
  `alertmanager`, … with `integration_id`). One open incident per (org, `dedup_key`): rule id + group values, the
  crash issue id, or the source's fingerprint. `state` moves `pending → firing → resolved`; `transitions` keeps the
  firing/resolved transition times of the last hour (flapping: more than 4); `ok_count` counts clean evaluations
  of a firing ops incident.
  """
  use Ket.ID.Schema, prefix: "inc"

  @type t :: %__MODULE__{}

  schema "alert_incidents" do
    field :rule_id, Ket.ID.Type, prefix: "alr"
    field :source, :string
    field :integration_id, Ket.ID.Type, prefix: "int"
    field :org_id, Ket.ID.Type, prefix: "org"
    field :project_id, Ket.ID.Type, prefix: "prj"
    field :env_id, Ket.ID.Type, prefix: "env"
    field :dedup_key, :string
    field :state, Ecto.Enum, values: [:pending, :firing, :resolved]
    field :severity, :string
    field :title, :string
    field :summary, :string
    field :labels, Ket.Types.JSON, default: %{}
    field :value, :float
    field :ok_count, :integer, default: 0
    field :transitions, Ket.Types.JSON, default: []
    field :flapping, :boolean, default: false
    field :started_at, :utc_datetime_usec
    field :firing_at, :utc_datetime_usec
    field :resolved_at, :utc_datetime_usec
    field :last_eval_at, :utc_datetime_usec
    field :last_notified_at, :utc_datetime_usec
    field :acked_by, :string
    field :acked_at, :utc_datetime_usec
    timestamps()
  end

  @doc "The incident sources."
  def sources, do: ~w(ket_rule crash_rule grafana alertmanager uptime_kuma cap sentry ket_peer)
end
