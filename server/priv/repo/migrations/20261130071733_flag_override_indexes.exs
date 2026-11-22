defmodule Ket.Repo.Migrations.FlagOverrideIndexes do
  use Ecto.Migration

  # 05 §10.4: the users overriding one flag (`flags.list_flag_overrides`) and a flag's audit history
  # (`flags.list_override_history`) without scanning the environment's whole User Store or the org's audit log
  def change do
    create index(:user_kv_entries, [:env_id, :key, :user_id],
             where: "key LIKE '$flags.%'",
             name: :user_kv_entries_flag_overrides_index
           )

    create index(:audit_entries, [:resource_id, :inserted_at])
  end
end
