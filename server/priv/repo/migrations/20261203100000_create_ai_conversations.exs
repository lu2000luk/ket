defmodule Ket.Repo.Migrations.CreateAiConversations do
  use Ecto.Migration
  import Ket.Migration

  # 04 §9, §17.1: the queryable copy of the conversation state (the hot entry lives at its `Ket.Shard` owner and
  # persists in `shard_state`). Added over the plan's DDL: `external_id`, token counters, `messages`, `metadata`
  # (setMetadata) and `ended_at` (ai.conversation.ended). `model_override` is text: an `mdl_` id, or the slug of a
  # reserved alias that has no row, or a direct `<provider>/<model>`.
  def change do
    create table(:ai_conversations) do
      add :env_id, references(:environments), null: false
      add :key_hash, :binary, null: false
      add :external_id, :text
      id(:user_id)
      add :model_override, :text
      add :effort_override, :text
      add :params_override, :map, null: false, default: %{}
      add :metadata, :map, null: false, default: %{}
      add :turns, :integer, null: false, default: 0
      add :messages, :integer, null: false, default: 0
      add :tokens_in, :bigint, null: false, default: 0
      add :tokens_out, :bigint, null: false, default: 0
      add :cache_read, :bigint, null: false, default: 0
      add :cache_write, :bigint, null: false, default: 0
      add :cost_micros, :bigint, null: false, default: 0
      add :first_seen_at, :utc_datetime_usec, null: false
      add :last_seen_at, :utc_datetime_usec, null: false
      add :ended_at, :utc_datetime_usec
    end

    create unique_index(:ai_conversations, [:env_id, :key_hash])
    create index(:ai_conversations, [:env_id, :first_seen_at])
    create index(:ai_conversations, [:env_id, :user_id])
    create index(:ai_conversations, [:last_seen_at])
  end
end
