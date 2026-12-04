defmodule Ket.Backups.TablesTest do
  # The backup table registry (13 §3.3): every table of the migration set has a class, so a new table is never
  # silently missing from scoped backups.
  use Ket.RepoCase, async: true

  alias Ket.Backups.Tables
  alias Ket.Migrate.AppDB.Conn

  defp tables do
    repo = Ket.Repo.impl()
    kind = if Ket.Repo.dialect() == :postgres, do: "postgres", else: "sqlite"

    %Conn{kind: kind, repo: repo, pid: repo, dialect: Ket.Repo.dialect()}
    |> Conn.tables()
    |> Map.new(fn {name, t} -> {name, Enum.map(t.columns, &elem(&1, 0))} end)
  end

  test "every app DB table has a backup class" do
    tables = tables()
    unclassified = tables |> Map.keys() |> Enum.reject(&Tables.class/1) |> Enum.sort()

    assert unclassified == [],
           "add these tables to Ket.Backups.Tables (13 §3.3): #{Enum.join(unclassified, ", ")}"

    # a class for a table that no longer exists is a stale entry (excluded ones may be adapter-specific)
    stale =
      for {t, class} <- Tables.classes(),
          not match?({:excluded, _}, class),
          not Map.has_key?(tables, t),
          do: t

    assert stale == []
  end

  test "a scoped class has its scope column, a via class its parent" do
    tables = tables()

    for {table, class} <- Tables.classes(), Map.has_key?(tables, table) do
      cols = tables[table]

      case class do
        :env -> assert "env_id" in cols, table
        :project -> assert "project_id" in cols, table
        :org -> assert "org_id" in cols, table
        {:self, _} -> assert "id" in cols, table
        {:via, col, parent, pcol} -> assert col in cols and pcol in tables[parent], table
        _ -> :ok
      end
    end
  end

  test "scope conditions: by the columns a table has, via a parent, org-level secret values" do
    columns = tables()
    sets = %{org: ["X'01'"], project: ["X'02'"], env: ["X'03'", "X'04'"]}

    assert Tables.scope_sql("audit_entries", sets, columns) =~
             ~s|"env_id" IN (X'03', X'04') OR "project_id" IN (X'02') OR "org_id" IN (X'01')|

    assert Tables.scope_sql("environments", sets, columns) =~ ~s|"id" IN (X'03', X'04')|

    git_refs = Tables.scope_sql("git_refs", sets, columns)
    assert git_refs =~ ~s|"repo_id" IN (SELECT "id" FROM "git_repos" WHERE (|
    assert git_refs =~ ~s|"project_id" IN (X'02')|

    assert Tables.scope_sql("secret_values", sets, columns) =~
             ~s{("env_id" IS NULL AND "secret_id" IN (SELECT "id" FROM "secrets" WHERE}

    assert Tables.scope_sql("orgs", %{org: [], project: [], env: ["X'03'"]}, columns) == "1 = 0"
    assert Tables.scope_sql("orgs", nil, columns) == nil
    assert Tables.included?("oban_jobs", :instance) and not Tables.included?("oban_jobs", :env)
    refute Tables.included?("backups", :instance)
    assert Tables.filter("oban_jobs") =~ "available"
  end
end
