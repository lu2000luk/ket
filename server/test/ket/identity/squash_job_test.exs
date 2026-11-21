defmodule Ket.Identity.SquashJobTest do
  # The Oban side of the squash: uniqueness, the crontab entry, perform/1 reading `config :ket, Ket.Identity`.
  use Ket.RepoCase, async: false

  alias Ket.Identity.Squash
  alias Ket.QueryFixture, as: F

  setup do
    engine = if Ket.Repo.dialect() == :postgres, do: Oban.Engines.Basic, else: Oban.Engines.Lite

    start_supervised!(
      {Oban,
       repo: Ket.Repo.impl(),
       engine: engine,
       notifier: Oban.Notifiers.PG,
       peer: Oban.Peers.Global,
       queues: [],
       plugins: [{Oban.Cron, crontab: [Squash.cron()]}]}
    )

    :ok
  end

  test "one incomplete squash at a time, whatever its schedule" do
    {:ok, a} = Oban.insert(Squash.new(%{}))
    {:ok, b} = Oban.insert(Squash.new(%{}, schedule_in: 3_600))
    assert b.conflict? and a.id == b.id
    assert a.queue == "ch_maint"
  end

  test "perform runs the squash against the configured database" do
    fx = F.setup_db()
    Application.put_env(:ket, Ket.Identity, conn: fx.w, database: fx.db)

    on_exit(fn ->
      Application.delete_env(:ket, Ket.Identity)
      F.drop(fx)
    end)

    F.events(fx, [{"a", 1, "view", "2026-08-01 10:00:00", []}])

    Ch.query!(fx.w, """
    INSERT INTO #{fx.db}.user_id_overrides (env_id, from_user_id, to_user_id, from_distinct_id, reason, version, created_at)
    VALUES ('#{F.env()}', '#{F.uuid(1)}', '#{F.uuid(2)}', 'a', 'identify', 1, now64(3) - INTERVAL 2 HOUR)
    """)

    assert {:ok, %{statements: 1, overrides: 1}} =
             Squash.perform(%Oban.Job{inserted_at: DateTime.utc_now(), args: %{}})

    assert %{rows: [[uuid]]} = Ch.query!(fx.w, "SELECT toString(user_id) FROM #{fx.db}.events")
    assert uuid == F.uuid(2)
  end
end
