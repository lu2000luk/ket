defmodule Ket.Repo.Migrations.AddAiConversationStorage do
  use Ecto.Migration
  import Ket.Migration

  # 04 §9 (as built, Milestone F, owner item 3i): a virtual key's "Store conversations" override (null inherits the
  # env setting), and on each stored conversation how it was identified (`explicit`, `cache_key`, `history`), the
  # target it is pinned to (its last turn's provider and model), its last key and alias, and the turns that read
  # the provider's prompt cache.
  def change do
    alter table(:ai_virtual_key_settings) do
      add :store_conversations, :boolean
    end

    alter table(:ai_conversations) do
      add :identified_by, :text
      id(:provider_id)
      add :provider, :text
      add :upstream_model, :text
      id(:key_id)
      id(:alias_id)
      add :cache_hits, :integer, null: false, default: 0
    end
  end
end
