defmodule Ket.AdSpend.Run do
  @moduledoc """
  One run of a spend source (`ad_spend_runs`, `isr_`, 22 §9.2): a `sync` (the restatement window), a `backfill`
  (month windows, `cursor.next` resumes), an `upload`, a `repin` or a `recompute_fx`. `stats` holds rows read,
  written and rejected, calls and rate-limit waits; `error` is short and masked. Shaped like
  `Ket.Integrations.Run` so the analytics import framework (#243) can absorb it.
  """
  use Ecto.Schema

  @type t :: %__MODULE__{}

  @primary_key {:id, Ket.ID.Type, prefix: "isr", autogenerate: true}
  schema "ad_spend_runs" do
    field :source_id, Ket.ID.Type, prefix: "ads"
    field :env_id, Ket.ID.Type, prefix: "env"
    field :kind, :string
    field :status, :string
    field :params, Ket.Types.JSON, default: %{}
    field :stats, Ket.Types.JSON, default: %{}
    field :cursor, Ket.Types.JSON, default: %{}
    field :error, :string
    field :job_id, :integer
    field :created_by, :string
    field :started_at, :utc_datetime_usec
    field :finished_at, :utc_datetime_usec
  end
end
