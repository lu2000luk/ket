defmodule Ket.Repo.Migrations.KrmMonitorsPlatform do
  use Ecto.Migration

  # 27 §6.2 (R-46, #564): monitors without an agent, fed by a platform (Railway): `platform` (null for agents),
  # `platform_ref` (the platform's ids and names), `group_key` (`railway:<service id>`, the Nodes page groups by it)
  # and the state `retired`. The state CHECK widens the way 20261231235517_create_krm widens `api_keys.kind`:
  # Postgres swaps the constraint, SQLite/libSQL rewrites the stored table definition.
  @states ~w(pending online degraded offline disabled)

  def up do
    alter table(:krm_monitors) do
      add :platform, :text
      add :platform_ref, :map, null: false, default: fragment("'{}'")
      add :group_key, :text
    end

    create index(:krm_monitors, [:env_id, :group_key])
    state_check(@states, @states ++ ["retired"])
  end

  def down do
    execute("UPDATE krm_monitors SET state = 'offline' WHERE state = 'retired'")
    state_check(@states ++ ["retired"], @states)
    drop index(:krm_monitors, [:env_id, :group_key])

    alter table(:krm_monitors) do
      remove :platform
      remove :platform_ref
      remove :group_key
    end
  end

  defp state_check(from, to) do
    if Ket.Repo.dialect(repo()) == :postgres do
      execute("ALTER TABLE krm_monitors DROP CONSTRAINT krm_monitors_state_check")

      execute(
        "ALTER TABLE krm_monitors ADD CONSTRAINT krm_monitors_state_check CHECK (#{in_list(to)})"
      )
    else
      flush()
      %{rows: [[version]]} = repo().query!("PRAGMA schema_version")

      %{rows: [[sql]]} =
        repo().query!(
          "SELECT sql FROM sqlite_master WHERE type = 'table' AND name = 'krm_monitors'"
        )

      unless String.contains?(sql, in_list(from)),
        do: raise("krm_monitors has no CHECK (#{in_list(from)})")

      repo().query!("PRAGMA writable_schema = ON")

      repo().query!(
        "UPDATE sqlite_master SET sql = ? WHERE type = 'table' AND name = 'krm_monitors'",
        [String.replace(sql, in_list(from), in_list(to))]
      )

      repo().query!("PRAGMA writable_schema = OFF")
      # other connections reload the schema when they see the new version
      repo().query!("PRAGMA schema_version = #{version + 1}")
    end
  end

  defp in_list(states), do: "state IN (#{Enum.map_join(states, ", ", &"'#{&1}'")})"
end
