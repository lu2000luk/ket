defmodule Ket.AI.Job do
  @moduledoc """
  A long-running generation (`ai_jobs`, 04 §24.4, §17.1): today a video job. `id` is the request's `air_` id (set by
  the proxy, not generated here). `outputs` are string-keyed maps `index`, `mime`, `bytes`, `url` (the provider's
  content URL, never shown to clients) and `ref` (the `Ket.Storage` key when media storage copied it) or
  `not_stored`.
  """
  use Ecto.Schema

  @statuses [:queued, :in_progress, :completed, :failed, :cancelled, :expired]
  @open [:queued, :in_progress]

  @type t :: %__MODULE__{}

  @primary_key {:id, Ket.ID.Type, prefix: "air", autogenerate: false}
  @timestamps_opts [type: :utc_datetime_usec]

  schema "ai_jobs" do
    field :org_id, Ket.ID.Type, prefix: "org"
    field :project_id, Ket.ID.Type, prefix: "prj"
    field :env_id, Ket.ID.Type, prefix: "env"
    field :key_id, Ket.ID.Type, prefix: "key"
    field :key_kind, Ecto.Enum, values: [:sk, :vk]
    field :user_id, Ket.ID.Type, prefix: "usr"
    field :provider_id, Ket.ID.Type, prefix: "prv"
    field :api_type, :string
    field :kind, Ecto.Enum, values: [:video], default: :video
    field :model, :string
    field :alias_id, Ket.ID.Type, prefix: "mdl"
    field :upstream_model, :string
    field :upstream_job_id, :string
    field :status, Ecto.Enum, values: @statuses
    field :progress, :integer
    field :params, Ket.Types.JSON, default: %{}
    field :callback_url, :string
    field :est_cost_micros, :integer, default: 0
    field :cost_micros, :integer
    field :usage, Ket.Types.JSON
    field :outputs, Ket.Types.JSON, default: []
    field :error, Ket.Types.JSON
    field :attempts, :integer, default: 1
    field :polls, :integer, default: 0
    field :next_poll_at, :utc_datetime_usec
    field :expires_at, :utc_datetime_usec
    field :completed_at, :utc_datetime_usec
    timestamps()
  end

  @doc false
  # 06 §5.6.2 data classes (DSR coverage: app:ai_conversations)
  def __data_classes__, do: %{user_id: [:identifier]}

  @doc "Every status (OpenRouter's set, 04 §24.4)."
  def statuses, do: @statuses

  @doc "The statuses of a job still at the provider."
  def open, do: @open
end
