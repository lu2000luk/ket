defmodule Ket.Scripts.Schedule do
  @moduledoc """
  A cron schedule of a deployed script in an environment (`script_schedules`, 03 §9.1), materialized from the stable
  deployment's manifest on deploy; `enabled` is the per-env toggle and survives redeploys. The scheduler that fires
  them is roadmap #61.
  """
  use Ecto.Schema

  @primary_key false
  schema "script_schedules" do
    field :env_id, Ket.ID.Type, prefix: "env", primary_key: true
    field :script_id, Ket.ID.Type, prefix: "scr", primary_key: true
    field :name, :string, primary_key: true
    field :cron, :string
    field :timezone, :string
    field :enabled, :boolean, default: true
    field :catch_up, :boolean, default: false
    field :next_run_at, :utc_datetime_usec
    field :last_run_at, :utc_datetime_usec
  end
end
