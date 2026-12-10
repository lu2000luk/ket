defmodule Ket.Repo.Migrations.AddSurveyExternal do
  use Ecto.Migration

  # 14 §10.1 (R-32, roadmap #271): a survey linked to a form on a form platform, `{integration, form_id, mapping,
  # respondent, cursors, ...}` (null: a native survey).
  def change do
    alter table(:surveys) do
      add :external, :map
    end
  end
end
