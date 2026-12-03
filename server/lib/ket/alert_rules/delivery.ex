defmodule Ket.AlertRules.Delivery do
  @moduledoc """
  One notification of an incident through one route (`alert_deliveries`, `ald_`, 12 §4.3–§4.4): `transition`
  `firing | resolved | repeat | summary | test`; `status` `pending` (its `Ket.AlertRules.Jobs.Notify` job is
  queued), `sent`, `failed` (the last error, short), `suppressed` (quiet hours, `suppress` mode), `deferred` (quiet
  hours, `defer` mode: sent in the end-of-window summary, then `summarized`). `route` is the route as it was used.
  """
  use Ket.ID.Schema, prefix: "ald"

  @type t :: %__MODULE__{}

  schema "alert_deliveries" do
    field :incident_id, Ket.ID.Type, prefix: "inc"
    field :org_id, Ket.ID.Type, prefix: "org"
    field :integration, :string
    field :route, Ket.Types.JSON
    field :transition, Ecto.Enum, values: [:firing, :resolved, :repeat, :summary, :test]

    field :status, Ecto.Enum,
      values: [:pending, :sent, :failed, :suppressed, :deferred, :summarized]

    field :error, :string
    field :attempts, :integer, default: 0
    field :sent_at, :utc_datetime_usec
    timestamps()
  end
end
