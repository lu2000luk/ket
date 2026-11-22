defmodule Ket.Connectors do
  @moduledoc """
  App-DB connectors (03 §12): a project's named connections to its customers' own databases, used by scripts
  (`utils.app.db("<name>")`, bridge op `appdb.query`) and the app API (Op `connectors.query`).

  Model: `Ket.Connectors.Connector` (project-level name + kind) and one `Ket.Connectors.EnvConfig` per environment
  (target, write-only credentials, mode, pool limits), so staging points at the staging DB under the same name.
  Drivers (`Ket.Connectors.Driver`), one per kind: `postgres` (`Ket.Connectors.Postgres`), `mysql`
  (`Ket.Connectors.MySQL`, also MariaDB), `redis` (`Ket.Connectors.Redis`), `mongodb` (`Ket.Connectors.MongoDB`),
  `sqlite` (`Ket.Connectors.SQLite`: Turso / libSQL over HTTP, local files behind
  `KET_CONNECTORS_ALLOW_LOCAL_FILES`), `clickhouse` (`Ket.Connectors.ClickHouse`) and `http`
  (`Ket.Connectors.HTTP`).

  Execution (`query/5`), in order:
    1. the connector (`cnn_` id or name) and its config in the caller's environment; `disabled` -> `unavailable`
    2. access: `:write` needs the config's `mode = read_write` (`forbidden` otherwise); read access on a
       read-write connector still runs read-only
    3. limits: `max_rows` default 1000, at most 10 000; replies at most 4 MiB (`truncated`); timeout = min(caller's
       `timeout_ms`, remaining deadline), statement timeout = min(that, the config's `statement_timeout_ms`)
    4. `cache_ttl_ms` (read access only, at most 5 min): per-node Cachex `:ket_connectors` keyed by
       sha256(connector, env, version, kind_op, payload, max_rows)
    5. circuit breaker per connector and env on this node: 5 consecutive connection-level failures open it for
       30 s (`unavailable`, reason `circuit_open`), mark the config `failing` and send the webhook event
       `connector.failing`; the next success closes it (`ok`, `connector.recovered`)
    6. the node-local pool (`Ket.Connectors.Pool`, `{connector, env, version}`), bounded at `max_concurrency` calls
       in flight (`rate_limited`, reason `connector_busy`)

  Egress (03 §12.3): the host is resolved by `Ket.Egress` and the pool connects to the pinned address. Loopback,
  link-local and metadata addresses are always refused; private ranges are allowed unless the config's
  `private_network` is false (OD-29). `config :ket, Ket.Connectors, allow_hosts: [...]` exempts exact hosts (tests,
  a database on Ket's own host). The guard runs when a config is stored and when a pool starts.

  Telemetry: `[:ket, :connectors, :query]` (`duration_us`; metadata `kind`, `connector_id`, `env_id`, `status`).
  SQL, params, keys and values are never logged.
  """
  use Boundary,
    deps: [
      Ket.Actor,
      Ket.Egress,
      Ket.Error,
      Ket.ID,
      Ket.Repo,
      Ket.Tenancy,
      Ket.Types.JSON,
      Ket.Webhooks
    ],
    exports: [
      Connector,
      Driver,
      EnvConfig,
      Pool,
      Postgres,
      Redis,
      MySQL,
      MongoDB,
      SQLite,
      ClickHouse,
      HTTP
    ]

  use Supervisor

  import Ecto.Query, only: [from: 2]
  import Cachex.Spec, only: [hook: 1]

  require Logger

  alias Ket.{Actor, Error, Repo}
  alias Ket.Connectors.{Connector, EnvConfig, Pool}

  @breaker :ket_connectors_breaker
  @cache :ket_connectors
  @failures 5
  @open_ms 30_000
  @max_rows 10_000
  @default_rows 1000
  @max_cache_ms 300_000
  @drivers %{
    postgres: Ket.Connectors.Postgres,
    mysql: Ket.Connectors.MySQL,
    redis: Ket.Connectors.Redis,
    mongodb: Ket.Connectors.MongoDB,
    sqlite: Ket.Connectors.SQLite,
    clickhouse: Ket.Connectors.ClickHouse,
    http: Ket.Connectors.HTTP
  }

  @type target :: %{
          required(:org_id) => String.t(),
          required(:project_id) => String.t(),
          optional(:env_id) => String.t() | nil
        }

  # --- supervision ------------------------------------------------------------------------------------------------

  @doc false
  def start_link(opts), do: Supervisor.start_link(__MODULE__, opts, name: __MODULE__)

  @impl true
  def init(_opts) do
    # owned by this supervisor: the breaker state lives as long as the pools
    :ets.new(@breaker, [:named_table, :public, :set, write_concurrency: true])

    Supervisor.init(
      [
        {Registry, keys: :unique, name: Ket.Connectors.Registry},
        {DynamicSupervisor, name: Ket.Connectors.Pools, strategy: :one_for_one},
        Supervisor.child_spec(
          {Cachex,
           [
             @cache,
             [hooks: [hook(module: Cachex.Limit.Scheduled, args: {10_000, [], []})]]
           ]},
          id: @cache
        )
      ],
      strategy: :one_for_one
    )
  end

  @doc "The driver module of `kind`, or `unavailable`."
  def driver(kind) do
    case Map.fetch(@drivers, kind) do
      {:ok, d} -> {:ok, d}
      :error -> {:error, Error.new(:unavailable, "no driver for #{kind} connectors")}
    end
  end

  @doc "Whether local SQLite file connectors are allowed (`KET_CONNECTORS_ALLOW_LOCAL_FILES`, default false)."
  def allow_local_files? do
    boot = Application.get_env(:ket, :boot, [])
    setting(:allow_local_files, Keyword.get(boot, :connectors_allow_local_files, false)) == true
  end

  @doc "The kinds with a driver."
  def driver_kinds, do: Map.keys(@drivers)

  # --- connectors -------------------------------------------------------------------------------------------------

  @spec create(target(), map()) :: {:ok, Connector.t()} | {:error, Ecto.Changeset.t()}
  def create(target, attrs) do
    %Connector{org_id: target.org_id, project_id: target.project_id}
    |> Connector.changeset(attrs, [:name, :kind, :description])
    |> Repo.insert()
  end

  @doc "Renames or re-describes a connector (the kind is fixed)."
  def update(target, id, attrs) do
    with {:ok, c} <- get(target, id),
         do: c |> Connector.changeset(attrs, [:name, :description]) |> Repo.update()
  end

  @doc "Soft-deletes a connector and its environment configs; this node's pools drain."
  def delete(target, id) do
    with {:ok, c} <- get(target, id) do
      Repo.delete_all(from e in EnvConfig, where: e.connector_id == ^c.id)
      {:ok, c} = c |> Ecto.Changeset.change(deleted_at: DateTime.utc_now()) |> Repo.update()
      Repo.after_commit(fn -> drain_all(c) end)
      {:ok, c}
    end
  end

  defp drain_all(c) do
    spec = [{{{c.id, :"$1", :_}, :_, :_}, [], [:"$1"]}]

    for env <- Ket.Connectors.Registry |> Registry.select(spec) |> Enum.uniq(),
        do: Pool.drain(c.id, env, -1)
  end

  @doc "The live connector `ref` (`cnn_` id or name) of the target's project."
  def get(target, ref) when is_binary(ref) do
    base = from c in Connector, where: c.project_id == ^target.project_id and is_nil(c.deleted_at)

    q =
      case Ecto.Type.cast(Connector.__schema__(:type, :id), ref) do
        {:ok, id} when is_binary(id) -> from c in base, where: c.id == ^id
        _ -> from c in base, where: c.name == ^ref
      end

    case Repo.one(q) do
      nil -> {:error, Error.new(:not_found, "connector not found")}
      c -> {:ok, c}
    end
  end

  def get(%{project_id: p}, %Connector{project_id: p} = c), do: {:ok, c}
  def get(_target, _ref), do: {:error, Error.new(:not_found, "connector not found")}

  @doc "A page of the project's connectors, oldest first."
  def page(target, opts) do
    q = from c in Connector, where: c.project_id == ^target.project_id and is_nil(c.deleted_at)
    Repo.Page.query(q, [asc: :inserted_at, asc: :id], opts[:limit], opts[:after])
  end

  @doc "The environment configs of `connector`, by env id."
  def configs(%Connector{id: id}),
    do: Repo.all(from e in EnvConfig, where: e.connector_id == ^id, order_by: e.env_id)

  @doc "The config of `connector` in `env_id`, or nil."
  def config(%Connector{id: id}, env_id),
    do: Repo.one(from e in EnvConfig, where: e.connector_id == ^id and e.env_id == ^env_id)

  # --- environment configs -----------------------------------------------------------------------------------------

  @doc """
  Sets the connector's config in the target environment (upsert). `attrs`: `settings`, `credentials` (kept when
  left out), `url` (a connection URL of the kind, `parse_url/2`, split into settings and credentials; explicit
  fields win), `mode`, `private_network`, `pool_size`, `max_concurrency`, `statement_timeout_ms`, `enabled`.
  Every change bumps `version` (new pools) and resets the status to `untested` (`disabled` when not enabled).
  """
  def configure(target, ref, attrs, %Actor{} = actor) do
    with {:ok, c} <- get(target, ref),
         {:ok, driver} <- driver(c.kind),
         {:ok, url_settings, url_creds} <- parse_url(c.kind, attrs[:url]) do
      old = config(c, target.env_id)

      settings =
        Map.merge(url_settings, stringify(attrs[:settings] || (old && old.settings) || %{}))

      creds = credentials(attrs[:credentials], url_creds, old)

      cs =
        EnvConfig.changeset(
          old || %EnvConfig{connector_id: c.id, env_id: target.env_id},
          fields(attrs, settings, creds, old, actor)
        )

      with :ok <- validate(driver, settings, creds),
           {:ok, _ip} <-
             guard(driver.host(settings), Ecto.Changeset.get_field(cs, :private_network)),
           {:ok, e} <- save(cs, old) do
        Repo.after_commit(fn -> Pool.drain(c.id, target.env_id, e.version) end)
        :ets.delete(@breaker, {c.id, target.env_id})
        {:ok, c, e, old}
      end
    end
  end

  # given credentials merge over the URL's; neither keeps the stored ones
  defp credentials(nil, url, old) when url == %{}, do: (old && old.credentials) || %{}
  defp credentials(nil, url, _old), do: url
  defp credentials(given, url, _old), do: Map.merge(url, stringify(given))

  defp fields(attrs, settings, creds, old, actor) do
    attrs
    |> Map.take([:mode, :private_network, :pool_size, :max_concurrency, :statement_timeout_ms])
    |> Map.merge(%{
      settings: settings,
      credentials: creds,
      fingerprint: fingerprint(creds),
      status: if(Map.get(attrs, :enabled, true) == false, do: :disabled, else: :untested),
      version: if(old, do: old.version + 1, else: 1),
      updated_by: actor_ref(actor)
    })
  end

  defp save(cs, nil), do: Repo.insert(cs)
  defp save(cs, _old), do: Repo.update(cs)

  defp validate(driver, settings, creds) do
    case driver.validate(settings, creds) do
      :ok -> :ok
      {:error, msg} -> {:error, Error.new(:invalid_input, msg)}
    end
  end

  @doc "Removes the connector's config in the target environment."
  def unconfigure(target, ref) do
    with {:ok, c} <- get(target, ref),
         %EnvConfig{} = e <- config(c, target.env_id) || not_configured(c, :not_found),
         {:ok, _} <- Repo.delete(e) do
      Repo.after_commit(fn -> Pool.drain(c.id, target.env_id, -1) end)
      {:ok, c, e}
    end
  end

  defp not_configured(c, code),
    do:
      {:error,
       Error.new(code, "connector #{c.name} is not configured in this environment", %{
         reason: "not_configured"
       })}

  defp actor_ref(%Actor{kind: kind, id: id}), do: "#{kind}:#{id}"

  defp fingerprint(creds) when creds == %{}, do: nil

  defp fingerprint(creds) do
    bin = creds |> Enum.sort() |> :erlang.term_to_binary()
    "sha256:" <> (:crypto.hash(:sha256, bin) |> binary_part(0, 8) |> Base.encode16(case: :lower))
  end

  defp stringify(%{} = m), do: Map.new(m, fn {k, v} -> {to_string(k), stringify(v)} end)
  defp stringify(v), do: v

  @schemes %{
    postgres: ["postgres", "postgresql"],
    mysql: ["mysql", "mariadb"],
    redis: ["redis", "rediss"],
    mongodb: ["mongodb"],
    clickhouse: ["clickhouse", "clickhouses", "http", "https"]
  }

  @doc """
  `{settings, credentials}` from a connection URL: `postgres[ql]://` (`sslmode`), `mysql://` / `mariadb://`
  (`ssl-mode`, `ssl=true`), `redis[s]://`, `mongodb://` (`authSource`, `tls`/`ssl`), `clickhouse[s]://` or
  `http[s]://` (the ClickHouse HTTP interface), sqlite `libsql://` / `https://` (Turso, `authToken`) or
  `file:<path>`, and http `http[s]://` (the base URL; userinfo becomes basic auth).
  """
  def parse_url(_kind, nil), do: {:ok, %{}, %{}}
  def parse_url(:sqlite, url) when is_binary(url), do: sqlite_url(URI.parse(url))
  def parse_url(:http, url) when is_binary(url), do: http_url(URI.parse(url))

  def parse_url(kind, url) when is_binary(url) do
    with %URI{scheme: scheme, host: host} = uri when is_binary(host) and host != "" <-
           URI.parse(url),
         true <- scheme in Map.get(@schemes, kind, []) do
      {user, pass} = userinfo(uri.userinfo)
      query = URI.decode_query(uri.query || "")
      path = String.trim_leading(uri.path || "", "/")

      settings =
        %{"host" => host, "port" => uri.port}
        |> Map.merge(url_target(kind, scheme, path, query))
        |> Map.reject(fn {_, v} -> is_nil(v) or v == "" end)

      creds = %{"username" => user, "password" => pass} |> Map.reject(fn {_, v} -> is_nil(v) end)
      {:ok, settings, creds}
    else
      _ -> url_error(kind)
    end
  end

  def parse_url(kind, _url), do: url_error(kind)

  defp url_error(kind),
    do: {:error, Error.new(:invalid_input, "url must be a #{kind} connection URL")}

  defp sqlite_url(%URI{scheme: "file"} = uri) do
    path = URI.decode((uri.host || "") <> (uri.path || ""))
    if path == "", do: url_error(:sqlite), else: {:ok, %{"path" => path}, %{}}
  end

  defp sqlite_url(%URI{scheme: scheme, host: host} = uri)
       when scheme in ["libsql", "https", "http"] and is_binary(host) and host != "" do
    query = URI.decode_query(uri.query || "")
    http = if scheme == "http", do: "http", else: "https"
    port = if uri.port && uri.port != URI.default_port(scheme), do: ":#{uri.port}", else: ""
    creds = if query["authToken"], do: %{"auth_token" => query["authToken"]}, else: %{}
    {:ok, %{"url" => "#{http}://#{host}#{port}"}, creds}
  end

  defp sqlite_url(_uri), do: url_error(:sqlite)

  defp http_url(%URI{scheme: scheme, host: host} = uri)
       when scheme in ["http", "https"] and is_binary(host) and host != "" do
    {user, pass} = userinfo(uri.userinfo)
    base = URI.to_string(%{uri | userinfo: nil, query: nil, fragment: nil})
    creds = %{"username" => user, "password" => pass} |> Map.reject(fn {_, v} -> is_nil(v) end)
    {:ok, %{"base_url" => base}, creds}
  end

  defp http_url(_uri), do: url_error(:http)

  defp url_target(:postgres, _scheme, path, q) do
    tls =
      case q["sslmode"] do
        m when m in ["verify-full", "verify-ca"] -> %{"mode" => "verify_full"}
        "require" -> %{"mode" => "require"}
        "disable" -> %{"mode" => "disable"}
        _ -> nil
      end

    %{"database" => URI.decode(path), "tls" => tls}
  end

  defp url_target(:redis, scheme, path, _q) do
    db =
      case Integer.parse(path) do
        {n, ""} -> n
        _ -> nil
      end

    %{"database" => db, "tls" => if(scheme == "rediss", do: %{"mode" => "verify_full"})}
  end

  defp url_target(:mysql, scheme, path, q) do
    tls =
      case {String.downcase(q["ssl-mode"] || q["sslmode"] || ""), q["ssl"]} do
        {m, _} when m in ["verify_identity", "verify_ca"] -> %{"mode" => "verify_full"}
        {m, _} when m in ["required", "preferred"] -> %{"mode" => "require"}
        {"disabled", _} -> %{"mode" => "disable"}
        {_, "true"} -> %{"mode" => "verify_full"}
        _ -> nil
      end

    %{
      "database" => URI.decode(path),
      "tls" => tls,
      "flavor" => if(scheme == "mariadb", do: "mariadb")
    }
  end

  defp url_target(:mongodb, _scheme, path, q) do
    tls = if "true" in [q["tls"], q["ssl"]], do: %{"mode" => "verify_full"}
    %{"database" => URI.decode(path), "auth_source" => q["authSource"], "tls" => tls}
  end

  defp url_target(:clickhouse, scheme, path, _q) do
    tls =
      if scheme in ["https", "clickhouses"],
        do: %{"mode" => "verify_full"},
        else: %{"mode" => "disable"}

    %{"database" => URI.decode(path), "tls" => tls}
  end

  defp userinfo(nil), do: {nil, nil}

  defp userinfo(info) do
    case String.split(info, ":", parts: 2) do
      [u, p] -> {blank(URI.decode(u)), URI.decode(p)}
      [u] -> {blank(URI.decode(u)), nil}
    end
  end

  defp blank(""), do: nil
  defp blank(s), do: s

  # no network target (a local SQLite file)
  defp guard(nil, _private), do: {:ok, nil}

  defp guard(host, private) when is_binary(host) do
    bare = host |> String.trim_leading("[") |> String.trim_trailing("]")

    case Ket.Egress.resolve(%URI{host: bare},
           allow_private: private,
           allow_hosts: setting(:allow_hosts, [])
         ) do
      {:ok, ip} ->
        {:ok, ip}

      {:error, {:blocked, r}} ->
        {:error,
         Error.new(:forbidden, "egress blocked: #{host} is a #{r} address", %{
           reason: "egress_blocked"
         })}

      {:error, _} ->
        {:error, Error.new(:connector_error, "#{host} does not resolve", %{reason: "nxdomain"})}
    end
  end

  defp guard(_host, _private),
    do: {:error, Error.new(:invalid_input, "settings.host is required")}

  defp setting(key, default),
    do: :ket |> Application.get_env(__MODULE__, []) |> Keyword.get(key, default)

  # --- test --------------------------------------------------------------------------------------------------------

  @doc """
  Connects once without a pool (`SELECT`-ready Postgres session / `PING`), records `status` (`ok` or `failing`),
  `last_tested_at`, `last_latency_ms` and `last_error`, and returns `%{ok, status, latency_ms, error}`. A disabled
  config is tested but stays `disabled`.
  """
  def test(target, ref, timeout \\ 5_000) do
    with {:ok, c} <- get(target, ref),
         {:ok, driver} <- driver(c.kind),
         {:ok, e} <- configured(c, target.env_id) do
      t0 = System.monotonic_time(:millisecond)

      result = ping(driver, e, timeout)

      ms = System.monotonic_time(:millisecond) - t0
      {status, error} = if result == :ok, do: {:ok, nil}, else: {:failing, elem(result, 1)}
      status = if e.status == :disabled, do: :disabled, else: status

      Repo.update_all(
        from(x in EnvConfig, where: x.connector_id == ^c.id and x.env_id == ^e.env_id),
        set: [
          status: status,
          last_error: error,
          last_latency_ms: ms,
          last_tested_at: DateTime.utc_now()
        ]
      )

      if result == :ok, do: :ets.delete(@breaker, {c.id, e.env_id})
      {:ok, %{ok: result == :ok, status: to_string(status), latency_ms: ms, error: error}}
    end
  end

  defp ping(driver, e, timeout) do
    case resolve(driver, e) do
      {:ok, cfg} -> driver.ping(cfg, timeout)
      {:error, %Error{message: m}} -> {:error, m}
    end
  end

  defp configured(c, env_id) do
    case config(c, env_id) do
      nil -> not_configured(c, :unavailable)
      e -> {:ok, e}
    end
  end

  defp resolve(driver, %EnvConfig{} = e) do
    host = driver.host(e.settings)

    with {:ok, ip} <- guard(host, e.private_network) do
      {:ok,
       %{
         ip: ip,
         host: host,
         settings: e.settings,
         credentials: e.credentials || %{},
         tls: e.settings["tls"],
         mode: e.mode,
         pool_size: e.pool_size,
         statement_timeout_ms: e.statement_timeout_ms,
         private_network: e.private_network,
         allow_hosts: setting(:allow_hosts, [])
       }}
    end
  end

  # --- query ------------------------------------------------------------------------------------------------------

  @doc """
  Runs `kind_op` with `payload` on connector `ref` (name, `cnn_` id or `%Connector{}`) in the target environment.
  Opts: `access` (`:read` default, `:write`, or `:prefer_write`: write where the config is `read_write`, else
  read), `timeout_ms`, `max_rows`, `cache_ttl_ms`, `deadline_mono_ms` (the caller's deadline,
  `System.monotonic_time(:millisecond)`).
  """
  def query(target, ref, kind_op, payload, opts \\ [])
      when is_binary(kind_op) and is_map(payload) do
    with {:ok, c} <- get(target, ref),
         {:ok, driver} <- driver(c.kind),
         {:ok, e} <- configured(c, target.env_id),
         access = access(Keyword.get(opts, :access, :read), e.mode),
         :ok <- usable(c, e, access),
         {:ok, qopts} <- query_opts(e, opts, access) do
      run = fn -> execute(c, e, driver, kind_op, payload, qopts) end
      cached(c, e, kind_op, payload, qopts, opts[:cache_ttl_ms], fn -> measure(c, e, run) end)
    end
  end

  defp access(:prefer_write, :read_write), do: :write
  defp access(:prefer_write, _mode), do: :read
  defp access(access, _mode), do: access

  defp usable(c, %EnvConfig{status: :disabled}, _access),
    do:
      {:error,
       Error.new(:unavailable, "connector #{c.name} is disabled in this environment", %{
         reason: "disabled"
       })}

  defp usable(c, %EnvConfig{mode: :read_only}, :write),
    do:
      {:error,
       Error.new(:forbidden, "connector #{c.name} is read-only in this environment", %{
         reason: "read_only"
       })}

  defp usable(_c, _e, access) when access in [:read, :write], do: :ok

  defp query_opts(e, opts, access) do
    remaining =
      case opts[:deadline_mono_ms] do
        nil -> nil
        d -> d - System.monotonic_time(:millisecond)
      end

    timeout =
      [opts[:timeout_ms] || e.statement_timeout_ms + 1_000, remaining]
      |> Enum.reject(&is_nil/1)
      |> Enum.min()

    max_rows = opts[:max_rows] || @default_rows

    cond do
      timeout <= 0 ->
        {:error, Error.new(:deadline_exceeded, "no time left for the query")}

      not (is_integer(max_rows) and max_rows in 1..@max_rows) ->
        {:error, Error.new(:invalid_input, "max_rows must be 1..#{@max_rows}")}

      true ->
        {:ok,
         %{
           access: access,
           timeout: timeout,
           max_rows: max_rows,
           statement_timeout_ms: max(min(e.statement_timeout_ms, timeout), 1)
         }}
    end
  end

  defp cached(_c, _e, _op, _payload, %{access: :write}, _ttl, fun), do: fun.()
  defp cached(_c, _e, _op, _payload, _qopts, ttl, fun) when ttl in [nil, 0], do: fun.()

  defp cached(c, e, op, payload, qopts, ttl, fun) when is_integer(ttl) and ttl > 0 do
    key =
      :crypto.hash(
        :sha256,
        :erlang.term_to_binary({c.id, e.env_id, e.version, op, payload, qopts.max_rows})
      )

    case Cachex.get(@cache, key) do
      {:ok, nil} ->
        with {:ok, data} <- fun.() do
          {:ok, true} = Cachex.put(@cache, key, data, expire: min(ttl, @max_cache_ms))
          {:ok, data}
        end

      {:ok, data} ->
        {:ok, data}
    end
  end

  defp cached(_c, _e, _op, _payload, _qopts, _ttl, _fun),
    do: {:error, Error.new(:invalid_input, "cache_ttl_ms must be a positive integer")}

  defp measure(c, e, fun) do
    t0 = System.monotonic_time(:microsecond)
    result = fun.()

    :telemetry.execute(
      [:ket, :connectors, :query],
      %{duration_us: System.monotonic_time(:microsecond) - t0},
      %{
        kind: c.kind,
        connector_id: c.id,
        env_id: e.env_id,
        status: if(match?({:ok, _}, result), do: :ok, else: elem(result, 1).code)
      }
    )

    result
  end

  defp execute(c, e, driver, op, payload, qopts) do
    key = {c.id, e.env_id, e.version}

    with :ok <- breaker_closed(c, e),
         {:ok, entry} <- pool(key, driver, e) do
      outcome(c, e, Pool.run(entry, e.max_concurrency, &driver.query(&1, op, payload, qopts)))
    else
      {:error, {:connect, _}} = failed -> outcome(c, e, failed)
      {:error, %Error{}} = err -> err
    end
  end

  defp pool(key, driver, e) do
    case Pool.lookup(key) do
      nil -> with({:ok, cfg} <- resolve(driver, e), do: Pool.checkout(key, driver, cfg))
      entry -> {:ok, entry}
    end
  end

  defp outcome(c, e, {:error, {:connect, msg}}) do
    breaker_failure(c, e, msg)

    {:error,
     Error.new(:connector_error, "cannot reach connector #{c.name}: #{msg}", %{reason: "connect"})}
  end

  defp outcome(_c, _e, {:error, %Error{code: :rate_limited}} = busy), do: busy

  defp outcome(c, e, result) do
    breaker_success(c, e)
    result
  end

  # --- circuit breaker --------------------------------------------------------------------------------------------

  @doc "This node's breaker state of `connector_id` in `env_id`: `closed`, `open` or `half_open`."
  def breaker(connector_id, env_id) do
    now = System.monotonic_time(:millisecond)

    case :ets.lookup(@breaker, {connector_id, env_id}) do
      [{_, n, until}] when n >= @failures and until > now -> "open"
      [{_, n, _}] when n >= @failures -> "half_open"
      _ -> "closed"
    end
  end

  defp breaker_closed(c, e) do
    if breaker(c.id, e.env_id) == "open",
      do:
        {:error,
         Error.new(
           :unavailable,
           "connector #{c.name} is failing: circuit open for up to #{div(@open_ms, 1000)} s",
           %{reason: "circuit_open"}
         )},
      else: :ok
  end

  defp breaker_failure(c, e, msg) do
    key = {c.id, e.env_id}
    n = :ets.update_counter(@breaker, key, {2, 1}, {key, 0, 0})

    if n >= @failures do
      :ets.update_element(@breaker, key, {3, System.monotonic_time(:millisecond) + @open_ms})
      if n == @failures, do: transition(c, e, :failing, msg)
    end
  end

  defp breaker_success(c, e) do
    case :ets.take(@breaker, {c.id, e.env_id}) do
      [{_, n, _}] when n >= @failures -> transition(c, e, :ok, nil)
      _ -> :ok
    end
  end

  defp transition(c, e, status, msg) do
    Logger.warning("connector #{c.id} in #{e.env_id} is #{status}")

    object = %{
      connector_id: c.id,
      name: c.name,
      kind: to_string(c.kind),
      status: to_string(status),
      error: msg
    }

    type = if status == :failing, do: "connector.failing", else: "connector.recovered"

    Repo.transact_write(fn ->
      Repo.update_all(
        from(x in EnvConfig,
          where: x.connector_id == ^c.id and x.env_id == ^e.env_id and x.status != :disabled
        ),
        set: [status: status, last_error: msg]
      )

      Ket.Webhooks.enqueue(type, e.env_id, %Actor{kind: :system, id: "system"}, object)
      {:ok, nil}
    end)
  rescue
    # the breaker must work without the app DB or Oban (both can be what is failing on this node)
    err -> Logger.error("connector status update failed: #{Exception.message(err)}")
  end

  # --- project settings -------------------------------------------------------------------------------------------

  @doc """
  The project's connector settings: `model_queries` (OD-70, default false) lets MCP and the agent run
  `connectors.query` (read-only, at most 200 rows).
  """
  def settings(project_id) do
    case Ket.Tenancy.get_project(project_id) do
      nil -> {:error, Error.new(:not_found, "project not found")}
      p -> {:ok, read_settings(p)}
    end
  end

  defp read_settings(p),
    do: %{model_queries: get_in(p.settings || %{}, ["connectors", "model_queries"]) == true}

  @doc "Updates the project's connector settings."
  def update_settings(project_id, %{} = attrs) do
    with p when not is_nil(p) <- Ket.Tenancy.get_project(project_id),
         old = read_settings(p),
         new = Map.merge(old, Map.take(attrs, [:model_queries])),
         settings =
           Map.put(p.settings || %{}, "connectors", %{"model_queries" => new.model_queries}),
         {:ok, _} <- Ket.Tenancy.update_project(p, %{settings: settings}) do
      {:ok, old, new}
    else
      nil -> {:error, Error.new(:not_found, "project not found")}
      {:error, _} = e -> e
    end
  end
end
