defmodule Ket.Repo.Migrations.CreateAnnotations do
  use Ecto.Migration

  # 22 §19 (R-41, #431) `Ket.Annotations`: chart annotations (`ann_`) of a project, optionally of one env, on the
  # project, a dashboard or an insight; a moment (`ends_at` null) or a range (`open`: an automatic range still
  # running, e.g. a firing incident). `kind`, `source` and `scope` are checked in code (new kinds need no migration).
  # Automatic rows are unique per (project, kind, source_ref). `annotation_settings` holds the per-kind toggles and
  # the automatic retention of a project.
  def change do
    create table(:annotations) do
      add :project_id, references(:projects), null: false
      add :env_id, references(:environments)
      add :scope, :text, null: false, default: "project"
      add :scope_id, :text
      add :starts_at, :utc_datetime_usec, null: false
      add :ends_at, :utc_datetime_usec
      add :open, :boolean, null: false, default: false
      add :text, :text, null: false
      add :kind, :text, null: false
      add :source, :text, null: false
      add :source_ref, :text
      add :tags, :map, null: false, default: fragment("'[]'")
      add :color, :text
      add :url, :text
      add :created_by, :text
      add :hidden_at, :utc_datetime_usec
      add :hidden_by, :text
      add :grafana, :map, null: false, default: fragment("'{}'")
      timestamps()
    end

    create index(:annotations, [:project_id, :starts_at])
    create index(:annotations, [:scope, :scope_id])

    create unique_index(:annotations, [:project_id, :kind, :source_ref],
             where: "source_ref IS NOT NULL",
             name: :annotations_source_ref_index
           )

    create table(:annotation_settings) do
      add :project_id, references(:projects), null: false
      add :kinds, :map, null: false, default: fragment("'{}'")
      add :retention_days, :integer, null: false, default: 730
      timestamps()
    end

    create unique_index(:annotation_settings, [:project_id])
  end
end
