defmodule Ket.AI.Conversation do
  @moduledoc """
  A row of `ai_conversations` (04 §9, §17.1): the queryable copy of a conversation's state, written in batches by
  `Ket.AI.Conversations.Writer`. The hot entry is at the conversation's `Ket.Shard` owner (`Ket.AI.Conversations`).
  """
  use Ecto.Schema

  @primary_key {:id, Ket.ID.Type, prefix: "cnv", autogenerate: false}
  @type t :: %__MODULE__{}

  schema "ai_conversations" do
    field :env_id, Ket.ID.Type, prefix: "env"
    field :key_hash, :binary
    field :external_id, :string
    field :user_id, Ket.ID.Type, prefix: "usr"
    field :model_override, :string
    field :effort_override, :string
    field :params_override, Ket.Types.JSON, default: %{}
    field :metadata, Ket.Types.JSON, default: %{}
    field :turns, :integer, default: 0
    field :messages, :integer, default: 0
    field :tokens_in, :integer, default: 0
    field :tokens_out, :integer, default: 0
    field :cache_read, :integer, default: 0
    field :cache_write, :integer, default: 0
    field :cost_micros, :integer, default: 0
    field :first_seen_at, :utc_datetime_usec
    field :last_seen_at, :utc_datetime_usec
    field :ended_at, :utc_datetime_usec

    # how it was identified (explicit, cache_key, history) and its last turn's target, key and alias (owner item 3i)
    field :identified_by, :string
    field :provider_id, Ket.ID.Type, prefix: "prv"
    field :provider, :string
    field :upstream_model, :string
    field :key_id, Ket.ID.Type, prefix: "key"
    field :alias_id, Ket.ID.Type, prefix: "mdl"
    field :cache_hits, :integer, default: 0
  end

  @doc false
  # 06 §5.6.2 data classes (DSR coverage: app:ai_conversations)
  def __data_classes__, do: %{user_id: [:identifier]}
end
