defmodule Ket.ObanTursoTest do
  # Runs only with KET_TEST_TURSO_URL (see Ket.Repo.TursoTest). Unverified in spike S1: no Turso database was available.
  use ExUnit.Case, async: false

  alias Ket.Repo.Lite

  @moduletag :turso
  @moduletag capture_log: true

  defmodule Worker do
    use Oban.Worker

    @impl true
    def perform(_job) do
      send(:s1_turso, :ran)
      :ok
    end
  end

  test "Oban Lite engine runs a job on Turso" do
    {Lite, opts} = Ket.Repo.config(System.fetch_env!("KET_TEST_TURSO_URL"))
    {:ok, pid} = Lite.start_link([name: nil, pool_size: 2] ++ opts)
    Lite.put_dynamic_repo(pid)
    Process.register(self(), :s1_turso)

    migrate =
      &Ecto.Migrator.run(Lite, "priv/repo/migrations", &1,
        all: true,
        dynamic_repo: pid,
        log: false
      )

    migrate.(:up)

    try do
      start_supervised!(
        {Oban,
         repo: Lite,
         get_dynamic_repo: fn -> pid end,
         engine: Oban.Engines.Lite,
         notifier: Oban.Notifiers.PG,
         peer: Oban.Peers.Global,
         stage_interval: 100,
         queues: [default: 2]}
      )

      {:ok, _} = Oban.insert(Worker.new(%{}))
      assert_receive :ran, 10_000
    after
      stop_supervised(Oban)
      migrate.(:down)
    end
  end
end
