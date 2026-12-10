defmodule KetWeb.Obs do
  @moduledoc """
  `/obs/v1/` (21 §5.3): the read-only Tempo (`/obs/v1/tempo/…`), Jaeger (`/obs/v1/jaeger/…`), Loki
  (`/obs/v1/loki/…`), Elasticsearch (`/obs/v1/es/…`) and Prometheus (`/obs/v1/prometheus/…`) query APIs and the
  product metrics scrape (`/obs/v1/metrics`, 21 §5.4) on the `api` role, without session or CSRF.
  `/obs/v1/e/<env_id>/<api>/…` names the environment in the path.

  Every request: the key and tenant (`Ket.Obs.Access.authenticate/1`: Bearer or Basic, `X-Scope-OrgID`, the
  Basic user, the path), the env's switch for the API, then the key's rate and concurrency limits around the
  handler (`KetWeb.Obs.Tempo`, `KetWeb.Obs.Jaeger`, `KetWeb.Obs.Loki`, `KetWeb.Obs.Elastic`,
  `KetWeb.Obs.Prometheus`, `KetWeb.Obs.Metrics`), which makes one Op call (`obs.traceql`, `obs.logql`,
  `obs.es_search`, `obs.promql`, `product_metrics.values`) per query. Errors use the emulated API's shape (Tempo,
  Loki and the scrape plain text; Jaeger `{"data": null, "errors": [{code, msg}]}`; Elasticsearch `{"error":
  {type, reason}, "status"}`; Prometheus `{"status": "error", "errorType", "error"}`) with the `ket-request-id`
  header `KetWeb.RequestId` set.
  """

  import Plug.Conn

  alias Ket.Error
  alias Ket.Obs.{Access, Settings}
  alias KetWeb.Obs.{Elastic, Jaeger, Loki, Metrics, Prometheus, Tempo}
  alias KetWeb.Plugs.ClientIP

  @apis %{
    "tempo" => {"tempo", Tempo},
    "jaeger" => {"jaeger", Jaeger},
    "loki" => {"loki", Loki},
    "es" => {"elasticsearch", Elastic},
    "prometheus" => {"prometheus", Prometheus},
    "metrics" => {"metrics", Metrics}
  }

  @spec call(Plug.Conn.t()) :: Plug.Conn.t()
  def call(%{path_info: ["obs", "v1", "e", env_id, api | rest]} = conn),
    do: api(conn, env_id, api, rest)

  def call(%{path_info: ["obs", "v1", api | rest]} = conn), do: api(conn, nil, api, rest)
  def call(conn), do: text_error(conn, Error.new(:not_found, "no such route"))

  defp api(conn, path_env, name, rest) do
    case Map.fetch(@apis, name) do
      {:ok, {key, mod}} -> serve(fetch_query_params(conn), path_env, key, mod, rest)
      :error -> text_error(conn, Error.new(:not_found, "no such API"))
    end
  end

  defp serve(conn, path_env, key, mod, rest) do
    result =
      with {:ok, actor, env} <- Access.authenticate(request(conn, path_env)),
           settings = Settings.of(env),
           :ok <- Access.enabled(settings, key) do
        ctx = %{
          actor: %{actor | request_id: KetWeb.RequestId.id(conn)},
          env: env,
          settings: settings
        }

        Access.limited(actor, settings, fn -> mod.handle(conn, conn.method, rest, ctx) end)
      end

    case result do
      %Plug.Conn{} = conn -> conn
      {:error, %Error{} = e} -> mod.error(conn, e)
    end
  end

  defp request(conn, path_env) do
    {token, user} = credentials(conn)

    %{
      token: token,
      user: user,
      tenant: conn |> get_req_header("x-scope-orgid") |> List.first(),
      path_env: path_env,
      ip: ClientIP.ip(conn)
    }
  end

  defp credentials(conn) do
    with [h | _] <- get_req_header(conn, "authorization"),
         [scheme, value] <- String.split(h, " ", parts: 2) do
      case String.downcase(scheme) do
        "bearer" -> {String.trim(value), nil}
        "basic" -> basic(String.trim(value))
        _ -> {nil, nil}
      end
    else
      _ -> {nil, nil}
    end
  end

  # Grafana and Prometheus send the key as the Basic password; the user name may name the env
  defp basic(value) do
    with {:ok, decoded} <- Base.decode64(value),
         [user, pass] <- String.split(decoded, ":", parts: 2),
         true <- pass != "" do
      {pass, user}
    else
      _ -> {nil, nil}
    end
  end

  @doc """
  Runs Op `obs.traceql` for the request's env with `input` (string keys). `config :ket, Ket.Obs, query_opts:`
  (tests: the fixture database's `conn` and `database`) goes to the Op.
  """
  @spec traceql(Plug.Conn.t(), map(), map()) :: {:ok, map()} | {:error, Error.t()}
  def traceql(conn, ctx, input), do: op(conn, ctx, "obs.traceql", input)

  @doc "Runs Op `obs.promql` for the request's env with `input`, as `traceql/3`."
  @spec promql(Plug.Conn.t(), map(), map()) :: {:ok, map()} | {:error, Error.t()}
  def promql(conn, ctx, input), do: op(conn, ctx, "obs.promql", input)

  @doc "Runs Op `name` for the request's env with `input` (string keys), as `traceql/3`."
  @spec op(Plug.Conn.t(), map(), String.t(), map()) :: {:ok, map()} | {:error, Error.t()}
  def op(conn, ctx, name, input) do
    Ket.Ops.run(
      name,
      ctx.actor,
      Map.put(input, "env_id", ctx.env.id),
      [
        ip: ClientIP.ip(conn),
        user_agent: conn |> get_req_header("user-agent") |> List.first()
      ] ++ Keyword.get(Application.get_env(:ket, Ket.Obs, []), :query_opts, [])
    )
  end

  @doc "A Tempo/Loki-style plain-text error with its status (and `Retry-After` on 429)."
  @spec text_error(Plug.Conn.t(), Error.t()) :: Plug.Conn.t()
  def text_error(conn, %Error{} = e) do
    conn
    |> retry_after(e)
    |> put_resp_content_type("text/plain")
    |> send_resp(e.status, e.message)
  end

  @doc "Sets `Retry-After` from a rate-limited error."
  @spec retry_after(Plug.Conn.t(), Error.t()) :: Plug.Conn.t()
  def retry_after(conn, %Error{details: %{retry_after: s}}),
    do: put_resp_header(conn, "retry-after", to_string(s))

  def retry_after(conn, _e), do: conn

  @doc "A JSON answer."
  @spec json(Plug.Conn.t(), integer(), term()) :: Plug.Conn.t()
  def json(conn, status, body) do
    conn
    |> put_resp_content_type("application/json")
    |> put_resp_header("cache-control", "no-store")
    |> send_resp(status, Jason.encode_to_iodata!(body))
  end

  @doc """
  A time parameter as a DateTime: unix seconds (also fractional), milliseconds, microseconds or nanoseconds by
  magnitude, or RFC 3339. nil when absent; `:error` when malformed.
  """
  @spec time(String.t() | nil) :: DateTime.t() | nil | :error
  def time(nil), do: nil
  def time(""), do: nil

  def time(s) do
    case Integer.parse(s) do
      {n, ""} ->
        from_number(n)

      {_n, "." <> _} ->
        s |> Float.parse() |> elem(0) |> Kernel.*(1000) |> round() |> unix(:millisecond)

      _ ->
        iso(s)
    end
  end

  defp from_number(n) when n >= 100_000_000_000_000_000, do: unix(n, :nanosecond)
  defp from_number(n) when n >= 100_000_000_000_000, do: unix(n, :microsecond)
  defp from_number(n) when n >= 100_000_000_000, do: unix(n, :millisecond)
  defp from_number(n), do: unix(n, :second)

  defp unix(n, unit) do
    case DateTime.from_unix(n, unit) do
      {:ok, at} -> DateTime.truncate(at, :millisecond)
      _ -> :error
    end
  end

  defp iso(s) do
    case DateTime.from_iso8601(s) do
      {:ok, at, _} -> at
      _ -> :error
    end
  end

  @doc "An integer parameter within `lo..hi` (nil when absent, `:error` when malformed or out of range)."
  @spec int(String.t() | nil, integer(), integer()) :: integer() | nil | :error
  def int(nil, _lo, _hi), do: nil
  def int("", _lo, _hi), do: nil

  def int(s, lo, hi) do
    case Integer.parse(s) do
      {n, ""} when n >= lo and n <= hi -> n
      _ -> :error
    end
  end

  @doc "`start`/`end` as an Op's ISO strings (absent ones left out), `invalid_input` when malformed."
  @spec window(String.t() | nil, String.t() | nil) :: {:ok, map()} | {:error, Error.t()}
  def window(start, stop) do
    case {time(start), time(stop)} do
      {:error, _} ->
        {:error, Error.new(:invalid_input, "invalid start")}

      {_, :error} ->
        {:error, Error.new(:invalid_input, "invalid end")}

      {a, b} ->
        {:ok,
         for(
           {k, %DateTime{} = t} <- [{"start", a}, {"end", b}],
           into: %{},
           do: {k, DateTime.to_iso8601(t)}
         )}
    end
  end

  @doc "An Op span's `start_ns` (a decimal string) as an integer."
  @spec span_ns(map()) :: map()
  def span_ns(%{start_ns: s} = span) when is_binary(s),
    do: %{span | start_ns: String.to_integer(s)}

  def span_ns(span), do: span
end
