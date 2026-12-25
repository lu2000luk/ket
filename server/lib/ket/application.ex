defmodule Ket.Application do
  @moduledoc false
  use Application

  require Logger

  alias Ket.CLI.Standalone

  use Boundary,
    deps: [
      Ket.AdSpend,
      Ket.Annotations,
      Ket.AI,
      Ket.Accounts,
      Ket.AlertRules,
      Ket.Agent,
      Ket.Analytics,
      Ket.Audit,
      Ket.Backups,
      Ket.Behavior,
      Ket.Boot,
      Ket.CLI,
      Ket.Cloudflare,
      Ket.Cluster,
      Ket.Cohorts,
      Ket.Compliance,
      Ket.Computed,
      Ket.ConfigVars,
      Ket.Connectors,
      Ket.Crashes,
      Ket.DataRequests,
      Ket.Docs,
      Ket.Experiments,
      Ket.Feedback,
      Ket.Flags,
      Ket.Forges,
      Ket.Git,
      Ket.GitSource,
      Ket.Grafana,
      Ket.Growth,
      Ket.Idempotency,
      Ket.Ingest,
      Ket.Insights,
      Ket.Integrations,
      Ket.Jobs,
      Ket.Keys,
      Ket.Krm,
      Ket.Legal,
      Ket.Live,
      Ket.Maintenance,
      Ket.Messaging,
      Ket.Messaging.Sync,
      Ket.Obs,
      Ket.Obs.Federation,
      Ket.Ops,
      Ket.Otel,
      Ket.Peering,
      Ket.Pipelines,
      Ket.Policies,
      Ket.Proxy,
      Ket.Railway,
      Ket.Revenue,
      Ket.Roles,
      Ket.Scripts,
      Ket.Secrets,
      Ket.Telemetry,
      Ket.Traces,
      Ket.UiKit,
      Ket.Users,
      Ket.Vault,
      Ket.Webhooks,
      KetWeb
    ]

  alias Ket.Cluster.Drain
  alias Ket.Messaging.Journeys.Triggers, as: JourneyTriggers
  alias Ket.Messaging.Log, as: MessagingLog
  alias Ket.Messaging.Sync, as: MessagingSync
  alias Ket.Messaging.Templates, as: MessagingTemplates
  alias Ket.Obs.Federation, as: ObsFederation
  alias Ket.Ops.Reports.Runner, as: ReportsRunner
  alias Ket.Otel.Export, as: OtlpExport
  alias Ket.Railway.Roles, as: RegionRoles
  alias KetWeb.Edge.OtlpGrpc

  @impl true
  def start(_type, _args) do
    boot = Application.get_env(:ket, :boot, [])

    # the single-file binary (11 §9.2, §11): a command runs here and halts; no arguments or `start` is the server
    if Standalone.standalone?() do
      case Standalone.mode(Standalone.argv()) do
        :server -> standalone_server(boot)
        {:command, argv} -> Standalone.main(argv)
      end
    end

    start_server(boot)
  end

  defp standalone_server(boot) do
    # Burrito boots with `-s elixir start_cli` and no `--no-halt`: once boot ends, Kernel.CLI runs the empty argv and
    # halts after its at_exit hooks, so this one holds it (`ket-server stop` ends the VM through init:stop instead)
    System.at_exit(fn
      0 -> Process.sleep(:infinity)
      _ -> :ok
    end)

    case Standalone.start_distribution(System.get_env(), boot[:data_dir]) do
      :ok -> :ok
      {:error, message} -> Logger.warning("ket-server remote is unavailable: " <> message)
    end
  end

  defp start_server(boot) do
    # a release node drains on SIGTERM before it stops (08 §6 rolling upgrades); tests and mix runs keep OTP's handler
    if System.get_env("RELEASE_NAME") != nil and not Standalone.standalone?() do
      case Drain.install(boot[:drain_delay_ms] || 5_000) do
        :ok ->
          :ok

        {:error, reason} ->
          Logger.warning("SIGTERM drain handler not installed: #{inspect(reason)}")
      end
    end

    if boot[:wal_fsync] == :none and :edge in Keyword.get(boot, :roles, []),
      do: Logger.warning("ingest acks are not durable: the WAL never fsyncs (KET_WAL_FSYNC=none)")

    # Ket's own traces (08 §8.2): instrumentation only when KET_TELEMETRY_OTLP_ENDPOINT is set
    Ket.Telemetry.setup_tracing()

    start_supervisor(boot)
  end

  defp start_supervisor(boot) do
    case RegionRoles.boot_region(boot) do
      nil -> Supervisor.start_link(children(boot), strategy: :one_for_one, name: Ket.Supervisor)
      region -> start_in_region(boot, region)
    end
  end

  # 27 §13: on Railway with KET_ROLES unset, the roles come from `railway.region_roles` in the app DB, so the repo,
  # migrations and stored settings start first and every child that reads the roles after they are known
  defp start_in_region(boot, region) do
    with {:ok, sup} <-
           Supervisor.start_link(head(boot), strategy: :one_for_one, name: Ket.Supervisor) do
      boot = RegionRoles.at_boot(boot, region)

      Application.put_env(
        :ket,
        :boot,
        Keyword.merge(
          Application.get_env(:ket, :boot, []),
          Keyword.take(boot, [:roles, :roles_source])
        )
      )

      start_children(sup, rest(boot))
    end
  end

  defp start_children(sup, specs) do
    Enum.reduce_while(specs, {:ok, sup}, fn spec, ok ->
      case Supervisor.start_child(sup, spec) do
        {:ok, _} -> {:cont, ok}
        {:error, reason} -> {:halt, stop_with(sup, reason)}
      end
    end)
  end

  defp stop_with(sup, reason) do
    Supervisor.stop(sup)
    {:error, reason}
  end

  @doc false
  # admin first: liveness must answer (and readiness report `migrations: pending`) while boot migrates
  def children(boot), do: head(boot) ++ rest(boot)

  defp head(boot),
    do: admin(boot) ++ Ket.Telemetry.child_specs(boot) ++ Ket.Boot.child_specs(boot)

  # everything that reads the roles
  defp rest(boot) do
    # after Ket.PubSub: the result cache subscribes to overrides changes
    # after Oban: a stored analytics write freeze pauses this node's queues at start (11 §10.5)
    Ket.Telemetry.poller_specs(boot) ++
      Ket.Cluster.child_specs(boot) ++
      Ket.Railway.child_specs(boot) ++
      keys(boot) ++
      [Ket.Insights, Ket.Cohorts] ++
      Ket.Jobs.child_specs(boot, jobs()) ++
      [{Ket.Analytics.Freeze, load: boot[:app_db_url] != nil}] ++
      Ket.Roles.child_specs(Keyword.fetch!(boot, :roles)) ++ public(boot) ++ otlp_grpc(boot)
  end

  # OTLP/gRPC (12 §6.2): its own Cowboy listener on edge nodes, only when KET_OTLP_GRPC_PORT is set
  defp otlp_grpc(boot) do
    if :edge in boot[:roles],
      do: OtlpGrpc.child_specs(boot[:otlp_grpc_port]),
      else: []
  end

  # last, so it stops first; every node with a request-serving role answers the public prefixes (01 §2.3)
  defp public(boot) do
    if Application.get_env(:ket, :start_public, true) and
         Enum.any?(boot[:roles], &(&1 in [:edge, :api, :ai])),
       do: [
         KetWeb.PathDispatch.child_spec(
           port: boot[:http_port],
           # `::` (dual stack) on Railway (27 §4)
           ip: Ket.Railway.listen_ip(),
           roles: boot[:roles],
           acceptors: boot[:http_acceptors],
           max_connections: boot[:http_max_connections]
         )
       ],
       else: []
  end

  # every role authenticates keys, so the cache is per node, not per role subtree; it loads after migrations
  defp keys(boot) do
    # agent runs live on the node that started them (07 §5.1)
    # alert node metrics: every node publishes and keeps every node's (12 §4.2)
    # per-env OTLP export: scripts, the AI proxy and the crash pipeline report on any node (12 §6.3)
    # the analytics side of the delivery log, batched per node (05 §2.4)
    # KRM agent contact times per node, flushed every 15 s with the offline sweep (26 §9.1)
    [
      {Phoenix.PubSub, name: Ket.PubSub},
      # request trace settings cache, expression error counters and write budgets (13 §16)
      Ket.Traces,
      {Ket.Keys.Cache, load: boot[:app_db_url] != nil},
      # maintenance mode (13 §8.6): the stored state and KET_MAINTENANCE, read on every request
      {Ket.Maintenance, load: boot[:app_db_url] != nil},
      # dashboard login rate limits and Argon2 slots (01 §4.4)
      Ket.Accounts,
      # decrypted secret values for the scripts bridge, 60 s (03 §11)
      Ket.Secrets.Cache,
      # unwrapped data keys of the KMS/Vault backend, 10 min (01 §13)
      Ket.Vault.Cache,
      # config var snapshots per env: `config.get`, config by reference (03 §4.3, §11)
      Ket.ConfigVars.Cache,
      # identity hot map: owners and every reader of canonical ids (02 §8.3, §8.5)
      Ket.Users,
      Ket.Computed.Cache,
      Ket.Computed.Results,
      # app-DB connector pools: scripts nodes (appdb.query) and api nodes (connectors.query) (03 §12.2)
      Ket.Connectors,
      # flag snapshots: the edge evaluates, the API serves flags.evaluate (05 §6.1)
      Ket.Flags.Snapshot,
      # referral and tracked-link redirect cache (05 §14.1-§14.2)
      Ket.Growth,
      # every node reads hook handlers (edge routes, ingest); scripts nodes invoke them (03 §6.3)
      {Ket.Scripts.Dispatch.Registry, load: boot[:app_db_url] != nil},
      # durable .background hooks fired on this node become Oban jobs, batched (03 §10.1)
      Ket.Scripts.Dispatch.DurableBuffer,
      # every node loads Elixir hook modules and plugins: they run where the hook is dispatched (03 §13)
      # reads `config :ket, :boot` at init: the stored instance settings are merged by then
      {Ket.Scripts.ElixirHooks, load: boot[:app_db_url] != nil}
    ] ++
      Ket.Peering.child_specs() ++
      Ket.Krm.child_specs(load: boot[:app_db_url] != nil) ++
      Ket.Grafana.child_specs(load: boot[:app_db_url] != nil) ++
      Ket.Scripts.child_specs() ++
      Ket.Git.child_specs() ++
      [
        KetWeb.Edge.ComputedStream,
        # the Finch pool of the `/docs` proxy to KET_DOCS_UPSTREAM (30 §13.2)
        KetWeb.Docs,
        # every node: the active local docs tree, swapped on docs:active (30 §14.3)
        {Ket.Docs.Store, load: boot[:app_db_url] != nil},
        # every node: edge nodes publish the live tail, api nodes hold the viewers (02 §6.9)
        Ket.Ingest.Tail,
        # every node: ingest folds live board points, api nodes hold the streams (26 §16.1)
        Ket.Live
      ] ++
      if(OtlpExport.enabled?(), do: [OtlpExport], else: []) ++
      Ket.Agent.child_specs() ++
      ObsFederation.child_specs() ++
      Ket.AlertRules.child_specs() ++
      Ket.Integrations.child_specs() ++
      Ket.Cloudflare.child_specs() ++
      Ket.Annotations.child_specs() ++
      MessagingLog.child_specs() ++
      MessagingTemplates.child_specs() ++
      JourneyTriggers.child_specs() ++
      Ket.UiKit.child_specs()
  end

  @doc false
  # every context's Oban queues and crontab (`Ket.Jobs`)
  def jobs,
    do: [
      Ket.Users.jobs(),
      Ket.Webhooks.jobs(),
      Ket.Compliance.jobs(),
      Ket.Cohorts.jobs(),
      Ket.Pipelines.jobs(),
      Ket.Scripts.jobs(),
      Ket.Ingest.jobs(),
      Ket.Revenue.jobs(),
      Ket.Behavior.jobs(),
      Ket.Experiments.jobs(),
      Ket.Policies.jobs(),
      Ket.Secrets.jobs(),
      Ket.Connectors.jobs(),
      Ket.Git.jobs(),
      Ket.Flags.jobs(),
      Ket.Idempotency.jobs(),
      Ket.AI.jobs(),
      Ket.Crashes.jobs(),
      Ket.Audit.jobs(),
      Ket.Agent.jobs(),
      ReportsRunner.jobs(),
      Ket.Analytics.jobs(),
      Ket.Integrations.jobs(),
      Ket.Proxy.jobs(),
      Ket.AlertRules.jobs(),
      Ket.Backups.jobs(),
      Ket.Messaging.jobs(),
      Ket.Growth.jobs(),
      MessagingSync.jobs(),
      Ket.AdSpend.jobs(),
      Ket.Annotations.jobs(),
      Ket.Obs.jobs(),
      Ket.Krm.jobs(),
      Ket.Railway.jobs(),
      Ket.Cloudflare.jobs(),
      Ket.Grafana.jobs(),
      Ket.Feedback.jobs(),
      Ket.Forges.jobs(),
      Ket.GitSource.jobs(),
      Ket.Docs.jobs(),
      Ket.DataRequests.jobs(),
      Ket.Peering.jobs(),
      Ket.Legal.jobs()
    ]

  # tests exercise the plug directly; the listener would collide on the fixed port
  defp admin(boot) do
    if Application.get_env(:ket, :start_admin, true),
      do: [KetWeb.Admin.child_spec(boot[:admin_port])],
      else: []
  end
end
