defmodule Ket.Repo.Migrations.AddLegalTemplatesDraftNote do
  use Ecto.Migration

  # 22 §17 (R-41, #429): what changed in the draft; the note of the version it is published as
  def change do
    alter table(:legal_templates) do
      add :draft_note, :text
    end
  end
end
