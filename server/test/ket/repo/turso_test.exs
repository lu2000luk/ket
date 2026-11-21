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

  # Unverified without a Turso database. BEGIN IMMEDIATE takes the write lock at BEGIN, so a second writer cannot
  # enter its transaction while the first one is open; a DEFERRED begin would let it in at once.
  test "write transactions begin IMMEDIATE on remote and replica too" do
    {Lite, opts} = Ket.Repo.config(System.fetch_env!("KET_TEST_TURSO_URL"))
    {:ok, pid} = Lite.start_link([name: nil, pool_size: 2] ++ opts)
    parent = self()

    holder =
      Task.async(fn ->
        Lite.put_dynamic_repo(pid)

        Lite.transact(
          fn ->
            send(parent, :holding)
            Process.sleep(500)
            {:ok, System.monotonic_time(:millisecond)}
          end,
          behavior: :immediate
        )
      end)

    assert_receive :holding, 5_000

    second =
      Task.async(fn ->
        Lite.put_dynamic_repo(pid)
        Lite.transact(fn -> {:ok, System.monotonic_time(:millisecond)} end, behavior: :immediate)
      end)

    assert {:ok, released_at} = Task.await(holder)

    case Task.await(second) do
      # the second writer got in only after the first one's lock was released...
      {:ok, ran_at} -> assert ran_at >= released_at - 50
      # ...or was refused with a busy error
      {:error, _} -> :ok
    end
  end
end
