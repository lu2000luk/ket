defmodule Ket.Repo.Migrations.CreatePiiFindings do
  use Ecto.Migration

  # 06 §5.4.2 (#93): the PII review queue, a throttled sample of ingest findings (`pif_`). Ids and paths only, never
  # values: `context` (event_props, crash, ...), `detector`, `class`, `action`, `path` (JSON pointer of the value),
  # `ref` (the event uuid or crash event id). Pruned after 30 days by Ket.Compliance.PII.Findings.
  def change do
    create table(:pii_findings) do
      add :env_id, references(:environments, on_delete: :delete_all), null: false
      add :context, :text, null: false
      add :detector, :text, null: false
      add :class, :text, null: false
      add :action, :text, null: false
      add :path, :text, null: false
      add :ref, :text
      add :inserted_at, :utc_datetime_usec, null: false
    end

    create index(:pii_findings, [:env_id, :id])
    create index(:pii_findings, [:env_id, :inserted_at])
  end
end
