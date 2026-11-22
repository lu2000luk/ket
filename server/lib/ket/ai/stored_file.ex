defmodule Ket.AI.StoredFile do
  @moduledoc """
  A file of the AI Files API (`ai_files`, `file_`, 04 §25.6): metadata here, the bytes in `Ket.Storage` at
  `storage_key`. `owner` is the creating key's kind (`sk`, `vk`), `member` (an Op) or `system` (batch outputs);
  `key_id` the creating key. `lines` is the request count of a `batch` file.
  """
  use Ket.ID.Schema, prefix: "file"

  @type t :: %__MODULE__{}

  schema "ai_files" do
    field :env_id, Ket.ID.Type, prefix: "env"
    field :key_id, Ket.ID.Type, prefix: "key"
    field :owner, :string
    field :purpose, :string
    field :filename, :string
    field :bytes, :integer
    field :mime, :string
    field :sha256, :string
    field :storage_key, :string
    field :lines, :integer
    field :expires_at, :utc_datetime_usec
    timestamps()
  end
end

defmodule Ket.AI.Batch do
  @moduledoc """
  A batch of the AI Batch API (`ai_batches`, `batch_`, 04 §25.6). `mode` is `native` (the provider's own batch API:
  OpenAI Batch, Anthropic Message Batches, Gemini batch mode) or `emulated` (Ket runs the items one by one through
  the adapter); `cursor` is the next item an emulated batch runs. `times` holds the OpenAI batch timestamps
  (`in_progress_at`, `finalizing_at`, `completed_at`, … in unix seconds), `errors` the batch-level errors.
  """
  use Ket.ID.Schema, prefix: "batch"

  @statuses [
    :validating,
    :in_progress,
    :finalizing,
    :completed,
    :failed,
    :expired,
    :cancelling,
    :cancelled
  ]

  @type t :: %__MODULE__{}

  @doc "Every status."
  def statuses, do: @statuses

  schema "ai_batches" do
    field :org_id, Ket.ID.Type, prefix: "org"
    field :project_id, Ket.ID.Type, prefix: "prj"
    field :env_id, Ket.ID.Type, prefix: "env"
    field :key_id, Ket.ID.Type, prefix: "key"
    field :owner, :string
    field :provider_id, Ket.ID.Type, prefix: "prv"
    field :alias_id, Ket.ID.Type, prefix: "mdl"
    field :model, :string
    field :upstream_model, :string
    field :endpoint, :string
    field :mode, Ecto.Enum, values: [:native, :emulated]
    field :status, Ecto.Enum, values: @statuses
    field :upstream_id, :string
    field :input_file_id, Ket.ID.Type, prefix: "file"
    field :output_file_id, Ket.ID.Type, prefix: "file"
    field :error_file_id, Ket.ID.Type, prefix: "file"
    field :completion_window, :string
    field :request_counts, Ket.Types.JSON, default: %{}
    field :metadata, Ket.Types.JSON, default: %{}
    field :errors, Ket.Types.JSON, default: []
    field :times, Ket.Types.JSON, default: %{}
    field :usage, Ket.Types.JSON, default: %{}
    field :est_cost_micros, :integer, default: 0
    field :cost_micros, :integer
    field :cursor, :integer, default: 0
    field :polls, :integer, default: 0
    field :expires_at, :utc_datetime_usec
    timestamps()
  end
end
