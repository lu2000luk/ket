defmodule Ket.Railway.Env do
  @moduledoc """
  Railway detection and boot adaptations (27 §3.1, §4). Pure functions over the environment map, so
  `config/runtime.exs` calls them before `Ket.Config.from_env/2` and stores the result in
  `config :ket, Ket.Railway, env: …, adaptations: […]`; `current/0` reads it back.

  Railway is detected when `RAILWAY_ENVIRONMENT_ID` and `RAILWAY_SERVICE_ID` are set and `KET_RAILWAY` is not
  `off`. `read/1` is then a map of the §3.1 variables (ids and names, replica, region, deployment, domains, volume,
  deploy settings, git facts of GitHub-triggered deploys, and `tracing` when `OTEL_EXPORTER_OTLP_ENDPOINT` points at
  Railway's receiver), else nil. No token is needed for any of it.

  Adaptations, only when detected (each listed by `railway.status` and logged once at boot):

  - `http_port`: `KET_HTTP_PORT` unset and `PORT` set → the public listener uses `PORT` (`adapt/2`, before parsing);
  - `telemetry_otlp`: Railway tracing on and `KET_TELEMETRY_OTLP_ENDPOINT` unset → Ket's own traces go to Railway's
    receiver (`adapt/2`; read by the self-telemetry of #125);
  - `bind`: the public listener binds `::` (dual stack) so IPv6-only private networks reach it;
  - `trusted_proxies`: the `railway` preset joins the trusted proxies (`Ket.Proxy`);
  - `public_health`: the public listener answers `/_health/live` and `/_health/ready` (status only), because
    Railway's healthcheck reaches only the service port;
  - `cluster_strategy`: `KET_CLUSTER_STRATEGY` unset → `railway` when the backends allow more than one node, else
    `none` with the reason (`strategy/2`; the `Ket.Cluster.Railway` topology arrives with #569).
  """

  @vars [
    project_id: "RAILWAY_PROJECT_ID",
    project_name: "RAILWAY_PROJECT_NAME",
    environment_id: "RAILWAY_ENVIRONMENT_ID",
    environment_name: "RAILWAY_ENVIRONMENT_NAME",
    service_id: "RAILWAY_SERVICE_ID",
    service_name: "RAILWAY_SERVICE_NAME",
    replica_id: "RAILWAY_REPLICA_ID",
    region: "RAILWAY_REPLICA_REGION",
    deployment_id: "RAILWAY_DEPLOYMENT_ID",
    snapshot_id: "RAILWAY_SNAPSHOT_ID",
    private_domain: "RAILWAY_PRIVATE_DOMAIN",
    public_domain: "RAILWAY_PUBLIC_DOMAIN",
    tcp_proxy_domain: "RAILWAY_TCP_PROXY_DOMAIN",
    volume_name: "RAILWAY_VOLUME_NAME",
    volume_mount_path: "RAILWAY_VOLUME_MOUNT_PATH"
  ]
  @ints [
    tcp_proxy_port: "RAILWAY_TCP_PROXY_PORT",
    draining_seconds: "RAILWAY_DEPLOYMENT_DRAINING_SECONDS",
    overlap_seconds: "RAILWAY_DEPLOYMENT_OVERLAP_SECONDS",
    healthcheck_timeout_s: "RAILWAY_HEALTHCHECK_TIMEOUT_SEC"
  ]
  @git [
    commit_sha: "RAILWAY_GIT_COMMIT_SHA",
    branch: "RAILWAY_GIT_BRANCH",
    repo_owner: "RAILWAY_GIT_REPO_OWNER",
    repo_name: "RAILWAY_GIT_REPO_NAME",
    author: "RAILWAY_GIT_AUTHOR"
  ]

  @type t :: map()
  @type adaptation :: %{key: String.t(), detail: String.t()}

  @doc "Whether `KET_RAILWAY` is `off` (detection and every adaptation disabled)."
  @spec off?(map()) :: boolean()
  def off?(env), do: String.downcase(String.trim(env["KET_RAILWAY"] || "")) == "off"

  @doc "The detection map of `env` (§3.1), or nil when not on Railway or `KET_RAILWAY=off`."
  @spec read(map()) :: t() | nil
  def read(env) do
    if off?(env) or blank?(env["RAILWAY_ENVIRONMENT_ID"]) or blank?(env["RAILWAY_SERVICE_ID"]) do
      nil
    else
      otlp = val(env["OTEL_EXPORTER_OTLP_ENDPOINT"])
      tracing? = railway_host?(otlp)

      git = for {k, var} <- @git, v = val(env[var]), into: %{}, do: {k, v}

      %{}
      |> Map.merge(Map.new(@vars, fn {k, var} -> {k, val(env[var])} end))
      |> Map.merge(Map.new(@ints, fn {k, var} -> {k, int(env[var])} end))
      |> Map.merge(%{
        git: if(git == %{}, do: nil, else: git),
        tracing: tracing?,
        otlp_endpoint: if(tracing?, do: otlp),
        # the receiver's credentials (`k=v,k2=v2`): only the "Railway tracing" otlp preset reads them (#573)
        otlp_headers: if(tracing?, do: val(env["OTEL_EXPORTER_OTLP_HEADERS"])),
        port: int(env["PORT"])
      })
    end
  end

  @doc """
  The environment with the pre-parse adaptations applied (`http_port`, `telemetry_otlp`) and their records. `rw` is
  `read(env)`; nil changes nothing.
  """
  @spec adapt(map(), t() | nil) :: {map(), [adaptation()]}
  def adapt(env, nil), do: {env, []}

  def adapt(env, rw) do
    {env, done} =
      if blank?(env["KET_HTTP_PORT"]) and rw.port,
        do:
          {Map.put(env, "KET_HTTP_PORT", Integer.to_string(rw.port)),
           [%{key: "http_port", detail: "the public listener uses PORT #{rw.port}"}]},
        else: {env, []}

    if rw.tracing and blank?(env["KET_TELEMETRY_OTLP_ENDPOINT"]),
      do:
        {Map.put(env, "KET_TELEMETRY_OTLP_ENDPOINT", rw.otlp_endpoint),
         done ++
           [%{key: "telemetry_otlp", detail: "Ket's own traces go to Railway's OTLP receiver"}]},
      else: {env, done}
  end

  @doc "The adaptations decided after parsing (`bind`, `trusted_proxies`, `public_health`, `cluster_strategy`)."
  @spec boot_adaptations(t() | nil, map(), keyword()) :: [adaptation()]
  def boot_adaptations(nil, _env, _boot), do: []

  def boot_adaptations(rw, env, boot) do
    strategy =
      case strategy(env, boot) do
        %{configured: c} when c != nil ->
          []

        %{effective: "railway"} ->
          [
            %{
              key: "cluster_strategy",
              detail: "railway: replicas cluster over private networking"
            }
          ]

        %{effective: e, reason: r} ->
          [%{key: "cluster_strategy", detail: "#{e}: #{r}"}]
      end

    [
      %{key: "bind", detail: "the public listener binds :: (IPv4 and IPv6)"},
      trusted_proxies(rw),
      %{
        key: "public_health",
        detail: "/_health/live and /_health/ready answer on the public port"
      }
    ] ++ strategy
  end

  # mirrors Ket.Proxy's config: a TCP proxy reaches the container from public addresses past the HTTP edge
  defp trusted_proxies(%{tcp_proxy_domain: d}) when is_binary(d),
    do: %{
      key: "trusted_proxies",
      detail:
        "the railway proxy preset is off: a TCP proxy (#{d}) reaches Ket past the HTTP edge, so X-Real-IP is not trusted"
    }

  defp trusted_proxies(_rw),
    do: %{key: "trusted_proxies", detail: "the railway proxy preset is trusted"}

  @doc """
  The cluster strategy (27 §12.1): `configured` (`KET_CLUSTER_STRATEGY` or nil), `effective` and, for `none`,
  `reason` (the app DB is a local SQLite file, or the analytics backend is DuckDB).
  """
  @spec strategy(map(), keyword()) :: %{
          effective: String.t(),
          configured: String.t() | nil,
          reason: String.t() | nil
        }
  def strategy(env, boot) do
    configured = val(env["KET_CLUSTER_STRATEGY"])

    cond do
      configured != nil -> %{effective: configured, configured: configured, reason: nil}
      reason = single_node(boot) -> %{effective: "none", configured: nil, reason: reason}
      true -> %{effective: "railway", configured: nil, reason: nil}
    end
  end

  @doc "Why `boot` runs on one node only (nil: several nodes are fine)."
  @spec single_node(keyword()) :: String.t() | nil
  def single_node(boot) do
    cond do
      local_app_db?(boot[:app_db_url]) -> "the app DB is a local SQLite file"
      boot[:analytics_db] == :duckdb -> "the analytics backend is DuckDB"
      true -> nil
    end
  end

  @doc "Whether an app DB URL is a local SQLite file (one node only)."
  @spec local_app_db?(String.t() | nil) :: boolean()
  def local_app_db?("file:" <> _), do: true
  def local_app_db?(_url), do: false

  @doc "The detection map of this node (`config :ket, Ket.Railway, env:`), or nil."
  @spec current() :: t() | nil
  def current, do: Application.get_env(:ket, Ket.Railway, [])[:env]

  @doc "The adaptations of this node, in the order they were decided."
  @spec adaptations() :: [adaptation()]
  def adaptations, do: Application.get_env(:ket, Ket.Railway, [])[:adaptations] || []

  @doc "Whether a URL's host is one of Railway's (`*.railway.internal`, `*.railway.app`, `*.railway.com`)."
  @spec railway_host?(String.t() | nil) :: boolean()
  def railway_host?(nil), do: false

  def railway_host?(url) do
    case URI.parse(url) do
      %URI{host: h} when is_binary(h) ->
        Enum.any?(
          ~w(railway.internal railway.app railway.com),
          &(h == &1 or String.ends_with?(h, "." <> &1))
        )

      _ ->
        false
    end
  end

  defp blank?(v), do: v == nil or String.trim(v) == ""
  defp val(v), do: if(blank?(v), do: nil, else: String.trim(v))

  defp int(v) do
    case v && Integer.parse(String.trim(v)) do
      {n, ""} when n >= 0 -> n
      _ -> nil
    end
  end
end
