defmodule Ket.RepoCase do
  @moduledoc """
  `Ket.Repo` tests on whichever adapter `KET_TEST_DB` picked, each starting from empty tables.

  Postgres runs every test in an `Ecto.Adapters.SQL.Sandbox` transaction and honors `async: true`.
  libSQL cannot: ecto_libsql ignores the sandbox's savepoint mode, so any `Repo.transaction` inside a
  sandboxed test fails. libSQL tests therefore run one at a time and every table is emptied afterwards.
  """
  use ExUnit.CaseTemplate
  # test-only code: unchecked boundary
  use Boundary, check: [in: false, out: false]

  alias Ecto.Adapters.SQL.Sandbox

  defmacro __using__(opts) do
    opts = Keyword.update(opts, :async, false, &(&1 and Ket.Repo.dialect() == :postgres))

    quote do
      unquote(ExUnit.CaseTemplate.__proxy__(__MODULE__, opts))
      import Ecto.Query
      alias Ket.Repo
    end
  end

  setup tags do
    if Ket.Repo.dialect() == :postgres do
      pid = Sandbox.start_owner!(Ket.Repo.impl(), shared: not tags[:async])
      on_exit(fn -> Sandbox.stop_owner(pid) end)
    else
      on_exit(&empty_tables/0)
    end

    :ok
  end

  defp empty_tables do
    %{rows: tables} =
      Ket.Repo.query!(
        "SELECT name FROM sqlite_master WHERE type = 'table' AND name NOT LIKE 'sqlite_%' AND name != 'schema_migrations'"
      )

    Ket.Repo.transaction(fn ->
      # FKs are checked at commit, when every table is empty
      Ket.Repo.query!("PRAGMA defer_foreign_keys = ON")
      for [table] <- tables, do: Ket.Repo.query!(~s(DELETE FROM "#{table}"))
    end)
  end
end
