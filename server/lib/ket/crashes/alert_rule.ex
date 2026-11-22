defmodule Ket.Crashes.AlertRule do
  @moduledoc "A crash alert rule (`crash_alert_rules`, `alr_`, 06 §2.10); validated by `Ket.Crashes.AlertRules`."
  use Ket.ID.Schema, prefix: "alr"

  @type t :: %__MODULE__{}

  schema "crash_alert_rules" do
    field :env_id, Ket.ID.Type, prefix: "env"
    field :name, :string
    field :match, :string, default: "any"
    field :conditions, Ket.Types.JSON, default: []
    field :filters, Ket.Types.JSON, default: []
    field :actions, Ket.Types.JSON, default: []
    field :action_interval_s, :integer, default: 1800
    field :digest, :string
    field :digest_sent_at, :utc_datetime_usec
    field :enabled, :boolean, default: true
    field :created_by, :string
    timestamps()
  end
end
