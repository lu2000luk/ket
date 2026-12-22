defmodule Ket.Repo.Migrations.AddExternalScripts do
  use Ecto.Migration

  # 12 §5 (R-30, #233): scripts.runtime takes `external`, and the single-use `ctx_url` links of deliveries whose ctx
  # was cut (`Ket.Scripts.External.CtxLink`). The CHECK widens the way 20270101090150_krm_monitors_platform does:
  # Postgres swaps the constraint, SQLite/libSQL rewrites the stored table definition.
  @runtimes ~w(js elixir)

  def up do
    runtime_check(@runtimes, @runtimes ++ ["external"])

    create table(:script_ctx_links, primary_key: false) do
      add :token_hash, :binary, primary_key: true
      add :env_id, references(:environments, on_delete: :delete_all), null: false
      add :object_key, :text, null: false
      add :expires_at, :utc_datetime_usec, null: false
    end

    create index(:script_ctx_links, [:expires_at])
  end

  def down do
    drop table(:script_ctx_links)
    execute("UPDATE scripts SET runtime = 'js' WHERE runtime = 'external'")
    runtime_check(@runtimes ++ ["external"], @runtimes)
  end

  defp runtime_check(from, to) do
    if Ket.Repo.dialect(repo()) == :postgres do
      execute("ALTER TABLE scripts DROP CONSTRAINT scripts_runtime_check")
      execute("ALTER TABLE scripts ADD CONSTRAINT scripts_runtime_check CHECK (#{in_list(to)})")
    else
      flush()
      %{rows: [[version]]} = repo().query!("PRAGMA schema_version")

      %{rows: [[sql]]} =
        repo().query!("SELECT sql FROM sqlite_master WHERE type = 'table' AND name = 'scripts'")

      unless String.contains?(sql, in_list(from)),
        do: raise("scripts has no CHECK (#{in_list(from)})")

      repo().query!("PRAGMA writable_schema = ON")

      repo().query!(
        "UPDATE sqlite_master SET sql = ? WHERE type = 'table' AND name = 'scripts'",
        [
          String.replace(sql, in_list(from), in_list(to))
        ]
      )

      repo().query!("PRAGMA writable_schema = OFF")
      # other connections reload the schema when they see the new version
      repo().query!("PRAGMA schema_version = #{version + 1}")
    end
  end

  defp in_list(values), do: "runtime IN (#{Enum.map_join(values, ", ", &"'#{&1}'")})"
end
