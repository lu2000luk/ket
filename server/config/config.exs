import Config

# Adapter-neutral migration defaults (01 §5.3): ID-typed primary/foreign keys, usec UTC timestamps.
config :ket, Ket.Repo.PG,
  priv: "priv/repo",
  migration_primary_key: [type: :uuid],
  migration_timestamps: [type: :utc_datetime_usec]

config :ket, Ket.Repo.Lite,
  priv: "priv/repo",
  # Oban picks its migrator by adapter module and does not know ours
  migrator: Oban.Migrations.SQLite,
  migration_primary_key: [type: :binary, null: false],
  migration_timestamps: [type: :utc_datetime_usec]

# every log line of a public request carries its req_ id (13 §12.1)
config :logger, :default_formatter, metadata: [:request_id]

# Ket's own traces stay off until config/runtime.exs sees KET_TELEMETRY_OTLP_ENDPOINT (Ket.Telemetry.Otel); the SDK's
# default would export to localhost:4318
config :opentelemetry, traces_exporter: :none

# os_mon only for disksup (the WAL free-disk gate, Ket.Ingest.WAL.Log)
config :os_mon, start_cpu_sup: false, start_memsup: false

# UA parsing (02 §3.5): the Matomo device-detector regexes committed in priv/ua_inspector (see NOTICE); refreshing
# them is a dev step (`mix ua_inspector.download --force`), never a runtime download
config :ua_inspector, init: {Ket.Ingest.UA, :configure}

# GeoIP loader (Ket.Ingest.Geo): load failures only, never addresses
config :locus, log_level: :error

# script cron schedules run in IANA time zones (Ket.Scripts.Schedules)
config :elixir, :time_zone_database, Tz.TimeZoneDatabase

# ingest's event hooks (03 §6.3): the scripts context, by config (it depends on ingest); stored-history counter
# bootstrap from ClickHouse
config :ket, Ket.Ingest.FanOut,
  event_hooks: Ket.Scripts.EventHooks,
  observers: [Ket.Messaging.InApp],
  journeys: Ket.Messaging.Journeys.Triggers

config :ket, Ket.Scripts.EventHooks, counts_source: Ket.Scripts.EventHooks.StoredCounts

# a custom AI provider's conversion script must register both directions (04 §4.4); one script per custom
# journey node slug in an env (05 §11.1.1)
config :ket, Ket.Scripts.Deployments,
  deploy_checks: [
    Ket.AI.Adapter.Custom,
    Ket.Messaging.ScriptProviders,
    Ket.Messaging.Journeys.CustomNodes
  ]

# a push that moves an env's deployed commit validates the repo templates it changes (05 §11.5.1); every branch push
# validates the UI Kit items it holds, UI changes to protected envs wait for a deploy request and the env's UI
# versions follow its deployed commit (19 §4.2); pushes compile new UI items before the ref update (19 §6)
config :ket, Ket.Scripts.GitDeploy,
  tree_checks: [Ket.Messaging.Templates.RepoSource, Ket.UiKit.Source, Ket.Legal.RepoSource],
  deploy_gates: [Ket.UiKit.Source],
  deploy_hooks: [Ket.UiKit.Source, Ket.Legal.RepoSource, Ket.GitSource],
  prebuilds: [Ket.UiKit.Source]

# 14 §7: forge webhooks also reach the projects whose primary repository is there, and what changes in Ket first (a
# rollback, a canary's end) is committed there afterwards (neither context can depend on Ket.GitSource)
config :ket, forge_listeners: [Ket.GitSource], forge_writer: Ket.GitSource

# R-15: a branch flag write is a deploy (Ket.Flags cannot depend on Ket.Scripts, which evaluates flags)
config :ket, Ket.Flags.Store, branch_routing: Ket.Scripts.BranchRouting

# the KRM self-monitor's local socket serves the agent API routes (26 §10.1; Ket.Krm cannot depend on KetWeb)
config :ket, Ket.Krm.Local, plug: KetWeb.Krm.Local

# messaging email (05 §11.4): Swoosh adapters post through Ket.Egress (SSRF guard); no local mailbox process
config :swoosh, api_client: Ket.Messaging.Email.ApiClient, local: false

import_config "#{config_env()}.exs"
