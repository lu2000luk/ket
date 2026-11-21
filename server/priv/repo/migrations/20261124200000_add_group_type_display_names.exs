defmodule Ket.Repo.Migrations.AddGroupTypeDisplayNames do
  use Ecto.Migration

  # Group type display names (02 §2.3 [added], `groups.update_type`): the dashboard's singular and plural labels.
  # The type name itself never changes, because ingest matches events to a type by it.
  def change do
    alter table(:group_types) do
      add :display_name, :text
      add :display_name_plural, :text
    end
  end
end
