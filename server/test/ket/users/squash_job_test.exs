defmodule Ket.Users.Jobs.SquashJobTest do
  # The Oban side of the squash: uniqueness, the crontab entry, perform/1 reading `config :ket, Ket.Users`.
  # ClickHouse only: it drives the ClickHouse store below Ket.Analytics; the DuckDB store is #195's (its own tests)
  use Ket.AnalyticsCase, repo: true, backends: [:clickhouse]

  alias Ket.QueryFixture, as: F
  alias Ket.Users.Jobs.Squash

  # the app's own Oban options (Ket.Jobs, contributions from Ket.Application) on a jobs node, no queue running
  setup do
    opts = Ket.Jobs.options(true, Ket.Application.jobs())
    start_supervised!({Oban, Keyword.put(opts, :queues, [])})
    %{opts: opts}
  end

  test "a jobs node runs the contributed queues and crontab; other nodes only insert", %{
    opts: opts
  } do
    assert opts[:name] == Ket.Jobs.name()

    assert opts[:engine] ==
             if(Ket.Repo.dialect() == :postgres, do: Oban.Engines.Basic, else: Oban.Engines.Lite)

    assert opts[:queues] == [
             default: 10,
             ch_maint: 2,
             webhooks: 20,
             compliance: 2,
             cohorts: 1,
             exports: 2,
             scripts: 20,
             scripts_spill: 10,
             scripts_cron: 1,
             revenue: 5,
             rollups: 2,
             ai_async: 10,
             ai_online: 4,
             symbolicate: 2,
             agent: 2,
             integrations: 5,
             backups: 1,
             messaging: 20,
             audience_sync: 2,
             ad_spend: 3,
             forges: 2,
             git_source: 3
           ]

    assert [
             {"11 * * * *", Ket.Jobs.Prune},
             {"0 3 * * *", Squash},
             {"*/5 * * * *", Ket.Users.Jobs.Reconcile},
             {"17 * * * *", Ket.Webhooks.Maintenance},
             {"*/15 * * * *", Ket.Compliance.Jobs.RotateSalts},
             {"31 2 * * *", Ket.Compliance.Jobs.ApplyRetention, args: %{"sweep" => true}},
             {"13 3 * * *", Ket.Compliance.Jobs.PurgeObjects},
             {"23 3 * * *", Ket.Compliance.Jobs.PurgeAppData},
             {"7 4 * * 0", Ket.Compliance.Jobs.PhysicalPurge},
             {"*/15 * * * *", Ket.Cohorts.Jobs.Materialize},
             {"*/5 * * * *", Ket.Pipelines.Jobs.Schedule},
             {"17 * * * *", Ket.Pipelines.Jobs.Expire},
             {"* * * * *", Ket.Scripts.Jobs.Scheduler},
             {"23 3 * * *", Ket.Scripts.Jobs.PruneCaptures},
             {"37 * * * *", Ket.Scripts.Jobs.PruneCtxLinks},
             {"* * * * *", Ket.Scripts.Jobs.CanaryMonitor},
             {"* * * * *", Ket.Scripts.Jobs.PollRemotes},
             {"17 4 * * *", Ket.Ingest.Jobs.RefreshGeoIP},
             {"7 * * * *", Ket.Events.Jobs.Discover},
             {"23 2 * * *", Ket.Behavior.Jobs.Compute, args: %{"mode" => "full"}},
             {"41 * * * *", Ket.Behavior.Jobs.Compute, args: %{"mode" => "incremental"}},
             {"29 * * * *", Ket.Experiments.Jobs.Analyze},
             {"*/5 * * * *", Ket.Experiments.Jobs.Guards},
             {"53 3 * * *", Ket.Policies.Jobs.Fit},
             {"47 * * * *", Ket.Policies.Jobs.Assign},
             {"17 * * * *", Ket.Policies.Jobs.Guard},
             {"41 4 * * *", Ket.Secrets.Jobs.Rewrap},
             {"43 4 * * *", Ket.Connectors.Jobs.Rewrap},
             {"41 4 * * 0", Ket.Git.Jobs.GC},
             {"* * * * *", Ket.Flags.Jobs.RolloutTick},
             {"15 3 * * *", Ket.Flags.Jobs.Lifecycle, args: %{"task" => "check"}},
             {"25 * * * *", Ket.Flags.Jobs.Lifecycle, args: %{"task" => "expire"}},
             {"30 8 * * 1", Ket.Flags.Jobs.Lifecycle, args: %{"task" => "digest"}},
             {"29 * * * *", Ket.Idempotency.Jobs.Prune},
             {"37 3 * * *", Ket.AI.Jobs.CatalogSync},
             {"41 3 * * *", Ket.AI.Jobs.PruneBodies},
             {"*/5 * * * *", Ket.AI.Jobs.ConversationsEnded},
             {"51 3 * * *", Ket.AI.Jobs.PruneMedia},
             {"53 3 * * *", Ket.AI.Jobs.FileParsePrune},
             {"53 3 * * *", Ket.AI.Jobs.PruneFiles},
             {"* * * * *", Ket.AI.Satisfaction.Jobs.Sweep},
             {"17 3 * * *", Ket.AI.Satisfaction.Jobs.Train},
             {"47 3 * * *", Ket.AI.Satisfaction.Jobs.Evaluate},
             {"*/10 * * * *", Ket.AI.Jobs.EvalSweep},
             {"* * * * *", Ket.AI.Jobs.VideoSweep},
             {"* * * * *", Ket.AI.Jobs.FeedbackTriage},
             {"13 4 * * *", Ket.AI.Jobs.FeedbackRecluster},
             {"13 4 * * *", Ket.Crashes.Jobs.PruneArtifacts},
             {"* * * * *", Ket.Crashes.Jobs.IgnoreConditions},
             {"5 * * * *", Ket.Crashes.Jobs.Digest},
             {"41 3 * * *", Ket.Crashes.Jobs.PruneAttachments},
             {"*/2 * * * *", Ket.Crashes.Jobs.ImportPoll},
             {"13 0 * * *", Ket.Audit.Jobs.Checkpoint},
             {"* * * * *", Ket.Audit.Jobs.Deliver},
             {"7 * * * *", Ket.Agent.Jobs.AnomalyScan},
             {"3 * * * *", Ket.Agent.Jobs.Digest},
             {"* * * * *", Ket.Ops.Reports.Jobs.Tick},
             {"*/15 * * * *", Ket.Ops.Dashboards.Jobs.WarmViews},
             {"23 * * * *", Ket.Analytics.Janitor},
             {"43 2 * * *", Ket.Analytics.Jobs.Backup},
             {"*/5 * * * *", Ket.Integrations.Jobs.Health},
             {"* * * * *", Ket.Integrations.Jobs.Pull},
             {"* * * * *", Ket.Integrations.Jobs.Heartbeat},
             {"29 4 * * *", Ket.Proxy.Jobs.RefreshRanges},
             {"* * * * *", Ket.AlertRules.Jobs.Evaluate},
             {"*/5 * * * *", Ket.Backups.Jobs.Reap},
             {"* * * * *", Ket.Backups.Jobs.Tick},
             {"* * * * *", Ket.Messaging.Jobs.BroadcastTick},
             {"*/15 * * * *", Ket.Messaging.Jobs.AudienceLists},
             {"*/10 * * * *", Ket.Growth.Jobs.ReferralConversions},
             {"*/15 * * * *", Ket.Messaging.Sync.Jobs.AudienceSync},
             {"*/15 * * * *", Ket.AdSpend.Jobs.Schedule},
             {"37 5 * * *", Ket.AdSpend.Jobs.Daily},
             {"47 3 * * *", Ket.Annotations.Jobs.Prune},
             {"* * * * *", Ket.Obs.Jobs.ProductMetrics},
             {"* * * * *", Ket.Krm.Rollup},
             {"* * * * *", Ket.Railway.Poller},
             {"* * * * *", Ket.Railway.Jobs.Autoscale},
             {"*/5 * * * *", Ket.Railway.Jobs.OAuthRefresh},
             {"* * * * *", Ket.Cloudflare.Poller},
             {"11 * * * *", Ket.Grafana.Sync},
             {"*/5 * * * *", Ket.Feedback.Jobs.FormPoll},
             {"* * * * *", Ket.Forges.Jobs.Poll},
             {"* * * * *", Ket.GitSource.Jobs.Poll},
             {"29 4 * * *", Ket.Docs.Jobs.Refresh},
             {"41 * * * *", Ket.DataRequests.Jobs.Sweep},
             {"27 * * * *", Ket.Peering.Jobs.Sweep},
             {"47 4 * * *", Ket.Legal.Jobs.Daily},
             {"17 * * * *", Ket.Legal.Jobs.Sweep}
           ] =
             Keyword.fetch!(opts[:plugins], Oban.Cron)[:crontab]

    # a squash may run past the default 60 min: Lifeline must not rescue it into a second copy
    assert Keyword.fetch!(opts[:plugins], Oban.Plugins.Lifeline)[:rescue_after] == :timer.hours(3)
    # retention is Ket.Jobs.Prune (7 d finished, 30 d dead letters), not the one-max_age Pruner
    refute Keyword.has_key?(opts[:plugins], Oban.Plugins.Pruner)

    other = Ket.Jobs.options(false, Ket.Application.jobs())
    assert {other[:queues], other[:plugins], other[:peer]} == {[], [], false}
    assert Ket.Jobs.child_specs([roles: [:jobs]], []) == []
  end

  test "one incomplete squash at a time, whatever its schedule" do
    {:ok, a} = Oban.insert(Ket.Jobs.name(), Squash.new(%{}))
    {:ok, b} = Oban.insert(Ket.Jobs.name(), Squash.new(%{}, schedule_in: 3_600))
    assert b.conflict? and a.id == b.id
    assert a.queue == "ch_maint"
  end

  test "perform runs the squash against the configured database" do
    fx = F.setup_db()
    Application.put_env(:ket, Ket.Users, ch: fx.w, database: fx.db)

    on_exit(fn ->
      Application.delete_env(:ket, Ket.Users)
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
