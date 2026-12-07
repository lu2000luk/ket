defmodule Ket.Repo.Migrations.CohortKeysAndEvents do
  use Ecto.Migration

  # 05 §12.4 (#217): a cohort's optional `key` (`$cohort_key`, the `cohorts.entered:<key>` hook key; `$…` keys are
  # the built-in lifecycle cohorts) and `emit_events` ($cohort_entered/$cohort_exited from the materialization diff)
  def change do
    alter table(:cohorts) do
      add :key, :text
      add :emit_events, :boolean, null: false, default: false
    end

    create unique_index(:cohorts, [:project_id, :key],
             where: "key IS NOT NULL AND deleted_at IS NULL",
             name: :cohorts_project_key_index
           )
  end
end
