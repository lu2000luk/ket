defmodule Ket.Repo.Migrations.AddAiPromptsType do
  use Ecto.Migration

  # 04 §15.1 (as built, Milestone F, owner item 3k): `managed` (today's prompts) or `basic` (a versioned text
  # snippet included in system prompts as %{ket:prompts:<ref>}). Existing prompts are managed.
  def change do
    alter table(:ai_prompts) do
      add :type, :text, null: false, default: "managed"
    end
  end
end
