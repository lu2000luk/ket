defmodule Ket.Messaging.BroadcastRun do
  @moduledoc """
  One run of a broadcast (`broadcast_runs`, `bcr_`, 22 §3, §23.2, #418): the journey and published `version` it
  sends, the occurrence number (`run`), the time it is for (`at`), the compiled `broadcast` block it uses (`config`,
  with a reused winner applied), its `status`, the planned `counts` (`recipients`, `phases`, `variants`), the send
  cursors per phase (`progress`), the A/B `winner` with `winner_reason` (`auto`, `fallback`, `manual`, `reused`) and
  the `decision` data, and its times. A run is immutable once planned except for its status, winner, counters and
  times.

  Statuses: `planning` → `scheduled` → `sending` → (`deciding` → [`waiting_for_winner`] → `sending`) →
  `completed`; `empty` (no recipients), `cancelled`, `failed`; `paused` keeps the status it left in `paused_from`.
  """
  use Ket.ID.Schema, prefix: "bcr"

  @type t :: %__MODULE__{}

  @statuses ~w(planning scheduled sending deciding waiting_for_winner paused completed cancelled failed empty)
  @done ~w(completed cancelled failed empty)

  schema "broadcast_runs" do
    field :env_id, Ket.ID.Type, prefix: "env"
    field :journey_id, Ket.ID.Type, prefix: "jrn"
    field :run, :integer
    field :version, :integer
    field :status, :string, default: "planning"
    field :paused_from, :string
    field :at, :utc_datetime_usec
    field :config, Ket.Types.JSON, default: %{}
    field :counts, Ket.Types.JSON, default: %{}
    field :progress, Ket.Types.JSON, default: %{}
    field :winner, :string
    field :winner_reason, :string
    field :decision, Ket.Types.JSON
    field :error, :string
    field :planned_at, :utc_datetime_usec
    field :test_sent_at, :utc_datetime_usec
    field :decide_at, :utc_datetime_usec
    field :completed_at, :utc_datetime_usec
    field :cancelled_at, :utc_datetime_usec
    timestamps()
  end

  @doc "Every status."
  def statuses, do: @statuses

  @doc "Whether a run in `status` is over."
  def done?(status), do: status in @done
end
