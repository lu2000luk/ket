defmodule Ket.Integrations.Run do
  @moduledoc """
  One run of an integration (`integration_runs`, `isr_`, 12 §2.2): a `health` check, a `sync` or `backfill` import
  run (an `Ket.Integrations.Jobs.Run` job, `job_id`) or a `test`. `stats` holds what the kind reports (rows read,
  written, deduped, skipped, pages, rate-limit waits); `error` is short, secrets masked.
  """
  use Ecto.Schema

  @type t :: %__MODULE__{}

  @kinds [:health, :sync, :backfill, :test]
  @statuses [:running, :ok, :partial, :error, :cancelled]

  @primary_key {:id, Ket.ID.Type, prefix: "isr", autogenerate: true}
  schema "integration_runs" do
    field :integration_id, Ket.ID.Type, prefix: "int"
    field :env_id, Ket.ID.Type, prefix: "env"
    field :kind, Ecto.Enum, values: @kinds
    field :status, Ecto.Enum, values: @statuses
    field :params, Ket.Types.JSON
    field :stats, Ket.Types.JSON, default: %{}
    field :error, :string
    field :job_id, :integer
    field :created_by, :string
    field :started_at, :utc_datetime_usec
    field :finished_at, :utc_datetime_usec
  end

  @doc "Run kinds."
  def kinds, do: @kinds
  @doc "Run statuses."
  def statuses, do: @statuses
end
