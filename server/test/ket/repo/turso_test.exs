defmodule Ket.Repo.TursoTest do
  # Runs only with KET_TEST_TURSO_URL=libsql://…?authToken=… (or libsql+replica://…&path=…).
  use ExUnit.Case, async: false

  alias Ket.Repo.Lite
  alias Ket.RepoCase.Fixture

  @moduletag :turso
  @migrations "test/support/migrations"

  test "migrations and a round-trip work against Turso" do
    {Lite, opts} = Ket.Repo.config(System.fetch_env!("KET_TEST_TURSO_URL"))
    {:ok, pid} = Lite.start_link([name: nil, pool_size: 1] ++ opts)
    Lite.put_dynamic_repo(pid)

    migrate =
      &Ecto.Migrator.run(Lite, @migrations, &1, all: true, dynamic_repo: pid, log: false)

    migrate.(:up)

    assert %{rows: [[1]]} = Lite.query!("PRAGMA foreign_keys")

    try do
      f =
        Lite.insert!(%Fixture{
          slug: "turso",
          kind: :a,
          settings: %{"k" => "v"}
        })

      assert %{settings: %{"k" => "v"}} = Lite.get!(Fixture, f.id)

      assert_raise Ecto.ConstraintError, fn ->
        Lite.insert!(%Fixture{slug: "turso-fk", kind: :a, parent_id: Ecto.UUID.generate()})
      end
    after
      migrate.(:down)
    end
  end
end
