defmodule Ket.BootLockTest do
  # Real pool connections per process: the Postgres sandbox gives each task its own connection
  # (a shared one would make the session advisory lock re-entrant).
  use ExUnit.Case, async: false

  alias Ecto.Adapters.SQL.Sandbox
  alias Ket.Repo

  defp run_locked(parent, id) do
    Task.async(fn ->
      if Repo.dialect() == :postgres, do: Sandbox.checkout(Repo.impl())

      Ket.Boot.with_lock(fn ->
        send(parent, {:in, id})
        Process.sleep(150)
        send(parent, {:out, id})
      end)
    end)
  end

  test "concurrent with_lock callers serialize" do
    tasks = for id <- 1..2, do: run_locked(self(), id)
    Task.await_many(tasks, 15_000)

    events = for _ <- 1..4, do: receive(do: ({kind, id} -> {kind, id}))
    assert [{:in, a}, {:out, a}, {:in, b}, {:out, b}] = events
    assert a != b
  end

  test "an expired libSQL lock row is stolen, a live one is waited for" do
    if Repo.dialect() == :sqlite do
      Ket.Boot.with_lock(fn -> :ok end)
      now = System.system_time(:millisecond)

      Repo.query!(
        "INSERT INTO ket_boot_locks (name, owner, expires_at) VALUES ('migrate', 'dead', ?) ON CONFLICT (name) DO UPDATE SET owner = 'dead', expires_at = excluded.expires_at",
        [now - 1_000]
      )

      assert :ran = Ket.Boot.with_lock(fn -> :ran end)
      assert %{rows: []} = Repo.query!("SELECT 1 FROM ket_boot_locks")

      Repo.query!(
        "INSERT INTO ket_boot_locks (name, owner, expires_at) VALUES ('migrate', 'live', ?)",
        [
          now + 60_000
        ]
      )

      task = Task.async(fn -> Ket.Boot.with_lock(fn -> :ran end) end)
      assert Task.yield(task, 300) == nil
      Repo.query!("DELETE FROM ket_boot_locks")
      assert Task.await(task) == :ran
    end
  end
end
