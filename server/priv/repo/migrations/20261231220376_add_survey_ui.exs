defmodule Ket.Repo.Migrations.AddSurveyUi do
  use Ecto.Migration

  # 19 §9.2 (R-38, roadmap #376): a survey's own UI Kit template and input kit, `{template: uik_…, kit: uik_…}`
  # (null: the env's `survey` / `survey_kit` bindings, else the built-in renderer).
  def change do
    alter table(:surveys) do
      add :ui, :map
    end
  end
end
