defmodule Ket.Repo.Migrations.AddAiDirectModelsEnabled do
  use Ecto.Migration

  # 04 §2.2 (as built, Milestone F): a row is an explicit per-model choice; `enabled = false` blocks the model even
  # when the project/env "new catalog models allow direct access" default is on. Existing rows were all "on".
  def change do
    alter table(:ai_direct_models) do
      add :enabled, :boolean, null: false, default: true
    end
  end
end
