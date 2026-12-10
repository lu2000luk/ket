defmodule Ket.Railway do
  @moduledoc """
  Running Ket on Railway (R-46, plan 27): detection and boot adaptations (`Ket.Railway.Env`), the `railway`
  integration kind (`Ket.Railway.Kind`), the GraphQL client with its budget and schema guard (`Client`, `Budget`,
  `GQL`, `Queries`), the token check and the instance connection.

  **The instance connection** (27 §5.1): one `railway` install is the instance's own, named by the instance setting
  `railway.connection_id` (a row of `instance_settings`, like every `railway.*` setting); it is the one used for
  Ket's own service. `connect/4` creates it (or rotates its token when it exists: the new token must reach the same
  project and environment), `connection/0` finds it. Other installs (any org, `integrations.create`) track
  services of other Railway projects.

  **Bootstrap** (27 §5.2): `KET_RAILWAY_TOKEN` (env or `KET_SECRETS_DIR`) is checked and stored as the instance
  connection on a `jobs` node's boot when none exists (in the oldest org; it waits for the first org of a fresh
  install), and ignored once one exists. The value is never logged.

  **Metrics** (#564, 27 Part B): tracked services (`Ket.Railway.Services`) become KRM monitors
  (`Ket.Railway.Monitors`) fed by `Ket.Railway.Poller` with the §7.2 mapping (`Ket.Railway.Mapping`); a new
  connection starts the poller and a 7-day backfill of Ket's own service at once.

  **Edge** (#567, 27 §10): `Ket.Railway.Edge` stores Railway's HTTP logs in `edge_http_logs` (the poller's `edge`
  stream and the on-demand fetch of `request_traces.get`) and imports Railway's edge spans.

  **Extras** (#573, 27 §16 ideas 1–6): deploy events from the project webhook and the poller
  (`Ket.Railway.Deploys`), usage and cost (`Ket.Railway.Usage`), log import (`Ket.Railway.Logs`), recommended
  settings and vertical limits (`Ket.Railway.Settings`) and the "Railway tracing" `otlp` preset
  (`tracing_preset/3`).

  **Alerts, queries, scripts and Grafana** (#565, 27 §8.3–§8.4, §18): the alert metrics of `Ket.AlertRules.Railway`,
  `job="railway"` in the PromQL API, the generated Railway Grafana dashboards, `utils.railway`
  (`Ket.Railway.Script`) and the hook families of `Ket.Railway.Hooks`.

  **More** (#574, 27 §16 ideas 7, 8, 11–13): autoscale rules (`Ket.Railway.Autoscale`), scaling and settings of
  other tracked services behind `allow_writes` (`service_target/2`), RailQL through `integrations.query`
  (`Ket.Railway.RailQL`), Sign in with Railway (`Ket.Railway.OAuth`) and the cluster troubleshooter
  (`Ket.Railway.Diagnose`, with the `ket doctor` checks of `Ket.Cluster.Doctor`).

  Later rows plug in here: auto clustering (#569) reads `Env.strategy/2`, region roles (#570) are
  `Ket.Railway.Roles`, scaling (#571) is `Ket.Railway.Scale` (its preflight reuses `preflight/1`); `own_service/0`
  is the API target of both.
  """
  use Boundary,
    deps: [
      Ket.Actor,
      Ket.Analytics,
      Ket.Annotations,
      Ket.Audit,
      Ket.Cluster,
      Ket.Compliance,
      Ket.Config,
      Ket.Error,
      Ket.Egress,
      Ket.ID,
      Ket.Ingest,
      Ket.Integrations,
      Ket.Krm,
      Ket.Otel,
      Ket.Repo,
      Ket.Scripts,
      Ket.Tenancy,
      Ket.Traces,
      Ket.Types.JSON,
      Ket.Vault,
      Ket.Webhooks,
      Ket.Wire
    ],
    exports: [
      Autoscale,
      AutoscaleRule,
      Budget,
      Client,
      Diagnose,
      Deploys,
      Edge,
      EdgeList,
      Env,
      GQL,
      Hooks,
      Kind,
      Logs,
      Mapping,
      Monitors,
      OAuth,
      Poller,
      Queries,
      RailQL,
      Roles,
      Scale,
      ScaleChange,
      Services,
      Settings,
      TokenCheck,
      Usage
    ]

  import Ecto.Query, only: [from: 2]

  require Logger

  alias Ket.Error
  alias Ket.Integrations
  alias Ket.Integrations.Integration
  alias Ket.Railway.{Budget, Env, Jobs, Kind, Poller, Roles, Services, TokenCheck}

  @connection_key "railway.connection_id"
  @bootstrap_retry_ms 60_000
  @first_backfill_days 7

  @doc """
  This context's `Ket.Jobs` contribution: the metrics poller and the autoscale evaluator each minute, the OAuth
  token refresh every five minutes.
  """
  def jobs,
    do: [crontab: [Poller.cron(), Jobs.Autoscale.cron(), Jobs.OAuthRefresh.cron()]]

  @doc "Supervised children: the budget table, then the boot step (adaptation log, `KET_RAILWAY_TOKEN` bootstrap)."
  @spec child_specs(keyword()) :: [Supervisor.child_spec() | module()]
  def child_specs(boot) do
    [Budget, %{id: :railway_boot, start: {__MODULE__, :boot, [boot]}, restart: :temporary}]
  end

  @doc false
  # boot start function: logs the adaptations once and, on a jobs node with an app DB, starts the token bootstrap
  def boot(boot) do
    if rw = Env.current() do
      Logger.info(
        "Running on Railway (service #{rw.service_name || rw.service_id}, region #{rw.region || "?"}): " <>
          Enum.map_join(Env.adaptations(), "; ", & &1.detail)
      )
    end

    token = Application.get_env(:ket, Ket.Railway, [])[:bootstrap_token]

    if is_binary(token) and token != "" and boot[:app_db_url] != nil and
         :jobs in (boot[:roles] || []) do
      Task.start(fn -> bootstrap_loop(token) end)
    end

    :ignore
  end

  defp bootstrap_loop(token) do
    case bootstrap(token) do
      r when r in [:no_org, :retry] ->
        Process.sleep(@bootstrap_retry_ms)
        bootstrap_loop(token)

      _done ->
        :ok
    end
  end

  @doc """
  Stores `token` as the instance connection unless one exists (`:exists`) or an admin removed the one it named
  (`:declined`, so the variable is not re-applied): `:connected`, `:no_org` (no org yet), `:retry` (Railway
  unreachable or rate limited) or `{:error, e}` (the token was refused; logged without it).
  """
  @spec bootstrap(String.t()) ::
          :connected | :exists | :declined | :no_org | :retry | {:error, Error.t()}
  def bootstrap(token) do
    # every jobs replica boots at once: one at a time cluster-wide, each re-checking connection() inside the lock
    :global.trans({{__MODULE__, :bootstrap}, self()}, fn -> do_bootstrap(token) end)
  end

  defp do_bootstrap(token) do
    with nil <- connection(),
         nil <- setting(@connection_key),
         [_ | _] = orgs <- Ket.Tenancy.list_orgs(),
         org = Enum.min_by(orgs, & &1.inserted_at, DateTime),
         {:ok, check} <- TokenCheck.run(token),
         {:ok, _, _} <- connect(%{org_id: org.id}, %{token: token}, check, "system") do
      Logger.info(
        "Railway: KET_RAILWAY_TOKEN stored as the instance connection (#{check.kind} token)"
      )

      :connected
    else
      %Integration{} ->
        :exists

      id when is_binary(id) ->
        Logger.info("Railway: KET_RAILWAY_TOKEN not applied: the instance connection was removed")
        :declined

      [] ->
        :no_org

      {:error, %Error{code: code}} when code in [:upstream_error, :rate_limited] ->
        :retry

      {:error, %Error{} = e} ->
        Logger.warning("Railway: KET_RAILWAY_TOKEN was not stored: #{e.message}")
        {:error, e}

      {:error, cs} ->
        Logger.warning("Railway: KET_RAILWAY_TOKEN was not stored: #{inspect(cs.errors)}")
        {:error, Error.new(:invalid_input, "the connection could not be stored")}
    end
  end

  # --- detection ----------------------------------------------------------------------------------------------------

  @doc "Whether this node runs on Railway (and `KET_RAILWAY` is not `off`)."
  @spec detected?() :: boolean()
  def detected?, do: Env.current() != nil

  @doc "The address the public listener binds: `::` (dual stack) on Railway, else `:any`."
  @spec listen_ip() :: :any | :inet.ip6_address()
  def listen_ip, do: if(detected?(), do: {0, 0, 0, 0, 0, 0, 0, 0}, else: :any)

  @doc "Whether the public listener also answers `/_health/live` and `/_health/ready` (on Railway)."
  @spec public_health?() :: boolean()
  def public_health?, do: detected?()

  # --- instance connection ------------------------------------------------------------------------------------------

  @doc "The instance connection (the install `railway.connection_id` names), or nil."
  @spec connection() :: Integration.t() | nil
  def connection do
    with id when is_binary(id) <- setting(@connection_key),
         %Integration{deleted_at: nil, kind: "railway"} = i <- Ket.Repo.get(Integration, id) do
      i
    else
      _ -> nil
    end
  end

  @doc """
  Creates the instance connection in `target`'s org from a passed token `check` (`TokenCheck.run/2`), or rotates
  the token of the existing one (same project and environment required). `attrs`: `token`, `name` (default
  `railway`), `env_id` (the Ket env receiving Ket's own metrics), `services` (more Railway service ids to track),
  `service_envs`, `edge_sync`. `{:ok, install, changes}`.
  """
  @spec connect(map(), map(), map(), String.t()) ::
          {:ok, Integration.t(), map()} | {:error, Error.t() | Ecto.Changeset.t()}
  def connect(target, attrs, check, created_by) do
    config = connect_config(attrs, check)
    creds = %{"token" => attrs.token}
    existing = connection()

    with :ok <- check_envs(Map.values(config["service_envs"]), (existing || target).org_id) do
      case existing do
        nil -> create(target, attrs, config, creds, created_by)
        i -> rotate(i, config, creds)
      end
    end
  end

  # the envs receiving metrics must be live envs of the connection's org
  defp check_envs(ids, org_id) do
    case Enum.reject(ids, &own_env?(&1, org_id)) do
      [] ->
        :ok

      bad ->
        {:error,
         Error.new(:invalid_input, "Unknown environment for this organization", %{
           reason: "unknown_env",
           env_ids: bad
         })}
    end
  end

  defp own_env?(id, org_id) do
    with true <- is_binary(id),
         %{project_id: pid} <- Ket.Tenancy.get_environment(id),
         %{org_id: ^org_id} <- Ket.Tenancy.get_project(pid) do
      true
    else
      _ -> false
    end
  end

  defp connect_config(attrs, check) do
    rw = Env.current() || %{}
    own = rw[:service_id]
    services = Enum.uniq(Enum.reject([own | attrs[:services] || []], &is_nil/1))

    envs =
      Map.merge(
        attrs[:service_envs] || %{},
        if(own && attrs[:env_id], do: %{own => attrs[:env_id]}, else: %{})
      )

    %{
      "token_kind" => check.kind,
      "project_id" => check.project_id,
      "environment_id" => check.environment_id,
      "workspace_id" => check.workspaces |> List.first() |> then(&(&1 && &1.id)),
      "services" => services,
      "service_envs" => envs,
      "edge_sync" => attrs[:edge_sync] || "errors"
    }
  end

  defp create(target, attrs, config, creds, created_by) do
    with {:ok, i, _secret} <-
           Integrations.create(
             %{org_id: target.org_id},
             %{
               kind: "railway",
               name: attrs[:name] || "railway",
               config: config,
               credentials: creds
             },
             created_by
           ) do
      old = setting(@connection_key)
      put_setting(@connection_key, i.id)
      # 27 §13: the replica that connects first names the primary region
      Roles.default_primary()

      # 27 §5.2 step 5: the poller starts and the first backfill of the tracked services is queued
      {:ok, i} =
        Poller.backfill(
          i,
          config["services"],
          @first_backfill_days,
          System.system_time(:millisecond)
        )

      Poller.enqueue(i.id)

      {:ok, i,
       %{
         connection_id: [old, i.id],
         token_kind: [nil, config["token_kind"]],
         project_id: [nil, config["project_id"]]
       }}
    end
  end

  defp rotate(i, config, creds) do
    if i.config["project_id"] not in [nil, config["project_id"]] or
         i.config["environment_id"] not in [nil, config["environment_id"]] do
      {:error,
       Error.new(
         :invalid_input,
         "The new token reaches another Railway project or environment than the connection",
         %{
           reason: "other_scope"
         }
       )}
    else
      # tracked services and settings the admin chose stay; the token, its kind and scope are replaced
      keep =
        Map.take(i.config, [
          "services",
          "service_envs",
          "edge_sync",
          "edge_spans",
          "edge_all_max_per_s",
          "budget_share"
        ])

      config =
        Map.merge(config, keep, fn
          "services", new, old -> Enum.uniq(old ++ new)
          "service_envs", new, old -> Map.merge(new, old)
          _k, _new, old -> old
        end)

      with {:ok, updated, _} <-
             Integrations.update(%{org_id: i.org_id}, i.id, %{config: config, credentials: creds}) do
        {:ok, updated,
         %{
           token: ["[set]", "[rotated]"],
           token_kind: [i.config["token_kind"], config["token_kind"]]
         }}
      end
    end
  end

  @doc """
  Ket's own service through the instance connection: `%{conn, install, project_id, environment_id, service_id,
  region}` (the ids the token was checked against, else the `RAILWAY_*` ones). `{:error, conflict}` with reason
  `not_on_railway` or `not_connected`.
  """
  @spec own_service() :: {:ok, map()} | {:error, Error.t()}
  def own_service do
    with {:ok, rw} <- on_railway(),
         {:ok, i} <- connected(),
         {:ok, inst} <- Integrations.resolved(i, nil) do
      {:ok,
       %{
         conn: Kind.conn(inst),
         install: i,
         project_id: i.config["project_id"] || rw.project_id,
         environment_id: i.config["environment_id"] || rw.environment_id,
         service_id: rw.service_id,
         region: rw.region,
         own: true
       }}
    end
  end

  @doc """
  The scale target of service `sid` through the instance connection (27 §16 idea 8, #574): nil or Ket's own service
  id is `own_service/0`; another tracked service gets the same map with `own: false` and its project and
  environment, and with `write?` Ket must be allowed to write to it (`Ket.Railway.Services.writable/2`: `conflict`,
  reason `writes_off`, until `allow_writes`).
  """
  @spec service_target(String.t() | nil, boolean()) :: {:ok, map()} | {:error, Error.t()}
  def service_target(nil, _write?), do: own_service()

  def service_target(sid, write?) when is_binary(sid) do
    case Env.current() do
      %{service_id: ^sid} -> own_service()
      _ -> other_service(sid, write?)
    end
  end

  defp other_service(sid, write?) do
    with {:ok, i} <- connected(),
         {:ok, loc} <- if(write?, do: Services.writable(i, sid), else: tracked(i, sid)),
         {:ok, inst} <- Integrations.resolved(i, nil) do
      {:ok,
       %{
         conn: Kind.conn(inst),
         install: i,
         project_id: loc.project_id,
         environment_id: loc.environment_id,
         service_id: sid,
         region: nil,
         own: false
       }}
    end
  end

  defp tracked(i, sid) do
    if sid in (i.config["services"] || []),
      do: {:ok, Services.location(i, sid)},
      else: {:error, Error.new(:not_found, "service #{sid} is not tracked")}
  end

  @doc "Whether service `sid` of install `integration_id` is Ket's own service through the instance connection."
  @spec own?(String.t(), String.t()) :: boolean()
  def own?(integration_id, sid) do
    case Env.current() do
      %{service_id: ^sid} -> setting(@connection_key) == integration_id
      _ -> false
    end
  end

  defp on_railway do
    case Env.current() do
      %{service_id: s} = rw when is_binary(s) ->
        {:ok, rw}

      _ ->
        {:error, Error.new(:conflict, "Ket does not run on Railway", %{reason: "not_on_railway"})}
    end
  end

  defp connected do
    case connection() do
      nil ->
        {:error,
         Error.new(:conflict, "Connect Ket to Railway first (railway.connect)", %{
           reason: "not_connected"
         })}

      i ->
        {:ok, i}
    end
  end

  # --- status -------------------------------------------------------------------------------------------------------

  @doc """
  `railway.status` (27 §4): detection, adaptations, the cluster strategy and peers, the instance connection with
  its token's budget, whether `KET_RAILWAY_TOKEN` is set, the token page and the local preflight (`preflight/1`).
  """
  @spec status() :: map()
  def status do
    boot = Application.get_env(:ket, :boot, [])
    cfg = Application.get_env(:ket, Ket.Railway, [])
    rw = Env.current()
    strategy = Env.strategy(System.get_env(), boot)

    %{
      detected: rw != nil,
      mode: to_string(boot[:railway] || :auto),
      railway:
        rw &&
          Map.drop(rw, [
            :otlp_endpoint,
            :otlp_headers,
            :port,
            :snapshot_id,
            :tcp_proxy_domain,
            :tcp_proxy_port
          ]),
      adaptations: Env.adaptations(),
      strategy:
        Map.merge(strategy, %{node: to_string(node()), peers: Enum.map(Node.list(), &to_string/1)}),
      connection: connection_view(connection()),
      bootstrap_token: is_binary(cfg[:bootstrap_token]) and cfg[:bootstrap_token] != "",
      token_page_url:
        rw && rw.project_id && "https://railway.com/project/#{rw.project_id}/settings/tokens",
      preflight: preflight(boot)
    }
  end

  @doc "An install as `railway.status` shows the connection: settings, health and its token's budget, never the token."
  @spec connection_view(Integration.t() | nil) :: map() | nil
  def connection_view(nil), do: nil

  def connection_view(%Integration{} = i) do
    keys = Integrations.credential_keys(i)
    rate = rate(i)

    %{
      id: i.id,
      name: i.name,
      org_id: i.org_id,
      status: to_string(i.status),
      token_set: "token" in keys,
      token_kind: i.config["token_kind"],
      project_id: i.config["project_id"],
      environment_id: i.config["environment_id"],
      services: i.config["services"] || [],
      edge_sync: i.config["edge_sync"] || "errors",
      last_check_at: i.last_check_at && DateTime.to_iso8601(i.last_check_at),
      last_error: i.last_error,
      rate_limit: rate
    }
  end

  defp rate(i) do
    with {:ok, inst} <- Integrations.resolved(i, nil),
         token when is_binary(token) <- inst.credentials["token"] do
      s = Budget.state(Budget.key(token))
      now = System.system_time(:millisecond)

      %{
        limit: s.limit,
        remaining: s.remaining,
        reset_at: iso(s.reset_at),
        paused_until: if(s.paused_until > now, do: iso(s.paused_until)),
        throttled: s.paused_until > now
      }
    else
      _ -> nil
    end
  end

  @doc """
  The local checks of 27 §14.2 for running more than one replica: refusals (a local SQLite app DB, DuckDB, `file://`
  object storage, a volume on Ket's service) and warnings (draining under 30 s, the WAL on ephemeral disk).
  `[%{check, level: "refuse" | "warn", message}]`, empty when replicas are fine.
  """
  @spec preflight(keyword()) :: [map()]
  def preflight(boot) do
    rw = Env.current() || %{}
    volume = rw[:volume_mount_path]
    wal = boot[:wal_dir] || "/var/lib/ket/wal"

    [
      {Env.local_app_db?(boot[:app_db_url]), "app_db", "refuse",
       "The app DB is a local SQLite file: use Postgres or Turso for replicas"},
      {boot[:analytics_db] == :duckdb, "analytics_db", "refuse",
       "DuckDB runs on one node: use ClickHouse or Doris for replicas"},
      {String.starts_with?(boot[:storage_url] || "", "file://"), "storage", "refuse",
       "Objects are on local disk (file://): use S3-compatible storage for replicas"},
      {volume != nil, "volume", "refuse",
       "A volume is attached to Ket's service, and Railway runs no replicas with a volume: move KET_WAL_DIR to " <>
         "ephemeral disk and objects to S3"},
      {is_integer(rw[:draining_seconds]) and rw[:draining_seconds] < 30, "draining", "warn",
       "Draining is under 30 s: a stopping replica may not flush its WAL"},
      {rw != %{} and not under?(wal, volume), "wal", "warn",
       "The WAL is on ephemeral disk: events not yet flushed are lost when a replica is killed"}
    ]
    |> Enum.filter(&elem(&1, 0))
    |> Enum.map(fn {_, check, level, message} ->
      %{check: check, level: level, message: message}
    end)
  end

  defp under?(_path, nil), do: false

  defp under?(path, dir),
    do: path == dir or String.starts_with?(path, String.trim_trailing(dir, "/") <> "/")

  # --- settings -----------------------------------------------------------------------------------------------------

  @doc "A `railway.*` instance setting (JSON in `instance_settings`), or `default`."
  @spec setting(String.t(), term()) :: term()
  def setting("railway." <> _ = key, default \\ nil) do
    case Ket.Repo.one(from s in "instance_settings", where: s.key == ^key, select: s.value) do
      nil -> default
      raw -> Jason.decode!(raw)
    end
  end

  @doc "Stores a `railway.*` instance setting (nil deletes it)."
  @spec put_setting(String.t(), term()) :: :ok
  def put_setting("railway." <> _ = key, nil) do
    Ket.Repo.delete_all(from s in "instance_settings", where: s.key == ^key)
    :ok
  end

  def put_setting("railway." <> _ = key, value) do
    Ket.Repo.insert_all("instance_settings", [%{key: key, value: Jason.encode!(value)}],
      on_conflict: {:replace, [:value]},
      conflict_target: :key
    )

    :ok
  end

  # --- the "Railway tracing" otlp preset (27 §16 idea 4) --------------------------------------------------------------

  @tracing_signals ~w(request_traces script_spans ai_spans)

  @doc """
  Creates the "Railway tracing" `otlp` install in `target` (org, project or env): Railway's OTLP receiver
  (`OTEL_EXPORTER_OTLP_ENDPOINT`, `http/protobuf`, its `OTEL_EXPORTER_OTLP_HEADERS` as the install's headers)
  receiving kept request traces and script and AI spans (traces only: the receiver takes no logs or metrics), so
  Railway's trace view shows Ket's spans. `attrs`: `name` (default `railway-tracing`), `endpoint` (instead of the
  detected one), `signals` (a subset of the traces signals). `{:ok, install, secret}` like `Integrations.create/3`,
  or `invalid_input` (reason `no_tracing`) when Railway tracing is off and no endpoint is given.
  """
  @spec tracing_preset(map(), map(), String.t()) ::
          {:ok, Integration.t(), String.t() | nil} | {:error, Error.t() | Ecto.Changeset.t()}
  def tracing_preset(target, attrs, created_by) do
    rw = Env.current() || %{}
    signals = attrs[:signals] || @tracing_signals

    with {:ok, endpoint} <- tracing_endpoint(attrs[:endpoint] || rw[:otlp_endpoint]),
         :ok <- traces_only(signals -- @tracing_signals) do
      headers = otlp_headers(rw[:otlp_headers])

      Integrations.create(
        target,
        %{
          kind: "otlp",
          name: attrs[:name] || "railway-tracing",
          config: %{
            "endpoint" => endpoint,
            "protocol" => "http/protobuf",
            "signals" => signals,
            "service_name" => rw[:service_name] || "ket"
          },
          credentials: if(headers == %{}, do: %{}, else: %{"headers" => headers})
        },
        created_by
      )
    end
  end

  defp tracing_endpoint(endpoint) when is_binary(endpoint), do: {:ok, endpoint}

  defp tracing_endpoint(_),
    do:
      {:error,
       Error.new(
         :invalid_input,
         "Railway tracing is off for Ket's service: turn it on (railway_settings.apply_recommended, key " <>
           "tracing) and redeploy, or give the receiver's endpoint",
         %{reason: "no_tracing"}
       )}

  defp traces_only([]), do: :ok

  defp traces_only(bad),
    do:
      {:error,
       Error.new(:invalid_input, "Railway's receiver takes traces only: #{Enum.join(bad, ", ")}")}

  @doc "`OTEL_EXPORTER_OTLP_HEADERS` (`k=v,k2=v2`, values URL-encoded) as a map."
  @spec otlp_headers(String.t() | nil) :: %{String.t() => String.t()}
  def otlp_headers(nil), do: %{}

  def otlp_headers(raw) do
    for pair <- String.split(raw, ","),
        [k, v] <- [String.split(pair, "=", parts: 2)],
        k = String.trim(k),
        k != "",
        into: %{},
        do: {k, v |> String.trim() |> URI.decode()}
  end

  @doc "Runs the token check (`Ket.Railway.TokenCheck.run/2`)."
  @spec token_check(String.t(), keyword()) :: {:ok, map()} | {:error, Error.t()}
  def token_check(token, opts \\ []), do: TokenCheck.run(token, opts)

  defp iso(nil), do: nil
  defp iso(ms), do: ms |> DateTime.from_unix!(:millisecond) |> DateTime.to_iso8601()
end
