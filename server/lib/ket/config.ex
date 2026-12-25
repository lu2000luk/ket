defmodule Ket.Config do
  @moduledoc """
  Boot config parse/validate (NimbleOptions), role set, redacted dump.

  `from_env/2` turns `KET_*` env vars into a validated keyword list that
  config/runtime.exs stores under `config :ket, :boot`. Errors are one line
  naming the var, what was expected and what was given.
  """
  use Boundary, deps: [Ket.Cluster, Ket.Repo, Ket.Vault], exports: [Instance]

  require Logger

  alias Ket.Cluster.Railway
  alias Ket.Vault.KMS

  @roles ~w(edge api query ai scripts jobs state)a
  # KET_ANALYTICS_DB (11 §5); equals `Ket.Analytics.names/0` (Ket.ConfigTest), each backend issue adds its name
  @analytics_dbs ~w(clickhouse duckdb doris)a

  @schema [
    roles: [type: {:list, {:in, @roles}}, default: @roles],
    public_url: [type: {:or, [:string, nil]}],
    source_url: [type: {:or, [:string, nil]}],
    http_port: [type: :non_neg_integer, default: 8080],
    admin_port: [type: :non_neg_integer, default: 9090],
    otlp_grpc_port: [type: {:or, [:non_neg_integer, nil]}],
    secret_key_base: [type: {:or, [:string, nil]}],
    encryption_keys: [type: {:or, [{:list, :any}, nil]}],
    kms_uri: [type: {:or, [:string, nil]}],
    app_db_url: [type: {:or, [:string, nil]}],
    app_db_read_url: [type: {:or, [:string, nil]}],
    app_db_pool_size: [type: :pos_integer, default: 20],
    analytics_db: [type: {:in, @analytics_dbs}, default: :clickhouse],
    ch_url: [type: {:or, [:string, nil]}],
    valkey_url: [type: {:or, [:string, nil]}],
    smtp_url: [type: {:or, [:string, nil]}],
    ch_read_url: [type: {:or, [:string, nil]}],
    ch_cluster: [type: {:or, [:string, nil]}],
    ch_canon_fn: [type: :string, default: "ket_canon"],
    ch_user: [type: {:or, [:string, nil]}],
    ch_password: [type: {:or, [:string, nil]}],
    duckdb_path: [type: :string, default: "/var/lib/ket/analytics.duckdb"],
    duckdb_memory_limit: [type: {:or, [:string, nil]}],
    duckdb_threads: [type: {:or, [:pos_integer, nil]}],
    duckdb_backups: [type: :non_neg_integer, default: 2],
    doris_url: [type: {:or, [:string, nil]}],
    doris_read_url: [type: {:or, [:string, nil]}],
    doris_http_url: [type: {:or, [:string, nil]}],
    doris_user: [type: {:or, [:string, nil]}],
    doris_password: [type: {:or, [:string, nil]}],
    doris_replication: [type: :pos_integer, default: 1],
    doris_udf_url: [type: {:or, [:string, nil]}],
    auto_migrate: [type: :boolean, default: true],
    stop_on_role_failure: [type: :boolean, default: true],
    drain_delay_ms: [type: :non_neg_integer, default: 5_000],
    cluster_strategy: [type: {:in, [:none, :gossip, :k8s_dns, :epmd, :railway]}, default: :none],
    cluster_query: [type: {:or, [:string, nil]}],
    dist_port: [type: {:or, [:pos_integer, nil]}],
    workerd_bin: [type: :string, default: "workerd"],
    workerd_procs: [type: :pos_integer, default: 1],
    workerd_memory_max: [type: :pos_integer, default: 1_073_741_824],
    workerd_mode: [type: {:in, [:process, :nocgroup]}, default: :process],
    scripts_max_inflight: [type: :pos_integer, default: 256],
    scripts_sandbox_procs: [type: :non_neg_integer, default: 1],
    render_max_concurrency: [type: :pos_integer, default: 2],
    render_fonts_dir: [type: {:or, [:string, nil]}],
    legal_template_max_kb: [type: {:in, 1..4096}, default: 256],
    legal_pdf_max_mb: [type: {:in, 1..100}, default: 25],
    legal_pages_per_second: [type: {:in, 1..10_000}, default: 20],
    legal_assist_max_kb: [type: {:in, 1..4096}, default: 400],
    legal_assist_max_pages: [type: {:in, 1..10_000}, default: 500],
    legal_assist_docx_max_mb: [type: {:in, 1..64}, default: 16],
    legal_assist_per_minute: [type: {:in, 1..1000}, default: 10],
    legal_assist_timeout_s: [type: {:in, 10..1800}, default: 300],
    external_hook_max_bytes: [type: :pos_integer, default: 262_144],
    external_hook_ctx_ttl_s: [type: :pos_integer, default: 900],
    external_hook_max_timeout_ms: [type: :pos_integer, default: 30_000],
    git_test_max_cases: [type: :pos_integer, default: 200],
    scripts_wal_hook_max_bytes: [type: :pos_integer, default: 2 * 1024 * 1024 * 1024],
    scripts_wal_hook_max_lag_s: [type: :pos_integer, default: 3600],
    plugins_enabled: [type: :boolean, default: true],
    plugins_dir: [type: {:or, [:string, nil]}],
    scripts_allow_http: [type: :boolean, default: false],
    esbuild_bin: [type: :string, default: "esbuild"],
    tsc_bin: [type: :string, default: "tsc"],
    esm_url: [type: :string, default: "https://esm.sh"],
    tailwind_bin: [type: :string, default: "tailwindcss"],
    ui_vendor_dir: [type: :string, default: "/opt/ket/ui-vendor"],
    ui_compile_concurrency: [type: :pos_integer, default: 2],
    ui_npm_registry: [type: :string, default: "https://registry.npmjs.org"],
    http_acceptors: [type: :pos_integer, default: 256],
    http_max_connections: [type: :pos_integer, default: 16_384],
    ingest_max_inflight: [type: :pos_integer, default: 4096],
    ingest_trusted_proxies: [type: {:list, :string}, default: []],
    trusted_proxies: [type: {:list, :string}, default: []],
    client_ip_headers: [type: {:list, :string}, default: ["auto"]],
    geo_headers: [
      type: {:in, [:auto, :off, :cloudflare, :vercel, :cloudfront, :fastly, :custom]},
      default: :auto
    ],
    geo_source: [
      type: {:in, [:headers_then_geoip, :geoip, :headers]},
      default: :headers_then_geoip
    ],
    geo_custom_headers: [type: {:list, :string}, default: []],
    proxy_ranges_auto_update: [type: :boolean, default: true],
    ingest_skew_threshold_ms: [type: :non_neg_integer, default: 60_000],
    ingest_sync_hook_max_ms: [type: :pos_integer, default: 1_000],
    ingest_region_header: [type: {:or, [:string, nil]}],
    ingest_region_subdivision_header: [type: {:or, [:string, nil]}],
    geoip_db: [type: :string, default: "/var/lib/ket/geoip/dbip-city-lite.mmdb"],
    geoip_asn_db: [type: :string, default: "/var/lib/ket/geoip/dbip-asn-lite.mmdb"],
    geoip_auto_update: [type: :boolean, default: true],
    ai_catalog_sync: [type: :boolean, default: true],
    wal_dir: [type: :string, default: "/var/lib/ket/wal"],
    wal_max_bytes: [type: :pos_integer, default: 20 * 1024 * 1024 * 1024],
    forward_max_lag_s: [type: :pos_integer, default: 900],
    forward_max_lag_bytes: [type: :pos_integer, default: 512 * 1024 * 1024],
    forward_pending_bytes: [type: :pos_integer, default: 16 * 1024 * 1024],
    forward_stats_days: [type: :pos_integer, default: 7],
    wal_fsync: [type: {:in, [:group, :interval_10ms, :none]}, default: :group],
    crash_spool_max_bytes: [type: :pos_integer, default: 5 * 1024 * 1024 * 1024],
    crash_spool_retention_s: [type: :pos_integer, default: 7 * 86_400],
    query_timeout_s: [type: :pos_integer, default: 30],
    query_memory_max_bytes: [type: :pos_integer, default: 2_000_000_000],
    session_ttl_days: [type: :pos_integer, default: 14],
    oauth_refresh_ttl_days: [type: :pos_integer, default: 30],
    crash_attachment_retention_days: [type: :pos_integer, default: 30],
    debug_artifact_retention_days: [type: :pos_integer, default: 180],
    ai_conversation_retention_days: [type: :pos_integer, default: 90],
    job_history_retention_days: [type: :pos_integer, default: 30],
    webhook_delivery_retention_days: [type: :pos_integer, default: 30],
    webhook_disable_after_days: [type: :pos_integer, default: 5],
    upload_max_mb: [type: :pos_integer, default: 200],
    symbolizer_bin: [type: :string, default: "ket-symbolizer"],
    symbolizer_memory_max: [type: :pos_integer, default: 1_610_612_736],
    symbolizer_threads: [type: :pos_integer, default: 2],
    symbolizer_mode: [type: {:in, [:process, :nocgroup]}, default: :process],
    symcache_dir: [type: :string, default: "/var/lib/ket/symcache"],
    krm_bin: [type: :string, default: "/opt/ket/krm/krm"],
    krm_socket: [type: {:or, [:string, nil]}],
    krm_dist_dir: [type: :string, default: "/opt/ket/krm"],
    krm_image: [type: {:or, [:string, nil]}],
    krm_downloads_per_hour: [type: {:in, 1..100_000}, default: 60],
    symcache_max_bytes: [type: :pos_integer, default: 10 * 1024 * 1024 * 1024],
    webhooks_allow_private_network: [type: :boolean, default: false],
    exports_allow_private_network: [type: :boolean, default: false],
    grafana_import_max_kb: [type: :pos_integer, default: 8192],
    grafana_import_timeout_ms: [type: :pos_integer, default: 15_000],
    connectors_allow_local_files: [type: :boolean, default: false],
    storage_url: [type: :string, default: "file:///var/lib/ket/objects"],
    ai_resp_cache_mb: [type: :pos_integer, default: 256],
    mcp_profile: [type: {:in, [:full, :docs_only]}, default: :full],
    mcp_public_docs: [type: :boolean, default: false],
    docs_upstream: [type: {:or, [:string, nil]}],
    docs_public_url: [type: {:or, [:string, nil]}],
    docs_mcp: [type: {:or, [:string, nil]}],
    docs_auto_refresh: [type: {:in, [:off, :daily, :weekly]}, default: :off],
    docs_bundle_url: [type: {:or, [:string, nil]}],
    peering_requests: [type: :boolean, default: false],
    instance_name: [type: {:or, [:string, nil]}],
    peering_window_s: [type: :pos_integer, default: 1800],
    peering_request_ttl_s: [type: :pos_integer, default: 86_400],
    peering_requests_per_hour: [type: :pos_integer, default: 10],
    peering_max_pending: [type: :pos_integer, default: 50],
    peering_poll_s: [type: :pos_integer, default: 5],
    peering_handshake_s: [type: :pos_integer, default: 3600],
    peering_timeout_ms: [type: :pos_integer, default: 10_000],
    peering_max_answer_mb: [type: :pos_integer, default: 32],
    peering_max_hello_kb: [type: :pos_integer, default: 256],
    peering_allow_http: [type: :boolean, default: false],
    peering_polls_per_min: [type: :pos_integer, default: 60],
    peering_keep_days: [type: :pos_integer, default: 90],
    peering_max_grace_days: [type: :pos_integer, default: 30],
    peering_call_timeout_ms: [type: :pos_integer, default: 60_000],
    peering_sync_page: [type: :pos_integer, default: 5000],
    peering_sync_overlap_s: [type: :non_neg_integer, default: 600],
    peering_reconcile_h: [type: :pos_integer, default: 24],
    peering_reconcile_days: [type: :pos_integer, default: 7],
    peering_dsr_log_days: [type: :pos_integer, default: 365],
    allow_dashboard_upload_elixir_plugins: [type: :boolean, default: false],
    allow_dashboard_restart: [type: {:or, [:boolean, nil]}],
    hook_cache_max_mb: [type: :pos_integer, default: 64],
    traces: [type: :boolean, default: true],
    traces_max_per_s: [type: :pos_integer, default: 200],
    valkey_url: [type: {:or, [:string, nil]}],
    data_dir: [type: :string, default: "/var/lib/ket"],
    secrets_dir: [type: {:or, [:string, nil]}],
    backup_staging_dir: [type: :string, default: "/var/lib/ket/backups"],
    telemetry_otlp_endpoint: [type: {:or, [:string, nil]}],
    telemetry_sample_ratio: [type: :float, default: 0.01],
    telemetry_ai_sample_ratio: [type: :float, default: 0.001],
    railway: [type: {:in, [:auto, :off]}, default: :auto],
    railway_token: [type: {:or, [:string, nil]}],
    railway_api_url: [type: :string, default: "https://backboard.railway.com/graphql/v2"],
    cloudflare_api_url: [type: :string, default: "https://api.cloudflare.com/client/v4"],
    cloudflare_api_timeout_ms: [type: {:in, 1_000..120_000}, default: 15_000],
    cloudflare_items_per_min: [type: {:in, 1..100_000_000}, default: 200_000],
    cloudflare_dedupe_s: [type: {:in, 0..86_400}, default: 900],
    cloudflare_max_destinations: [type: {:in, 1..1_000}, default: 50],
    cloudflare_max_installs: [type: {:in, 1..100}, default: 10],
    cloudflare_token_check_timeout_ms: [type: {:in, 1_000..300_000}, default: 30_000],
    cloudflare_token_warn_days: [type: {:in, 1..90}, default: 7],
    cloudflare_api_max_pages: [type: {:in, 1..200}, default: 20],
    cloudflare_max_accounts: [type: {:in, 1..200}, default: 20],
    cloudflare_max_services: [type: {:in, 1..10_000}, default: 200],
    cloudflare_flush_s: [type: {:in, 5..3_600}, default: 60],
    cloudflare_join_window_s: [type: {:in, 1..3_600}, default: 120],
    logpush_max_body_mb: [type: {:in, 1..10_240}, default: 100],
    logpush_max_lines: [type: {:in, 1_000..10_000_000}, default: 500_000],
    logpush_timeout_s: [type: {:in, 10..3_600}, default: 120],
    logpush_edge_rows_per_s: [type: {:in, 1..100_000}, default: 500],
    logpush_max_jobs: [type: {:in, 1..1_000}, default: 50],
    # deflate reaches 1032 to 1 at most
    logpush_max_ratio: [type: {:in, 10..1_032}, default: 200],
    logpush_max_annotations: [type: {:in, 1..2_000}, default: 50],
    # what Cloudflare accepts as max_upload_interval_seconds
    logpush_upload_interval_s: [type: {:in, 30..300}, default: 30],
    cloudflare_silence_after_s: [type: {:in, 0..604_800}, default: 1_800],
    cloudflare_first_delivery_h: [type: {:in, 1..720}, default: 24],
    cloudflare_max_workers: [type: {:in, 1..1_000}, default: 200],
    cloudflare_metrics_catchup_h: [type: {:in, 1..744}, default: 24],
    cloudflare_retired_keep_days: [type: {:in, 1..3_650}, default: 30],
    cloudflare_scripts_every_s: [type: {:in, 60..21_600}, default: 900],
    cloudflare_max_traffic_zones: [type: {:in, 1..1_000}, default: 50],
    cloudflare_crashes: [type: :boolean, default: true],
    cloudflare_exception_wait_s: [type: {:in, 0..900}, default: 60],
    cloudflare_cron_grace_s: [type: {:in, 0..3_600}, default: 600],
    cloudflare_usage_every_s: [type: {:in, 600..86_400}, default: 3_600],
    cloudflare_restrict_ips: [type: :boolean, default: false]
  ]

  # {key, env var, parser, required in prod?}
  @vars [
    {:roles, "KET_ROLES", :roles, false},
    {:public_url, "KET_PUBLIC_URL", :url, true},
    # AGPL §13 source link (08 §9.8): `/api/v1/instance` `source_url`, the login page and the dashboard footer
    {:source_url, "KET_SOURCE_URL", :url, false},
    {:http_port, "KET_HTTP_PORT", :port, false},
    {:admin_port, "KET_ADMIN_PORT", :port, false},
    # OTLP gRPC listener of the edge role (12 §6.2); unset = off, 4317 by convention
    {:otlp_grpc_port, "KET_OTLP_GRPC_PORT", :port, false},
    {:secret_key_base, "KET_SECRET_KEY_BASE", :secret, true},
    # Ket.Vault keyring (01 §13): kid:base64(32 bytes), comma list, first = active
    {:encryption_keys, "KET_ENCRYPTION_KEYS", :keyring, false},
    # optional KMS/Vault KEK instead of the keyring for new data keys (01 §13, Ket.Vault.KMS)
    {:kms_uri, "KET_KMS_URI", :kms_uri, false},
    {:app_db_url, "KET_APP_DB_URL", :db_url, true},
    {:app_db_read_url, "KET_APP_DB_READ_URL", :db_url, false},
    {:app_db_pool_size, "KET_APP_DB_POOL_SIZE", :pos_int, false},
    # the analytics database (R-25, 11 §5); the KET_CH_* vars apply only to clickhouse
    {:analytics_db, "KET_ANALYTICS_DB", :analytics_db, false},
    {:ch_url, "KET_CH_URL", :url, {:analytics_db, :clickhouse}},
    {:ch_read_url, "KET_CH_READ_URL", :url, false},
    {:ch_cluster, "KET_CH_CLUSTER", :string, false},
    # the server-global canonical-id function (the ClickHouse migrator's `:canon_fn`): distinct per install sharing one
    {:ch_canon_fn, "KET_CH_CANON_FN", :ch_ident, false},
    # override the userinfo of KET_CH_URL(S), so a password needs no URL escaping
    {:ch_user, "KET_CH_USER", :string, false},
    {:ch_password, "KET_CH_PASSWORD", :secret_any, false},
    # embedded DuckDB (11 §5, §7.2): the database file (a durable volume), its memory_limit ("4GB"; default half the
    # cgroup or RAM limit) and threads (default schedulers online), and the daily backup copies kept (0 = off)
    {:duckdb_path, "KET_DUCKDB_PATH", :string, false},
    {:duckdb_memory_limit, "KET_DUCKDB_MEMORY_LIMIT", :string, false},
    {:duckdb_threads, "KET_DUCKDB_THREADS", :pos_int, false},
    {:duckdb_backups, "KET_DUCKDB_BACKUPS", :non_neg_int, false},
    # Apache Doris (11 §5, §7.4): FE over the MySQL protocol (mysql://user:pass@fe:9030/ket), optional read FE,
    # the Stream Load endpoint (default the FE host on 8030), credentials replacing the URL's userinfo,
    # replication_num of every Ket table, and where BEs fetch the ket_funnel UDAF jar
    {:doris_url, "KET_DORIS_URL", :url, {:analytics_db, :doris}},
    {:doris_read_url, "KET_DORIS_READ_URL", :url, false},
    {:doris_http_url, "KET_DORIS_HTTP_URL", :url, false},
    {:doris_user, "KET_DORIS_USER", :string, false},
    {:doris_password, "KET_DORIS_PASSWORD", :secret_any, false},
    {:doris_replication, "KET_DORIS_REPLICATION", :pos_int, false},
    {:doris_udf_url, "KET_DORIS_UDF_URL", :url, false},
    {:auto_migrate, "KET_AUTO_MIGRATE", :bool, false},
    # stop the BEAM when the role keeper gives up on a role, so the restart policy starts a fresh node (01 §12)
    {:stop_on_role_failure, "KET_STOP_ON_ROLE_FAILURE", :bool, false},
    # rolling upgrades (08 §6): on SIGTERM readiness drops and ingest answers 503 for this long before the stop
    {:drain_delay_ms, "KET_DRAIN_DELAY_MS", :non_neg_int, false},
    # libcluster (01 §7.1): none, gossip, k8s_dns (KET_CLUSTER_QUERY = the headless service), epmd (KET_CLUSTER_QUERY =
    # comma-separated node names), railway (27 §12; chosen when unset on Railway and the backends allow several nodes)
    {:cluster_strategy, "KET_CLUSTER_STRATEGY", :cluster_strategy, false},
    {:cluster_query, "KET_CLUSTER_QUERY", :string, false},
    # fixed Erlang distribution listen port (27 §12.3): read by bin/ket-entry before the VM starts (9100 on Railway)
    {:dist_port, "KET_DIST_PORT", :pos_int, false},
    # scripts runtime (03 §3.1): binary path or name on PATH, processes, cgroup memory.max in bytes
    {:workerd_bin, "KET_WORKERD_BIN", :string, false},
    {:workerd_procs, "KET_WORKERD_PROCS", :pos_int, false},
    {:workerd_memory_max, "KET_WORKERD_MEMORY_MAX", :pos_int, false},
    {:workerd_mode, "KET_WORKERD_MODE", :workerd_mode, false},
    {:scripts_max_inflight, "KET_SCRIPTS_MAX_INFLIGHT", :pos_int, false},
    {:scripts_sandbox_procs, "KET_SCRIPTS_SANDBOX_PROCS", :non_neg_int, false},
    # export renders per node on the sandbox pool (15 §6.3); the rest wait up to 10 s
    {:render_max_concurrency, "KET_RENDER_MAX_CONCURRENCY", :pos_int, false},
    # TrueType fonts for characters the bundled ones lack (legal PDFs, 22 §14.5)
    {:render_fonts_dir, "KET_RENDER_FONTS_DIR", :string, false},
    # legal documents (22 §26): one template body, one uploaded PDF
    {:legal_template_max_kb, "KET_LEGAL_TEMPLATE_MAX_KB", :pos_int, false},
    {:legal_pdf_max_mb, "KET_LEGAL_PDF_MAX_MB", :pos_int, false},
    # reads of the public legal pages per client address (22 §13.4), ten times that at once
    {:legal_pages_per_second, "KET_LEGAL_PAGES_PER_SECOND", :pos_int, false},
    # the legal helper (22 §17): text of one document, calls per member and minute, one model answer
    {:legal_assist_max_kb, "KET_LEGAL_ASSIST_MAX_KB", :pos_int, false},
    # and what a file may be: pages of a PDF, unpacked XML of a DOCX (a zip bomb is refused)
    {:legal_assist_max_pages, "KET_LEGAL_ASSIST_MAX_PAGES", :pos_int, false},
    {:legal_assist_docx_max_mb, "KET_LEGAL_ASSIST_DOCX_MAX_MB", :pos_int, false},
    {:legal_assist_per_minute, "KET_LEGAL_ASSIST_PER_MINUTE", :pos_int, false},
    {:legal_assist_timeout_s, "KET_LEGAL_ASSIST_TIMEOUT_S", :pos_int, false},
    {:external_hook_max_bytes, "KET_EXTERNAL_HOOK_MAX_BYTES", :pos_int, false},
    {:external_hook_ctx_ttl_s, "KET_EXTERNAL_HOOK_CTX_TTL_S", :pos_int, false},
    {:external_hook_max_timeout_ms, "KET_EXTERNAL_HOOK_MAX_TIMEOUT_MS", :pos_int, false},
    # ket.tests.json of one script on a forge-primary project (14 §7.5)
    {:git_test_max_cases, "KET_GIT_TEST_MAX_CASES", :pos_int, false},
    # hook WAL consumer budget (03 §10.1): past it, durable event hook invocations spill to Oban
    {:scripts_wal_hook_max_bytes, "KET_SCRIPTS_WAL_HOOK_MAX_BYTES", :pos_int, false},
    {:scripts_wal_hook_max_lag_s, "KET_SCRIPTS_WAL_HOOK_MAX_LAG_S", :pos_int, false},
    # Elixir hook modules and compiled plugins loaded into the BEAM by admins (03 §13, OD-08)
    {:plugins_enabled, "KET_PLUGINS_ENABLED", :bool, false},
    {:plugins_dir, "KET_PLUGINS_DIR", :string, false},
    # script net.fetch may send plain http:// (03 §5.5)
    {:scripts_allow_http, "KET_SCRIPTS_ALLOW_HTTP", :bool, false},
    # script builds (03 §9.2): esbuild and the TS 7 native tsc (path or name on PATH), the esm.sh base for npm imports
    {:esbuild_bin, "KET_ESBUILD_BIN", :string, false},
    {:tsc_bin, "KET_TSC_BIN", :string, false},
    {:esm_url, "KET_ESM_URL", :url, false},
    # UI Kit compiler (19 §5, §6): the Tailwind v4 standalone binary, the vendored allow-list with its lock, compiles
    # at once per node, and the npm registry ui_kit.vendor_add downloads admin-vendored packages from
    {:tailwind_bin, "KET_TAILWIND_BIN", :string, false},
    {:ui_vendor_dir, "KET_UI_VENDOR_DIR", :string, false},
    {:ui_compile_concurrency, "KET_UI_COMPILE_CONCURRENCY", :pos_int, false},
    {:ui_npm_registry, "KET_UI_NPM_REGISTRY", :url, false},
    # public listener (02 §6.2) and ingest admission control (02 §6.3, §6.5)
    {:http_acceptors, "KET_HTTP_ACCEPTORS", :pos_int, false},
    {:http_max_connections, "KET_HTTP_MAX_CONNECTIONS", :pos_int, false},
    {:ingest_max_inflight, "KET_INGEST_MAX_INFLIGHT", :pos_int, false},
    # deprecated alias of KET_TRUSTED_PROXIES (12 §3.2): still honoured, with a boot warning (Ket.Proxy.load/0)
    {:ingest_trusted_proxies, "KET_INGEST_TRUSTED_PROXIES", :cidrs, false},
    # reverse proxy / CDN trust for the whole public listener (12 §3, Ket.Proxy): CIDRs and presets, the client IP
    # header order, the CDN geo header mapping and precedence, and the daily preset range refresh
    {:trusted_proxies, "KET_TRUSTED_PROXIES", :proxies, false},
    {:client_ip_headers, "KET_CLIENT_IP_HEADERS", :ip_headers, false},
    {:geo_headers, "KET_GEO_HEADERS", :geo_headers, false},
    {:geo_source, "KET_GEO_SOURCE", :geo_source, false},
    {:geo_custom_headers, "KET_GEO_CUSTOM_HEADERS", :geo_custom_headers, false},
    {:proxy_ranges_auto_update, "KET_PROXY_RANGES_AUTO_UPDATE", :bool, false},
    {:ingest_skew_threshold_ms, "KET_INGEST_SKEW_THRESHOLD_MS", :non_neg_int, false},
    # how long the edge waits for sync event hooks before the 200 (02 §6.9)
    {:ingest_sync_hook_max_ms, "KET_INGEST_SYNC_HOOK_MAX_MS", :pos_int, false},
    # consent region from a trusted proxy's geo header, e.g. cf-ipcountry / cf-region-code (Ket.Ingest.Region)
    {:ingest_region_header, "KET_INGEST_REGION_HEADER", :string, false},
    {:ingest_region_subdivision_header, "KET_INGEST_REGION_SUBDIVISION_HEADER", :string, false},
    # GeoIP mmdb files (02 §3.4, OD-35; a MaxMind file is accepted) and the RefreshGeoIP job for the default paths
    {:geoip_db, "KET_GEOIP_DB", :string, false},
    {:geoip_asn_db, "KET_GEOIP_ASN_DB", :string, false},
    {:geoip_auto_update, "KET_GEOIP_AUTO_UPDATE", :bool, false},
    # daily model catalog sync from OpenRouter's public /models (04 §6.1); air-gapped installs set false
    {:ai_catalog_sync, "KET_AI_CATALOG_SYNC", :bool, false},
    # edge WAL (01 §6.3): directory on durable storage, disk cap (the pressure gate is 80 %), fsync mode
    {:wal_dir, "KET_WAL_DIR", :string, false},
    {:wal_max_bytes, "KET_WAL_MAX_BYTES", :pos_int, false},
    {:forward_max_lag_s, "KET_FORWARD_MAX_LAG_S", :pos_int, false},
    {:forward_max_lag_bytes, "KET_FORWARD_MAX_LAG_BYTES", :pos_int, false},
    {:forward_pending_bytes, "KET_FORWARD_PENDING_BYTES", :pos_int, false},
    {:forward_stats_days, "KET_FORWARD_STATS_DAYS", :pos_int, false},
    {:wal_fsync, "KET_WAL_FSYNC", :wal_fsync, false},
    # crash attachment spool in KET_WAL_DIR/blobs (06 §2.3)
    {:crash_spool_max_bytes, "KET_CRASH_SPOOL_MAX_BYTES", :pos_int, false},
    # spooled attachments older than this are deleted by Ket.Crashes.Janitor until #89 uploads them
    {:crash_spool_retention_s, "KET_CRASH_SPOOL_RETENTION_S", :pos_int, false},
    # limits of one dashboard, script or API read of the analytics database (01 §6.2)
    {:query_timeout_s, "KET_QUERY_TIMEOUT_S", {:int, 5, 600}, false},
    {:query_memory_max_bytes, "KET_QUERY_MEMORY_MAX_BYTES",
     {:int, 100_000_000, 1_000_000_000_000}, false},
    # retention, lifetimes and sizes an instance admin may change (01 §10.4)
    {:session_ttl_days, "KET_SESSION_TTL_DAYS", {:int, 1, 365}, false},
    {:oauth_refresh_ttl_days, "KET_OAUTH_REFRESH_TTL_DAYS", {:int, 1, 365}, false},
    {:crash_attachment_retention_days, "KET_CRASH_ATTACHMENT_RETENTION_DAYS", {:int, 1, 365},
     false},
    {:debug_artifact_retention_days, "KET_DEBUG_ARTIFACT_RETENTION_DAYS", {:int, 1, 3650}, false},
    {:ai_conversation_retention_days, "KET_AI_CONVERSATION_RETENTION_DAYS", {:int, 1, 3650},
     false},
    {:job_history_retention_days, "KET_JOB_HISTORY_RETENTION_DAYS", {:int, 1, 365}, false},
    {:webhook_delivery_retention_days, "KET_WEBHOOK_DELIVERY_RETENTION_DAYS", {:int, 1, 365},
     false},
    {:webhook_disable_after_days, "KET_WEBHOOK_DISABLE_AFTER_DAYS", {:int, 1, 90}, false},
    {:upload_max_mb, "KET_UPLOAD_MAX_MB", {:int, 1, 2048}, false},
    # ket-symbolizer sidecar on jobs nodes (06 §2.5.2): binary path or name on PATH, cgroup memory.max in bytes, worker
    # threads, process | nocgroup, the work dir, and the cap on the caches it keeps mapped
    {:symbolizer_bin, "KET_SYMBOLIZER_BIN", :string, false},
    {:symbolizer_memory_max, "KET_SYMBOLIZER_MEMORY_MAX", :pos_int, false},
    {:symbolizer_threads, "KET_SYMBOLIZER_THREADS", :pos_int, false},
    {:symbolizer_mode, "KET_SYMBOLIZER_MODE", :workerd_mode, false},
    {:symcache_dir, "KET_SYMCACHE_DIR", :string, false},
    # the self-monitor (26 §10): the KRM binary it runs, and its UDS listener (default <KET_DATA_DIR>/krm/krm.sock)
    {:krm_bin, "KET_KRM_BIN", :string, false},
    {:krm_socket, "KET_KRM_SOCKET", :string, false},
    # the binaries served at /krm/v1/download, how many of them one address may take an hour, and the image the docker
    # install command names (26 §11.4)
    {:krm_dist_dir, "KET_KRM_DIST_DIR", :string, false},
    {:krm_image, "KET_KRM_IMAGE", :string, false},
    {:krm_downloads_per_hour, "KET_KRM_DOWNLOADS_PER_HOUR", :pos_int, false},
    {:symcache_max_bytes, "KET_SYMCACHE_MAX_BYTES", :pos_int, false},
    # outbound webhooks may reach RFC 1918 / CGNAT / ULA targets (01 §13; loopback and metadata stay blocked)
    {:webhooks_allow_private_network, "KET_WEBHOOKS_ALLOW_PRIVATE_NETWORK", :bool, false},
    # batch export destinations may be private hosts (02 §12.1; loopback and metadata stay blocked)
    {:exports_allow_private_network, "KET_EXPORTS_ALLOW_PRIVATE_NETWORK", :bool, false},
    {:grafana_import_max_kb, "KET_GRAFANA_IMPORT_MAX_KB", :pos_int, false},
    {:grafana_import_timeout_ms, "KET_GRAFANA_IMPORT_TIMEOUT_MS", :pos_int, false},
    # sqlite connectors may open local files (03 §12.2; off: in Docker paths rarely exist, a typo could open Ket's)
    {:connectors_allow_local_files, "KET_CONNECTORS_ALLOW_LOCAL_FILES", :bool, false},
    # object storage (01 §7.6): file:///<absolute dir> (Ket.Storage.FS); an S3 backend is not built yet
    {:storage_url, "KET_STORAGE_URL", :storage_url, false},
    # AI response cache (04 §8.7): L1 size per node
    {:ai_resp_cache_mb, "KET_AI_RESP_CACHE_MB", :pos_int, false},
    # MCP (07 §4.4, OD-71): `docs-only` nodes serve only the docs profile; public docs need no token
    {:mcp_profile, "KET_MCP_PROFILE", :mcp_profile, false},
    {:mcp_public_docs, "KET_MCP_PUBLIC_DOCS", :bool, false},
    # the ket-docs container (30 §13.2, KetWeb.Docs): set, `/docs` is streamed to it; unset, the bundled markdown
    {:docs_upstream, "KET_DOCS_UPSTREAM", :http_url, false},
    # the agent's docs sources (30 §14.4): the public site, a docs MCP, bundle refresh
    {:docs_public_url, "KET_DOCS_PUBLIC_URL", :url, false},
    {:docs_mcp, "KET_DOCS_MCP", :docs_mcp, false},
    {:docs_auto_refresh, "KET_DOCS_AUTO_REFRESH", :docs_auto_refresh, false},
    {:docs_bundle_url, "KET_DOCS_BUNDLE_URL", :url, false},
    # Ket-to-Ket (21 §8.3-§8.4): who may ask for a pairing, the name peers see, and the timings
    {:peering_requests, "KET_PEERING_REQUESTS", :on_off, false},
    {:instance_name, "KET_INSTANCE_NAME", :string, false},
    {:peering_window_s, "KET_PEERING_WINDOW_S", :pos_int, false},
    {:peering_request_ttl_s, "KET_PEERING_REQUEST_TTL_S", :pos_int, false},
    {:peering_requests_per_hour, "KET_PEERING_REQUESTS_PER_HOUR", :pos_int, false},
    {:peering_max_pending, "KET_PEERING_MAX_PENDING", :pos_int, false},
    {:peering_poll_s, "KET_PEERING_POLL_S", :pos_int, false},
    {:peering_handshake_s, "KET_PEERING_HANDSHAKE_S", :pos_int, false},
    {:peering_timeout_ms, "KET_PEERING_TIMEOUT_MS", :pos_int, false},
    {:peering_max_answer_mb, "KET_PEERING_MAX_ANSWER_MB", :pos_int, false},
    {:peering_max_hello_kb, "KET_PEERING_MAX_HELLO_KB", :pos_int, false},
    {:peering_allow_http, "KET_PEERING_ALLOW_HTTP", :bool, false},
    {:peering_polls_per_min, "KET_PEERING_POLLS_PER_MIN", :pos_int, false},
    {:peering_keep_days, "KET_PEERING_KEEP_DAYS", :pos_int, false},
    {:peering_max_grace_days, "KET_PEERING_MAX_GRACE_DAYS", :pos_int, false},
    {:peering_call_timeout_ms, "KET_PEERING_CALL_TIMEOUT_MS", :pos_int, false},
    {:peering_sync_page, "KET_PEERING_SYNC_PAGE", :pos_int, false},
    {:peering_sync_overlap_s, "KET_PEERING_SYNC_OVERLAP_S", :non_neg_int, false},
    {:peering_reconcile_h, "KET_PEERING_RECONCILE_H", :pos_int, false},
    {:peering_reconcile_days, "KET_PEERING_RECONCILE_DAYS", :pos_int, false},
    {:peering_dsr_log_days, "KET_PEERING_DSR_LOG_DAYS", :pos_int, false},
    # hook output cache (03 §6.4): node-local size bound
    {:hook_cache_max_mb, "KET_HOOK_CACHE_MAX_MB", :pos_int, false},
    # request analysis (13 §22): the recording kill switch of this node and its kept-trace budget per second
    {:traces, "KET_TRACES", :on_off, false},
    {:traces_max_per_s, "KET_TRACES_MAX_PER_S", :pos_int, false},
    # optional Valkey/Redis (01 §6.2 L2): the AI response cache L2 (04 §8.7) and global AI rate limits (04 §10.3)
    {:valkey_url, "KET_VALKEY_URL", :url, false},
    # env-only security gates: the dashboard edits KET_PLUGINS_DIR sources (plugin_files.*) and restarts the instance
    # (instance.restart); the restart gate follows the upload gate when unset
    {:allow_dashboard_upload_elixir_plugins, "KET_ALLOW_DASHBOARD_UPLOAD_ELIXIR_PLUGINS", :bool,
     false},
    {:allow_dashboard_restart, "KET_ALLOW_DASHBOARD_RESTART", :bool, false},
    # alert email (06 §2.10): smtp[s]://[user:pass@]host[:port][?from=address] (Ket.Alerts.SMTP)
    {:smtp_url, "KET_SMTP_URL", :url, false},
    # base of the default data paths (11 §5): app.db, wal/, objects/, geoip/, symcache/, analytics.duckdb (`data_dir_defaults/1`)
    {:data_dir, "KET_DATA_DIR", :abs_path, false},
    # one file per secret var, read when the var is unset (11 §5, `with_secrets_dir/1`, `ket secrets put`)
    {:secrets_dir, "KET_SECRETS_DIR", :abs_path, false},
    # backup staging (13 §6.6, §22): staging and download backups, the SQLite snapshot copy (`VACUUM INTO`)
    {:backup_staging_dir, "KET_BACKUP_STAGING_DIR", :abs_path, false},
    # Ket's own traces (08 §8.2, Ket.Telemetry.Otel): the OTLP/HTTP base URL (off when unset) and the head sampling
    # ratios of root requests (`/ai/` has its own; ingest, flags and admin probes are never traced per request)
    {:telemetry_otlp_endpoint, "KET_TELEMETRY_OTLP_ENDPOINT", :url, false},
    {:telemetry_sample_ratio, "KET_TELEMETRY_SAMPLE_RATIO", :ratio, false},
    {:telemetry_ai_sample_ratio, "KET_TELEMETRY_AI_SAMPLE_RATIO", :ratio, false},
    # Railway (27 §4, §5, §21, Ket.Railway): detection (`off` disables it and every boot adaptation), the bootstrap
    # token stored as the instance connection on first boot, and the GraphQL endpoint (tests point it at a fake)
    {:railway, "KET_RAILWAY", :railway_mode, false},
    {:railway_token, "KET_RAILWAY_TOKEN", :secret_any, false},
    {:railway_api_url, "KET_RAILWAY_API_URL", :url, false},
    # Cloudflare (28 §22, Ket.Cloudflare): the REST and GraphQL base URL (tests point it at a fake) and how long one
    # call may take; the defaults of an OTLP destination and what an env or org may have;
    # the limits of a token check, a connection and the counters;
    # worker metrics (28 §15): workers tracked per connection, how far back a poll catches up after a pause, and how
    # long the monitor of a gone worker is kept
    {:cloudflare_api_url, "KET_CLOUDFLARE_API_URL", :url, false},
    {:cloudflare_api_timeout_ms, "KET_CLOUDFLARE_API_TIMEOUT_MS", :pos_int, false},
    {:cloudflare_items_per_min, "KET_CLOUDFLARE_ITEMS_PER_MIN", :pos_int, false},
    {:cloudflare_dedupe_s, "KET_CLOUDFLARE_DEDUPE_S", :non_neg_int, false},
    {:cloudflare_max_destinations, "KET_CLOUDFLARE_MAX_DESTINATIONS", :pos_int, false},
    {:cloudflare_max_installs, "KET_CLOUDFLARE_MAX_INSTALLS", :pos_int, false},
    {:cloudflare_token_check_timeout_ms, "KET_CLOUDFLARE_TOKEN_CHECK_TIMEOUT_MS", :pos_int,
     false},
    {:cloudflare_token_warn_days, "KET_CLOUDFLARE_TOKEN_WARN_DAYS", :pos_int, false},
    {:cloudflare_api_max_pages, "KET_CLOUDFLARE_API_MAX_PAGES", :pos_int, false},
    {:cloudflare_max_accounts, "KET_CLOUDFLARE_MAX_ACCOUNTS", :pos_int, false},
    {:cloudflare_max_services, "KET_CLOUDFLARE_MAX_SERVICES", :pos_int, false},
    {:cloudflare_flush_s, "KET_CLOUDFLARE_FLUSH_S", :pos_int, false},
    {:cloudflare_join_window_s, "KET_CLOUDFLARE_JOIN_WINDOW_S", :pos_int, false},
    # Logpush to Ket (28 §10-§12, Ket.Cloudflare.Logpush): what one request may hold and how long it may take, the edge
    # rows an env stores for requests Ket has no trace of, and the jobs an env may have
    {:logpush_max_body_mb, "KET_LOGPUSH_MAX_BODY_MB", :pos_int, false},
    {:logpush_max_lines, "KET_LOGPUSH_MAX_LINES", :pos_int, false},
    {:logpush_timeout_s, "KET_LOGPUSH_TIMEOUT_S", :pos_int, false},
    {:logpush_edge_rows_per_s, "KET_LOGPUSH_EDGE_ROWS_PER_S", :pos_int, false},
    {:logpush_max_jobs, "KET_LOGPUSH_MAX_JOBS", :pos_int, false},
    {:logpush_max_ratio, "KET_LOGPUSH_MAX_RATIO", :pos_int, false},
    {:logpush_max_annotations, "KET_LOGPUSH_MAX_ANNOTATIONS", :pos_int, false},
    {:logpush_upload_interval_s, "KET_LOGPUSH_UPLOAD_INTERVAL_S", :pos_int, false},
    # delivery health (28 §9): when a destination without deliveries is silent (0 = never), and when one that never
    # got any shows what to check
    {:cloudflare_silence_after_s, "KET_CLOUDFLARE_SILENCE_AFTER_S", :non_neg_int, false},
    {:cloudflare_first_delivery_h, "KET_CLOUDFLARE_FIRST_DELIVERY_H", :pos_int, false},
    {:cloudflare_max_workers, "KET_CLOUDFLARE_MAX_WORKERS", :pos_int, false},
    {:cloudflare_metrics_catchup_h, "KET_CLOUDFLARE_METRICS_CATCHUP_H", :pos_int, false},
    {:cloudflare_retired_keep_days, "KET_CLOUDFLARE_RETIRED_KEEP_DAYS", :pos_int, false},
    {:cloudflare_scripts_every_s, "KET_CLOUDFLARE_SCRIPTS_EVERY_S", :pos_int, false},
    {:cloudflare_max_traffic_zones, "KET_CLOUDFLARE_MAX_TRAFFIC_ZONES", :pos_int, false},
    # 28 §19: worker exceptions as crashes; how long one without details waits for them;
    # how late a cron run may arrive; how often usage is read
    {:cloudflare_crashes, "KET_CLOUDFLARE_CRASHES", :bool, false},
    {:cloudflare_exception_wait_s, "KET_CLOUDFLARE_EXCEPTION_WAIT_S", :non_neg_int, false},
    {:cloudflare_cron_grace_s, "KET_CLOUDFLARE_CRON_GRACE_S", :non_neg_int, false},
    {:cloudflare_usage_every_s, "KET_CLOUDFLARE_USAGE_EVERY_S", :pos_int, false},
    # the keys of destinations and Logpush jobs work only from Cloudflare's published addresses
    {:cloudflare_restrict_ips, "KET_CLOUDFLARE_RESTRICT_IPS", :bool, false}
  ]

  # boot settings an instance admin may also store in the app DB (`Ket.Config.Instance`): a set env var wins, then the
  # stored value, then the default. `restart`: read only when a process starts (the rest are read on each use).
  @instance [
    workerd_procs: :restart,
    workerd_memory_max: :restart,
    webhooks_allow_private_network: :live,
    exports_allow_private_network: :live,
    grafana_import_max_kb: :live,
    grafana_import_timeout_ms: :live,
    symbolizer_threads: :restart,
    wal_max_bytes: :restart,
    forward_max_lag_s: :restart,
    forward_max_lag_bytes: :restart,
    forward_pending_bytes: :restart,
    forward_stats_days: :live,
    scripts_wal_hook_max_bytes: :restart,
    scripts_wal_hook_max_lag_s: :restart,
    scripts_sandbox_procs: :restart,
    scripts_max_inflight: :restart,
    scripts_allow_http: :live,
    public_url: :live,
    plugins_enabled: :restart,
    mcp_public_docs: :live,
    mcp_profile: :live,
    docs_public_url: :live,
    docs_mcp: :live,
    docs_auto_refresh: :live,
    docs_bundle_url: :live,
    peering_requests: :live,
    instance_name: :live,
    ingest_trusted_proxies: :live,
    trusted_proxies: :live,
    client_ip_headers: :live,
    geo_headers: :live,
    geo_source: :live,
    geo_custom_headers: :live,
    proxy_ranges_auto_update: :live,
    ingest_region_header: :live,
    ingest_region_subdivision_header: :live,
    ingest_sync_hook_max_ms: :live,
    ingest_skew_threshold_ms: :live,
    esm_url: :live,
    crash_spool_retention_s: :live,
    crash_spool_max_bytes: :live,
    connectors_allow_local_files: :live,
    cloudflare_api_timeout_ms: :live,
    cloudflare_items_per_min: :live,
    cloudflare_dedupe_s: :live,
    cloudflare_max_destinations: :live,
    cloudflare_max_installs: :live,
    cloudflare_token_check_timeout_ms: :live,
    cloudflare_token_warn_days: :live,
    cloudflare_api_max_pages: :live,
    cloudflare_max_accounts: :live,
    cloudflare_max_services: :live,
    cloudflare_flush_s: :live,
    session_ttl_days: :live,
    oauth_refresh_ttl_days: :live,
    crash_attachment_retention_days: :live,
    debug_artifact_retention_days: :live,
    ai_conversation_retention_days: :live,
    job_history_retention_days: :live,
    webhook_delivery_retention_days: :live,
    webhook_disable_after_days: :live,
    upload_max_mb: :live,
    cloudflare_join_window_s: :live,
    logpush_max_body_mb: :live,
    logpush_max_lines: :live,
    logpush_timeout_s: :live,
    logpush_edge_rows_per_s: :live,
    logpush_max_jobs: :live,
    logpush_max_ratio: :live,
    logpush_max_annotations: :live,
    logpush_upload_interval_s: :live,
    cloudflare_silence_after_s: :live,
    cloudflare_first_delivery_h: :live,
    cloudflare_max_workers: :live,
    cloudflare_metrics_catchup_h: :live,
    cloudflare_retired_keep_days: :live,
    cloudflare_scripts_every_s: :live,
    cloudflare_max_traffic_zones: :live,
    cloudflare_crashes: :live,
    cloudflare_exception_wait_s: :live,
    cloudflare_cron_grace_s: :live,
    cloudflare_usage_every_s: :live,
    cloudflare_restrict_ips: :live
  ]

  # KET_TRUSTED_PROXIES presets (Ket.Proxy.Presets.names/0, kept equal by Ket.ProxyTest)
  @proxy_presets ~w(cloudflare fastly cloudfront vercel akamai railway private)
  @geo_header_modes ~w(auto off cloudflare vercel cloudfront fastly custom)
  @geo_sources ~w(headers_then_geoip geoip headers)
  @geo_fields ~w(country_code region_code region city continent latitude longitude postal_code timezone metro_code)

  @unechoed [:secret, :secret_any, :url, :http_url, :db_url, :keyring, :docs_mcp]
  @secrets [:secret_key_base, :ch_password, :doris_password, :encryption_keys, :railway_token]
  @url_keys [:app_db_url, :app_db_read_url, :ch_url, :ch_read_url, :doris_url, :doris_read_url] ++
              [:valkey_url, :smtp_url, :telemetry_otlp_endpoint]

  @doc "Every role name, in canonical order."
  def roles, do: @roles

  @doc "Every env var `from_env/2` reads (deploy/compose/.env.example must list each, `Ket.ConfigTest`)."
  def env_vars, do: Enum.map(@vars, &elem(&1, 1))

  @doc "The instance-editable settings: `[{key, :live | :restart}]` (`Ket.Config.Instance`)."
  def instance_settings, do: @instance

  @doc "`{env var, parser}` of a config key."
  def var(key) do
    {^key, var, type, _} = List.keyfind(@vars, key, 0)
    {var, type}
  end

  @doc "The effective value of a key: what this node booted with (or an admin stored since), else its default."
  @spec setting(atom) :: term
  def setting(key), do: Application.get_env(:ket, :boot, [])[key] || default(key)

  @doc "The default of a config key (nil when it has none)."
  def default(key), do: get_in(@schema, [key, :default])

  # how the generated env var reference (`docs/reference/env-vars.md`, 30 §5.2) names each parser
  @type_names %{
    roles: "role list",
    url: "URL",
    db_url: "database URL",
    storage_url: "storage URL",
    kms_uri: "KMS URI",
    port: "port",
    pos_int: "integer ≥ 1",
    non_neg_int: "integer ≥ 0",
    ratio: "number 0–1",
    bool: "boolean",
    string: "string",
    ch_ident: "identifier",
    abs_path: "absolute path",
    secret: "secret",
    secret_any: "secret",
    keyring: "keyring",
    cidrs: "CIDR list",
    proxies: "CIDR and preset list",
    ip_headers: "header list",
    geo_custom_headers: "field=header list",
    docs_mcp: "instance, public or URL"
  }
  @enum_values %{
    analytics_db: Enum.map(@analytics_dbs, &Atom.to_string/1),
    cluster_strategy: ~w(none gossip k8s_dns epmd railway),
    workerd_mode: ~w(process nocgroup),
    mcp_profile: ~w(full docs-only),
    docs_auto_refresh: ~w(off daily weekly),
    railway_mode: ~w(auto off),
    wal_fsync: ~w(group interval_10ms none),
    on_off: ~w(on off),
    geo_headers: @geo_header_modes,
    geo_source: @geo_sources
  }

  @doc """
  Every env var `from_env/2` reads, for the generated reference (30 §5.2, `mix ket.docs.gen`): `name`, `key`, `type`
  (a display name, `enum` for a fixed list), `values` (enum values, or the presets a list accepts), `default` (as the
  env value, nil when unset means off or derived), `required` (`true`, `false` or the backend it applies to),
  `setting` (`live` / `restart` when an admin may also store it, else nil) and `secret`.
  """
  @spec reference() :: [map()]
  def reference do
    for {key, var, parser, required} <- @vars do
      %{
        name: var,
        key: Atom.to_string(key),
        type: type_name(parser),
        values: Map.get(@enum_values, parser) || if(parser == :proxies, do: @proxy_presets),
        default: env_value(parser, default(key)),
        required: required_text(required),
        setting: setting_text(Keyword.get(@instance, key)),
        secret: key in @secrets or parser in [:secret, :secret_any, :keyring]
      }
    end
  end

  defp type_name({:int, min, max}), do: "integer #{min}–#{max}"
  defp type_name(parser), do: Map.get(@type_names, parser, "enum")

  defp setting_text(nil), do: nil
  defp setting_text(mode), do: Atom.to_string(mode)

  defp required_text({:analytics_db, db}), do: "when KET_ANALYTICS_DB=#{db}"
  defp required_text(required), do: required

  defp env_value(_parser, nil), do: nil
  defp env_value(:on_off, v) when is_boolean(v), do: if(v, do: "on", else: "off")
  defp env_value(:mcp_profile, :docs_only), do: "docs-only"
  defp env_value(_parser, l) when is_list(l), do: Enum.map_join(l, ",", &to_string/1)
  defp env_value(_parser, v), do: to_string(v)

  @doc """
  Parses one raw value of `key` as its env var would be: the same parser, NimbleOptions type and one-line error.
  """
  @spec parse_setting(atom, String.t()) :: {:ok, term} | {:error, String.t()}
  def parse_setting(key, raw) do
    {var, type} = var(key)
    raw = String.trim(raw)

    with {:cont, {:ok, [{^key, v}]}} <- handle_parsed(parse(type, raw), key, var, raw, type, []),
         {:ok, _} <- NimbleOptions.validate([{key, v}], Keyword.take(@schema, [key])) do
      {:ok, v}
    else
      {:halt, {:error, _} = e} ->
        e

      {:error, %NimbleOptions.ValidationError{} = e} ->
        {:error, "#{var}: #{Exception.message(e)}"}
    end
  end

  @doc """
  Parses and validates env (a map of name => value). With `prod?: true`
  the secrets and connection URLs are required.
  """
  @spec from_env(%{optional(String.t()) => String.t()}, keyword) ::
          {:ok, keyword} | {:error, String.t()}
  def from_env(env, opts \\ []) do
    prod? = Keyword.get(opts, :prod?, false)

    with {:ok, parsed} <- parse_vars(data_dir_defaults(env), prod?),
         {:ok, config} <- validate(parsed),
         config = auto_cluster(config, env),
         :ok <- distinct_ports(config),
         :ok <- single_node(config) do
      {:ok,
       config
       |> Keyword.update!(:roles, &with_implied_state/1)
       |> Keyword.update!(:allow_dashboard_restart, fn
         nil -> config[:allow_dashboard_upload_elixir_plugins]
         set -> set
       end)
       |> put_ch_credentials()}
    end
  end

  @doc """
  `env` with the files of `KET_SECRETS_DIR` (11 §5): each regular file named like a `KET_*` var supplies that var
  when it is unset or blank (one trailing newline is stripped). A set var always wins. Without `KET_SECRETS_DIR`
  `env` is unchanged. An unreadable directory is an error naming the var, never a value.
  """
  @spec with_secrets_dir(%{optional(String.t()) => String.t()}) ::
          {:ok, %{optional(String.t()) => String.t()}} | {:error, String.t()}
  def with_secrets_dir(env) do
    case env |> Map.get("KET_SECRETS_DIR", "") |> String.trim() do
      "" -> {:ok, env}
      dir -> read_secrets_dir(env, dir)
    end
  end

  @doc "Whether `name` may be a file in `KET_SECRETS_DIR`: `KET_` plus upper-case letters, digits and underscores."
  @spec secret_name?(String.t()) :: boolean
  def secret_name?(name), do: name =~ ~r/\AKET_[A-Z0-9_]{1,120}\z/

  # dir is operator config (KET_SECRETS_DIR); only file names passing secret_name?/1 are read
  # sobelow_skip ["Traversal.FileModule"]
  defp read_secrets_dir(env, dir) do
    case File.ls(dir) do
      {:ok, names} ->
        names
        |> Enum.filter(
          &(secret_name?(&1) and blank?(env[&1]) and File.regular?(Path.join(dir, &1)))
        )
        |> Enum.reduce_while({:ok, env}, &read_secret(dir, &1, &2))

      {:error, reason} ->
        {:error,
         "KET_SECRETS_DIR: #{inspect(dir)} is not readable (#{:file.format_error(reason)})"}
    end
  end

  # sobelow_skip ["Traversal.FileModule"]
  defp read_secret(dir, name, {:ok, acc}) do
    case File.read(Path.join(dir, name)) do
      {:ok, v} ->
        {:cont, {:ok, Map.put(acc, name, strip_newline(v))}}

      {:error, reason} ->
        {:halt,
         {:error, "KET_SECRETS_DIR: #{name} is not readable (#{:file.format_error(reason)})"}}
    end
  end

  defp blank?(v), do: v == nil or String.trim(v) == ""

  defp strip_newline(v),
    do: v |> String.replace_suffix("\n", "") |> String.replace_suffix("\r", "")

  defp put_blank({var, v}, env), do: if(blank?(env[var]), do: Map.put(env, var, v), else: env)

  @doc """
  `env` with the single-file binary's defaults (11 §11) for every var that is unset or blank: `KET_DATA_DIR`
  (`$XDG_DATA_HOME/ket`, else `~/.local/share/ket` on Linux; `~/Library/Application Support/Ket` on macOS),
  `KET_PUBLIC_URL` (`http://localhost:8080`), the bundled `KET_WORKERD_BIN`, `KET_ESBUILD_BIN`, `KET_TSC_BIN` and
  `KET_SYMBOLIZER_BIN` under `RELEASE_ROOT` (the unpacked payload), and `KET_WORKERD_MODE` /
  `KET_SYMBOLIZER_MODE` = `nocgroup` on macOS or when this process has no delegated cgroup v2 subtree.
  Options (tests): `:os` (`:linux` / `:darwin`, default this host), `:delegated?` (default `cgroup_delegated?/0`).
  """
  @spec standalone_env(map, keyword) :: map
  def standalone_env(env, opts \\ []) do
    os = Keyword.get_lazy(opts, :os, &host_os/0)
    root = Map.get(env, "RELEASE_ROOT", "")

    nocgroup? =
      os == :darwin or not Keyword.get_lazy(opts, :delegated?, fn -> cgroup_delegated?() end)

    bins =
      for {var, rel} <- [
            {"KET_WORKERD_BIN", "bin/workerd"},
            {"KET_ESBUILD_BIN", "bin/esbuild"},
            {"KET_TSC_BIN", "tsc/lib/tsc"},
            {"KET_SYMBOLIZER_BIN", "bin/ket-symbolizer"}
          ],
          root != "",
          do: {var, Path.join(root, rel)}

    modes =
      if nocgroup?,
        do: [{"KET_WORKERD_MODE", "nocgroup"}, {"KET_SYMBOLIZER_MODE", "nocgroup"}],
        else: []

    [{"KET_DATA_DIR", standalone_data_dir(env, os)}, {"KET_PUBLIC_URL", "http://localhost:8080"}]
    |> Enum.concat(bins ++ modes)
    |> Enum.reject(&(elem(&1, 1) == nil))
    |> Enum.reduce(env, &put_blank/2)
  end

  defp host_os do
    case :os.type() do
      {:unix, :darwin} -> :darwin
      _ -> :linux
    end
  end

  defp standalone_data_dir(env, :darwin),
    do: home(env) && Path.join(home(env), "Library/Application Support/Ket")

  defp standalone_data_dir(env, _linux) do
    case non_blank(env["XDG_DATA_HOME"]) do
      "/" <> _ = xdg -> Path.join(xdg, "ket")
      _ -> home(env) && Path.join(home(env), ".local/share/ket")
    end
  end

  defp home(env) do
    case non_blank(env["HOME"]) do
      "/" <> _ = home -> home
      _ -> nil
    end
  end

  defp non_blank(nil), do: nil
  defp non_blank(v), do: if(String.trim(v) == "", do: nil, else: String.trim(v))

  @doc """
  The first-start hint of the single-file binary (11 §11): `{:hint, text}` when `env` (before
  `standalone_env/2`) sets neither `KET_APP_DB_URL` nor an analytics backend (`KET_ANALYTICS_DB`, `KET_CH_URL`),
  else `:ok`. `data_dir` is the defaulted `KET_DATA_DIR` the text names.
  """
  @spec first_run(map, String.t() | nil) :: :ok | {:hint, String.t()}
  def first_run(env, data_dir) do
    if Enum.all?(~w(KET_APP_DB_URL KET_ANALYTICS_DB KET_CH_URL), &blank?(env[&1])),
      do: {:hint, first_run_text(data_dir || "$KET_DATA_DIR")},
      else: :ok
  end

  defp first_run_text(dir) do
    """
    ket-server is not configured yet. ClickHouse is the default analytics database; the smallest install is one
    node with embedded DuckDB analytics and the SQLite app DB, both under #{dir}:

      export KET_ANALYTICS_DB=duckdb
      export KET_SECRET_KEY_BASE="$(openssl rand -base64 48)"   # keep it: sessions and signed tokens use it
      ./ket-server admin create you@example.com
      ./ket-server

    Then open http://localhost:8080. For ClickHouse set KET_CH_URL instead of KET_ANALYTICS_DB; `ket-server help`
    lists every command, `ket-server doctor` checks the host.
    """
  end

  @doc """
  True when this process can write its cgroup v2 subtree (`root`, `self_cgroup` the text of /proc/self/cgroup):
  the sidecars' `process` mode needs it (03 §3.1, 06 §2.5.2).
  """
  @spec cgroup_delegated?(String.t(), String.t() | nil) :: boolean
  # fixed kernel paths, or test fixtures
  # sobelow_skip ["Traversal.FileModule"]
  def cgroup_delegated?(root \\ "/sys/fs/cgroup", self_cgroup \\ nil) do
    self_cgroup = self_cgroup || read_file("/proc/self/cgroup")

    with true <- File.exists?(Path.join(root, "cgroup.controllers")),
         [_, path] <- Regex.run(~r/^0::(\S+)$/m, self_cgroup || "") do
      file = Path.join([root, String.trim_leading(path, "/"), "cgroup.subtree_control"])

      # an open for append, not the mode bits: root in a container sees read_write on a read-only cgroup mount
      case File.open(file, [:append]) do
        {:ok, io} -> File.close(io) == :ok
        {:error, _} -> false
      end
    else
      _ -> false
    end
  end

  # sobelow_skip ["Traversal.FileModule"]
  defp read_file(path) do
    case File.read(path) do
      {:ok, text} -> text
      _ -> nil
    end
  end

  # KET_DATA_DIR moves every default data path under it; a path var that is set wins
  defp data_dir_defaults(env) do
    case env |> Map.get("KET_DATA_DIR", "") |> String.trim() do
      "/" <> _ = dir ->
        [
          {"KET_APP_DB_URL", "file:" <> Path.join(dir, "app.db")},
          {"KET_WAL_DIR", Path.join(dir, "wal")},
          {"KET_STORAGE_URL", "file://" <> Path.join(dir, "objects")},
          {"KET_GEOIP_DB", Path.join(dir, "geoip/dbip-city-lite.mmdb")},
          {"KET_GEOIP_ASN_DB", Path.join(dir, "geoip/dbip-asn-lite.mmdb")},
          {"KET_SYMCACHE_DIR", Path.join(dir, "symcache")},
          {"KET_DUCKDB_PATH", Path.join(dir, "analytics.duckdb")},
          {"KET_BACKUP_STAGING_DIR", Path.join(dir, "backups")}
        ]
        |> Enum.reduce(env, &put_blank/2)

      _ ->
        env
    end
  end

  @doc "Why `config` runs on one node only (a local SQLite app DB or DuckDB, 27 §12.1), or nil."
  @spec single_node_reason(keyword) :: String.t() | nil
  def single_node_reason(config) do
    cond do
      match?("file:" <> _, config[:app_db_url]) -> "the app DB is a local SQLite file"
      config[:analytics_db] == :duckdb -> "the analytics backend is DuckDB"
      true -> nil
    end
  end

  # 27 §12.1: on Railway an unset KET_CLUSTER_STRATEGY is `railway` when the backends allow several nodes, else `none`
  # with the reason in `cluster_strategy_note` (logged at boot, shown by railway_replicas.list)
  defp auto_cluster(config, env) do
    cond do
      not blank?(env["KET_CLUSTER_STRATEGY"]) or not Railway.detected?(env) ->
        config

      reason = single_node_reason(config) ->
        Keyword.put(config, :cluster_strategy_note, "clustering is off: #{reason}")

      true ->
        Keyword.put(config, :cluster_strategy, :railway)
    end
  end

  # one node owns a DuckDB file or a local SQLite file (11 §5, 27 §12.1): no cluster strategy; DuckDB also refuses a
  # ClickHouse cluster and split roles (a second node would need the file)
  defp single_node(config) do
    reason = single_node_reason(config)

    cond do
      reason != nil and config[:cluster_strategy] != :none ->
        {:error,
         "KET_CLUSTER_STRATEGY: #{config[:cluster_strategy]} joins several nodes, but #{reason} (one node only)"}

      config[:analytics_db] != :duckdb ->
        :ok

      config[:ch_cluster] != nil ->
        {:error, "KET_ANALYTICS_DB: duckdb runs on one node, but KET_CH_CLUSTER is set"}

      Enum.sort(config[:roles]) != Enum.sort(@roles) ->
        {:error,
         "KET_ANALYTICS_DB: duckdb runs on one node with every role, but KET_ROLES is #{Enum.join(config[:roles], ",")}"}

      true ->
        :ok
    end
  end

  # port 0 is "any free port" (tests), so only a fixed equal pair collides
  defp distinct_ports(config) do
    if config[:http_port] == config[:admin_port] and config[:http_port] != 0,
      do:
        {:error,
         "KET_HTTP_PORT and KET_ADMIN_PORT: expected different ports, both are #{config[:http_port]}"},
      else: :ok
  end

  @doc """
  Boot checks that touch the disk, run by config/runtime.exs in prod (where the edge uses the disk WAL). The first
  failing one is returned:

    * `edge`: `KET_WAL_DIR` is an absolute, writable directory (created if missing); `KET_GEOIP_DB` /
      `KET_GEOIP_ASN_DB`, when the file exists, is a readable regular file (a missing file is fine: lookups return
      nils until the refresh job or the operator puts it there).
    * `api` or `jobs`: the `KET_STORAGE_URL` directory is writable (created if missing): ad-hoc exports are
      written there (jobs) and downloaded from it (api).
    * `scripts` (with the runtime enabled: `opts[:runtime?]`, default `config :ket, start_runtime:`):
      `KET_WORKERD_BIN` resolves to an executable file, as a path or a name on `PATH`.
  """
  @spec preflight(keyword, keyword) :: :ok | {:error, String.t()}
  def preflight(config, opts \\ []) do
    runtime? =
      Keyword.get_lazy(opts, :runtime?, fn -> Application.get_env(:ket, :start_runtime, true) end)

    with :ok <- wal_dir(config),
         :ok <- duckdb_path(config),
         :ok <- storage_dir(config),
         :ok <- geoip(config, :geoip_db, "KET_GEOIP_DB"),
         :ok <- geoip(config, :geoip_asn_db, "KET_GEOIP_ASN_DB"),
         do: workerd(config, runtime?)
  end

  defp edge?(config), do: :edge in config[:roles]

  # KET_DUCKDB_PATH: absolute, its directory writable, not on a tmpfs (the database must survive a restart)
  defp duckdb_path(config) do
    path = config[:duckdb_path]

    cond do
      config[:analytics_db] != :duckdb ->
        :ok

      Path.type(path || "") != :absolute ->
        {:error, "KET_DUCKDB_PATH: expected an absolute path, got #{inspect(path)}"}

      tmpfs?(Path.dirname(path)) ->
        {:error, "KET_DUCKDB_PATH: #{inspect(path)} is on a tmpfs mount; use a durable volume"}

      true ->
        ignored_ch_vars(config)
        writable(Path.dirname(path), "KET_DUCKDB_PATH")
    end
  end

  defp ignored_ch_vars(config) do
    for {key, var} <- [ch_url: "KET_CH_URL", ch_canon_fn: "KET_CH_CANON_FN"],
        config[key] not in [nil, "ket_canon"],
        do:
          Logger.warning(
            "#{var} is set but ignored: KET_ANALYTICS_DB is #{config[:analytics_db]}"
          )

    :ok
  end

  # the mount holding `dir` is the longest mount point that prefixes it (/proc/mounts; none outside Linux)
  # fixed kernel path, not request input
  # sobelow_skip ["Traversal.FileModule"]
  defp tmpfs?(dir) do
    case File.read("/proc/mounts") do
      {:ok, text} ->
        text
        |> String.split("\n", trim: true)
        |> Enum.map(&String.split(&1, " "))
        |> Enum.filter(fn [_, point | _] -> under?(dir, point) end)
        |> Enum.max_by(fn [_, point | _] -> String.length(point) end, fn -> nil end)
        |> case do
          [_, _, "tmpfs" | _] -> true
          _ -> false
        end

      _ ->
        false
    end
  end

  defp under?(dir, point),
    do: dir == point or String.starts_with?(dir, String.trim_trailing(point, "/") <> "/")

  defp storage_dir(config) do
    case config[:storage_url] do
      "file://" <> dir ->
        if Enum.any?(config[:roles], &(&1 in [:api, :jobs])),
          do: writable(dir, "KET_STORAGE_URL"),
          else: :ok

      _ ->
        :ok
    end
  end

  # dir is operator config (the KET_STORAGE_URL root), write-probed at boot
  # sobelow_skip ["Traversal.FileModule"]
  defp writable(dir, var) do
    probe = Path.join(dir, ".ket-write-probe")

    with :ok <- File.mkdir_p(dir), :ok <- File.write(probe, ""), :ok <- File.rm(probe) do
      :ok
    else
      {:error, reason} ->
        {:error, "#{var}: #{inspect(dir)} is not writable (#{:file.format_error(reason)})"}
    end
  end

  # dir is operator config (KET_WAL_DIR), write-probed at boot
  # sobelow_skip ["Traversal.FileModule"]
  defp wal_dir(config) do
    dir = config[:wal_dir]
    probe = Path.join(dir || "", ".ket-write-probe")

    cond do
      not edge?(config) ->
        :ok

      Path.type(dir) != :absolute ->
        {:error, "KET_WAL_DIR: expected an absolute path, got #{inspect(dir)}"}

      true ->
        with :ok <- File.mkdir_p(dir), :ok <- File.write(probe, ""), :ok <- File.rm(probe) do
          :ok
        else
          {:error, reason} ->
            {:error,
             "KET_WAL_DIR: #{inspect(dir)} is not writable (#{:file.format_error(reason)})"}
        end
    end
  end

  defp geoip(config, key, var) do
    path = config[key]

    with true <- edge?(config) and is_binary(path),
         {:ok, %File.Stat{type: type, access: access}} <- File.stat(path) do
      cond do
        type != :regular -> {:error, "#{var}: #{inspect(path)} is not a regular file"}
        access not in [:read, :read_write] -> {:error, "#{var}: #{inspect(path)} is not readable"}
        true -> :ok
      end
    else
      _ -> :ok
    end
  end

  defp workerd(config, runtime?) do
    bin = config[:workerd_bin] || "workerd"

    cond do
      :scripts not in config[:roles] or not runtime? ->
        :ok

      String.contains?(bin, "/") ->
        if executable?(bin),
          do: :ok,
          else: {:error, "KET_WORKERD_BIN: #{inspect(bin)} is not an executable file"}

      System.find_executable(bin) ->
        :ok

      true ->
        {:error, "KET_WORKERD_BIN: #{inspect(bin)} is not on PATH"}
    end
  end

  defp executable?(path) do
    case File.stat(path) do
      {:ok, %File.Stat{type: :regular, mode: mode}} -> Bitwise.band(mode, 0o111) != 0
      _ -> false
    end
  end

  defp parse_vars(env, prod?) do
    Enum.reduce_while(@vars, {:ok, []}, fn {key, var, type, required}, {:ok, acc} ->
      case env |> Map.get(var, "") |> String.trim() do
        "" ->
          missing(var, prod? and required?(required, env), acc)

        raw ->
          handle_parsed(parse(type, raw), key, var, raw, type, acc)
      end
    end)
  end

  defp handle_parsed({:ok, value}, key, _var, _raw, _type, acc) do
    {:cont, {:ok, [{key, value} | acc]}}
  end

  # secrets and URLs may carry credentials: never echo them
  defp handle_parsed({:error, expected}, _key, var, _raw, type, _acc) when type in @unechoed do
    {:halt, {:error, "#{var}: expected #{expected} (value not shown)"}}
  end

  defp handle_parsed({:error, expected}, _key, var, raw, _type, _acc) do
    {:halt, {:error, "#{var}: expected #{expected}, got #{inspect(raw)}"}}
  end

  defp missing(var, true, _acc),
    do: {:halt, {:error, "#{var}: required in production, but it is not set"}}

  defp missing(_var, false, acc), do: {:cont, {:ok, acc}}

  defp required?(required, _env) when is_boolean(required), do: required

  # required only with that analytics backend (KET_CH_URL with clickhouse)
  defp required?({:analytics_db, db}, env) do
    case String.trim(Map.get(env, "KET_ANALYTICS_DB", "")) do
      "" -> db == :clickhouse
      name -> name == Atom.to_string(db)
    end
  end

  defp parse(:analytics_db, raw) do
    case Enum.find(@analytics_dbs, &(Atom.to_string(&1) == raw)) do
      nil -> {:error, Enum.join(@analytics_dbs, " or ")}
      db -> {:ok, db}
    end
  end

  defp parse(:roles, raw) do
    names = raw |> String.split(",", trim: true) |> Enum.map(&String.trim/1)
    valid = ["all" | Enum.map(@roles, &Atom.to_string/1)]

    cond do
      names == [] or Enum.any?(names, &(&1 not in valid)) ->
        {:error, "a comma list of " <> Enum.join(valid, ",")}

      "all" in names ->
        {:ok, @roles}

      true ->
        {:ok, names |> Enum.uniq() |> Enum.map(&String.to_existing_atom/1)}
    end
  end

  defp parse(:port, raw) do
    case Integer.parse(raw) do
      {n, ""} when n in 0..65_535 -> {:ok, n}
      _ -> {:error, "an integer port between 0 and 65535"}
    end
  end

  defp parse(:pos_int, raw) do
    case Integer.parse(raw) do
      {n, ""} when n > 0 -> {:ok, n}
      _ -> {:error, "a positive integer"}
    end
  end

  defp parse(:non_neg_int, raw) do
    case Integer.parse(raw) do
      {n, ""} when n >= 0 -> {:ok, n}
      _ -> {:error, "a non-negative integer"}
    end
  end

  defp parse({:int, min, max}, raw) do
    case Integer.parse(raw) do
      {n, ""} when n in min..max//1 -> {:ok, n}
      _ -> {:error, "an integer from #{min} to #{max}"}
    end
  end

  defp parse(:cluster_strategy, raw) when raw in ~w(none gossip k8s_dns epmd railway),
    do: {:ok, String.to_existing_atom(raw)}

  defp parse(:cluster_strategy, _raw), do: {:error, "none, gossip, k8s_dns, epmd or railway"}

  # sidecar (k8s, 01 §10.2): see the Helm chart's README (deploy/helm/ket)
  defp parse(:workerd_mode, "process"), do: {:ok, :process}
  defp parse(:workerd_mode, "nocgroup"), do: {:ok, :nocgroup}
  defp parse(:workerd_mode, _raw), do: {:error, "process or nocgroup"}

  defp parse(:mcp_profile, "full"), do: {:ok, :full}
  defp parse(:mcp_profile, "docs-only"), do: {:ok, :docs_only}
  defp parse(:mcp_profile, _raw), do: {:error, "full or docs-only"}

  defp parse(:docs_mcp, raw) when raw in ["instance", "public"], do: {:ok, raw}

  defp parse(:docs_mcp, raw) do
    case URI.new(raw) do
      {:ok, %URI{scheme: s, host: h}} when s in ["http", "https"] and h not in [nil, ""] ->
        {:ok, raw}

      _ ->
        {:error, "instance, public or an http(s) URL"}
    end
  end

  defp parse(:docs_auto_refresh, raw) when raw in ~w(off daily weekly),
    do: {:ok, String.to_existing_atom(raw)}

  defp parse(:docs_auto_refresh, _raw), do: {:error, "off, daily or weekly"}

  defp parse(:on_off, raw) when raw in ~w(on true 1), do: {:ok, true}
  defp parse(:on_off, raw) when raw in ~w(off false 0), do: {:ok, false}
  defp parse(:on_off, _raw), do: {:error, "on or off"}

  defp parse(:railway_mode, raw) when raw in ~w(auto off), do: {:ok, String.to_existing_atom(raw)}
  defp parse(:railway_mode, _raw), do: {:error, "auto or off"}

  defp parse(:wal_fsync, "group"), do: {:ok, :group}
  defp parse(:wal_fsync, "interval_10ms"), do: {:ok, :interval_10ms}
  defp parse(:wal_fsync, "none"), do: {:ok, :none}
  defp parse(:wal_fsync, _raw), do: {:error, "group, interval_10ms or none"}

  defp parse(:ch_ident, raw) do
    if Regex.match?(~r/\A[A-Za-z_][A-Za-z0-9_]{0,63}\z/, raw),
      do: {:ok, raw},
      else: {:error, "a ClickHouse identifier (letter or _, then letters, digits, _; at most 64)"}
  end

  defp parse(:url, raw) do
    case URI.new(raw) do
      {:ok, %URI{scheme: s, host: h}} when is_binary(s) and h not in [nil, ""] -> {:ok, raw}
      _ -> {:error, "a URL like scheme://host[:port]/path"}
    end
  end

  defp parse(:http_url, raw) do
    case URI.new(raw) do
      {:ok, %URI{scheme: s, host: h}} when s in ["http", "https"] and h not in [nil, ""] ->
        {:ok, raw}

      _ ->
        {:error, "an http(s) URL like http://host[:port]/path"}
    end
  end

  # a file path is taken as written (the macOS default data dir has a space; Ket.Repo reads it unescaped)
  defp parse(:db_url, "file:/" <> _ = raw), do: {:ok, raw}

  defp parse(:db_url, raw) do
    case URI.new(raw) do
      {:ok, %URI{scheme: s} = uri} when is_binary(s) ->
        if s in Ket.Repo.schemes() and (s == "file" or uri.host not in [nil, ""]),
          do: {:ok, raw},
          else: {:error, "a URL with scheme #{Enum.join(Ket.Repo.schemes(), ", ")}"}

      _ ->
        {:error, "a URL with scheme #{Enum.join(Ket.Repo.schemes(), ", ")}"}
    end
  end

  defp parse(:secret, raw) do
    cond do
      placeholder?(raw) -> {:error, "a real secret, not the .env.example placeholder"}
      byte_size(raw) >= 64 -> {:ok, raw}
      true -> {:error, "at least 64 bytes"}
    end
  end

  defp parse(:secret_any, raw) do
    if placeholder?(raw),
      do: {:error, "a real secret, not the .env.example placeholder"},
      else: {:ok, raw}
  end

  defp parse(:keyring, raw) do
    with false <- placeholder?(raw),
         {:ok, keys} <- Ket.Vault.parse_keyring(raw) do
      {:ok, keys}
    else
      true -> {:error, "a real keyring, not the .env.example placeholder"}
      :error -> {:error, "a comma list of kid:base64(32 bytes) with distinct kids"}
    end
  end

  defp parse(:kms_uri, raw) do
    case KMS.parse(raw) do
      {:ok, _} ->
        {:ok, raw}

      :error ->
        {:error,
         "awskms://<key-arn>, gcpkms://projects/<p>/locations/<l>/keyRings/<r>/cryptoKeys/<k> or " <>
           "vault://<host>/<mount>/keys/<name>"}
    end
  end

  defp parse(:cidrs, raw) do
    items = raw |> String.split(",", trim: true) |> Enum.map(&String.trim/1)

    if items != [] and Enum.all?(items, &cidr?/1),
      do: {:ok, items},
      else: {:error, "a comma list of IPs or CIDRs like 10.0.0.0/8,::1"}
  end

  defp parse(:proxies, raw) do
    items =
      for i <- String.split(raw, ",", trim: true), i = String.trim(i), i != "" do
        if String.downcase(i) in @proxy_presets, do: String.downcase(i), else: i
      end

    if items != [] and Enum.all?(items, &(&1 in @proxy_presets or cidr?(&1))),
      do: {:ok, Enum.uniq(items)},
      else:
        {:error,
         "a comma list of IPs, CIDRs and presets (#{Enum.join(@proxy_presets, ", ")}) like cloudflare,10.0.0.0/8"}
  end

  defp parse(:ip_headers, raw) do
    items = for i <- String.split(raw, ",", trim: true), i = lower(i), i != "", do: i

    cond do
      items == ["auto"] ->
        {:ok, items}

      items != [] and Enum.all?(items, &(header_name?(&1) and &1 != "auto")) ->
        {:ok, Enum.uniq(items)}

      true ->
        {:error,
         "auto or a comma list of header names like cf-connecting-ip,forwarded,x-forwarded-for"}
    end
  end

  defp parse(:geo_headers, raw) do
    if lower(raw) in @geo_header_modes,
      do: {:ok, String.to_existing_atom(lower(raw))},
      else: {:error, Enum.join(@geo_header_modes, ", ")}
  end

  defp parse(:geo_source, raw) do
    if lower(raw) in @geo_sources,
      do: {:ok, String.to_existing_atom(lower(raw))},
      else: {:error, Enum.join(@geo_sources, ", ")}
  end

  defp parse(:geo_custom_headers, raw) do
    items =
      for i <- String.split(raw, ",", trim: true), String.trim(i) != "" do
        case String.split(i, "=", parts: 2) do
          [f, h] -> {lower(f), lower(h)}
          _ -> :bad
        end
      end

    if items != [] and Enum.all?(items, &match?({f, _h} when f in @geo_fields, &1)) and
         Enum.all?(items, fn {_, h} -> header_name?(h) end),
       do: {:ok, Enum.map(items, fn {f, h} -> "#{f}=#{h}" end)},
       else:
         {:error, "a comma list of field=header like country_code=x-geo-country,city=x-geo-city"}
  end

  defp parse(:storage_url, "file:///" <> _ = raw), do: {:ok, raw}

  defp parse(:storage_url, "s3://" <> _),
    do: {:error, "file:///<absolute dir> (the S3 storage backend is not built yet)"}

  defp parse(:storage_url, _raw), do: {:error, "file:///<absolute dir>"}

  defp parse(:string, raw), do: {:ok, raw}

  defp parse(:ratio, raw) do
    case Float.parse(raw) do
      {f, ""} when f >= 0 and f <= 1 -> {:ok, f}
      _ -> {:error, "a number from 0 to 1"}
    end
  end

  defp parse(:abs_path, "/" <> _ = raw), do: {:ok, Path.expand(raw)}
  defp parse(:abs_path, _raw), do: {:error, "an absolute path"}

  defp parse(:bool, raw) when raw in ~w(true false), do: {:ok, raw == "true"}
  defp parse(:bool, _raw), do: {:error, "true or false"}

  defp cidr?(item) do
    with [addr | rest] when length(rest) <= 1 <- String.split(item, "/"),
         {:ok, ip} <- :inet.parse_address(to_charlist(addr)) do
      max = if tuple_size(ip) == 4, do: 32, else: 128
      match?([], rest) or match?({n, ""} when n >= 0 and n <= max, Integer.parse(hd(rest)))
    else
      _ -> false
    end
  end

  defp lower(v), do: v |> String.trim() |> String.downcase()

  defp header_name?(h), do: h =~ ~r/\A[a-z0-9][a-z0-9-]{0,63}\z/

  defp placeholder?(raw), do: String.starts_with?(raw, "change-me")

  defp validate(parsed) do
    case NimbleOptions.validate(parsed, @schema) do
      {:ok, config} ->
        {:ok, Keyword.merge(Keyword.new(@vars, fn {k, _, _, _} -> {k, nil} end), config)}

      {:error, %NimbleOptions.ValidationError{} = e} ->
        {:error, Exception.message(e)}
    end
  end

  # KET_CH_USER / KET_CH_PASSWORD replace the URL's userinfo (percent-encoded; `Ket.CH.conn_opts/1` decodes it).
  defp put_ch_credentials(config) do
    for key <- [:ch_url, :ch_read_url], config[key], reduce: config do
      acc ->
        Keyword.put(
          acc,
          key,
          with_ch_userinfo(config[key], config[:ch_user], config[:ch_password])
        )
    end
  end

  defp with_ch_userinfo(url, nil, nil), do: url

  defp with_ch_userinfo(url, user, pass) do
    uri = URI.parse(url)
    [old_user, old_pass] = Enum.take(String.split((uri.userinfo || "") <> ":", ":", parts: 3), 2)
    enc = &URI.encode(&1, fn c -> URI.char_unreserved?(c) end)
    info = ((user && enc.(user)) || old_user) <> ":" <> ((pass && enc.(pass)) || old_pass)
    URI.to_string(%{uri | userinfo: info})
  end

  @doc "`roles` plus `state` when they include edge or scripts (plan D19); also used for Railway region roles."
  @spec with_implied_state([atom]) :: [atom]
  def with_implied_state(roles) do
    if Enum.any?(roles, &(&1 in [:edge, :scripts])),
      do: Enum.uniq(roles ++ [:state]),
      else: roles
  end

  @doc "Config with secrets masked, safe to log or serve."
  @spec redact(keyword) :: keyword
  def redact(config) do
    Enum.map(config, fn
      {k, v} when k in @secrets and not is_nil(v) -> {k, "[REDACTED]"}
      {k, v} when k in @url_keys and is_binary(v) -> {k, redact_url(v)}
      kv -> kv
    end)
  end

  @secret_params ~w(authToken auth_token password token secret key apikey api_key sslpassword)

  @doc "A URL with its password, bare-token userinfo and secret query params masked."
  @spec redact_url(String.t()) :: String.t()
  def redact_url(url) do
    uri = URI.parse(url)

    URI.to_string(%{
      uri
      | userinfo: redact_userinfo(uri.userinfo),
        query: redact_query(uri.query)
    })
  end

  defp redact_userinfo(nil), do: nil

  defp redact_userinfo(info) do
    case String.split(info, ":", parts: 2) do
      [user, _] -> user <> ":[REDACTED]"
      # a bare token (`https://TOKEN@host`) is the secret itself
      [_token] -> "[REDACTED]"
    end
  end

  defp redact_query(nil), do: nil
  defp redact_query(query), do: query |> String.split("&") |> Enum.map_join("&", &redact_pair/1)

  defp redact_pair(pair) do
    with [k, _] <- String.split(pair, "=", parts: 2),
         true <- URI.decode(k) in @secret_params do
      k <> "=[REDACTED]"
    else
      _ -> pair
    end
  end
end
