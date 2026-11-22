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
      import Ket.RepoCase, only: [stop_oban!: 0]
      alias Ket.Repo
    end
  end

  @doc """
  Stops the test's supervised `Oban` and waits until its registry entry is gone. `Registry.lookup/2` still returns
  a dead process's entry until the registry handles its exit, and `Oban.insert_all/1` only needs that entry's
  config (then writes through the live repo), so without the wait an insert right after the stop can succeed.
  """
  def stop_oban! do
    ExUnit.Callbacks.stop_supervised!(Oban)
    await_unregistered(System.monotonic_time(:millisecond) + 5_000)
  end

  defp await_unregistered(deadline) do
    cond do
      Oban.Registry.lookup(Oban) == nil ->
        :ok

      System.monotonic_time(:millisecond) > deadline ->
        raise "Oban is still registered 5 s after it stopped"

      true ->
        Process.sleep(5)
        await_unregistered(deadline)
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
