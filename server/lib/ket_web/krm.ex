defmodule KetWeb.Krm do
  @moduledoc """
  The KRM agent API (26 §9.3), routed by `KetWeb.PathDispatch` on the `api` role: no session, no CSRF, a Bearer
  `ket_krm_` token (`Ket.Krm.authenticate/2` with the client IP against the token's `ip_allow`).

  | Route | Op | Token |
  |---|---|---|
  | `POST /krm/v1/hello` | `krm.hello` | a monitor token or an enrollment key |
  | `GET /krm/v1/config?have=<krv>&wait=55` | `krm.config_poll` (`304` when unchanged) | scope `config` |
  | `POST /krm/v1/config/ack` | `krm.config_ack` | scope `config` |
  | `POST /krm/v1/status` | `krm.status_report` | a monitor token |
  | `POST /krm/v1/ingest` | `krm.ingest` | scope `ingest` |
  | `GET /krm/v1/download/<os>/<arch>` and `…/sha256` | none (`Ket.Krm.Downloads`) | none, or any with `public_downloads` off |

  Bodies are JSON (≤ 512 KiB); fields an Op does not know are dropped, so a newer agent keeps working. An ingest
  body is a `krm.v1` Batch (protobuf or JSON, zstd or gzip, ≤ 8 MiB), decoded here by `Ket.Krm.Ingest.decode/3`.
  The self-monitor's local socket serves the same routes but the download without a token (`call_local/3`,
  `KetWeb.Krm.Local`, #553). A download is limited per client address (`KET_KRM_DOWNLOADS_PER_HOUR`); its token may
  also be the password of HTTP Basic, the only scheme FreeBSD's `fetch` speaks.
  """
  import Plug.Conn

  alias Ket.Error
  alias Ket.Ingest.{Inflight, RateLimit}
  alias Ket.Krm.{Downloads, Ingest}
  alias KetWeb.{EventsTail, Problem, RequestId}
  alias KetWeb.Plugs.ClientIP

  @max_body 524_288
  @max_batch 8 * 1024 * 1024

  @spec call(Plug.Conn.t(), [String.t()]) :: Plug.Conn.t()
  def call(%{method: m} = conn, ["download", os, arch | rest])
      when m in ["GET", "HEAD"] and rest in [[], ["sha256"]],
      do: download(conn, os, arch, rest)

  def call(conn, path) do
    ip = ClientIP.ip(conn)
    dispatch(conn, path, ip, fn conn -> Ket.Krm.authenticate(EventsTail.bearer(conn), ip) end)
  end

  @doc """
  The same routes on the self-monitor's local socket (`KetWeb.Krm.Local`, 26 §10.1): no token; every request acts
  as `auth`, this node's self-monitor (`Ket.Krm.Local.auth/1`).
  """
  @spec call_local(Plug.Conn.t(), [String.t()], map()) :: Plug.Conn.t()
  def call_local(conn, path, auth), do: dispatch(conn, path, nil, fn _conn -> {:ok, auth} end)

  # sobelow_skip ["Traversal.SendFile"]
  # Downloads.get/2 only answers with the file of a known platform
  defp download(conn, os, arch, rest) do
    {conn, _rid} = RequestId.put(conn)
    ip = ClientIP.ip(conn)

    with :ok <- download_rate(ip, rest),
         :ok <- download_key(conn, ip),
         {:ok, d} <- Downloads.get(os, arch) do
      conn =
        conn
        |> put_resp_header("cache-control", "no-cache")
        |> put_resp_header("x-checksum-sha256", d.sha256)

      if rest == [] do
        name = "krm" <> Path.extname(d.path)

        conn
        |> put_resp_header("content-type", "application/octet-stream")
        |> put_resp_header("content-disposition", ~s(attachment; filename="#{name}"))
        |> send_file(200, d.path)
      else
        conn |> put_resp_content_type("text/plain") |> send_resp(200, d.sha256 <> "\n")
      end
    else
      {:error, %Error{code: :unauthenticated} = e} ->
        conn |> put_resp_header("www-authenticate", ~s(Basic realm="ket")) |> Problem.send(e)

      {:error, e} ->
        Problem.send(conn, e)
    end
  end

  defp download_rate(ip, rest) do
    per_hour = Application.get_env(:ket, :boot, [])[:krm_downloads_per_hour] || 60
    key = {:krm_download, rest, RateLimit.ip_bucket(ip)}

    with {:error, s} <- RateLimit.check_local(key, per_hour / 3600, per_hour) do
      {:error,
       Error.new(
         :rate_limited,
         "more than #{per_hour} KRM downloads an hour from this address: try again in #{s} s, or raise " <>
           "KET_KRM_DOWNLOADS_PER_HOUR and restart Ket",
         %{retry_after: s}
       )}
    end
  end

  defp download_key(conn, ip) do
    with false <- Downloads.public?(),
         {:error, _} <- Ket.Krm.authenticate(EventsTail.bearer(conn) || basic(conn), ip) do
      {:error,
       Error.new(
         :unauthenticated,
         "KRM downloads need a key on this Ket: send a monitor token or an enrollment key (ket_krm_…) as " <>
           "`Authorization: Bearer`, or switch on public downloads (Nodes in the instance settings, or " <>
           "krm_instance_settings.update with public_downloads: true)"
       )}
    else
      _ -> :ok
    end
  end

  defp basic(conn) do
    case Plug.BasicAuth.parse_basic_auth(conn) do
      {_user, password} -> password
      :error -> nil
    end
  end

  defp dispatch(conn, path, ip, authenticate) do
    case route(conn.method, path) do
      {op, scope} -> serve(conn, op, scope, ip, authenticate)
      nil -> Problem.send(conn, Error.new(:not_found, "no such KRM route"))
    end
  end

  defp route("POST", ["hello"]), do: {"krm.hello", nil}
  defp route("GET", ["config"]), do: {"krm.config_poll", "config"}
  defp route("POST", ["config", "ack"]), do: {"krm.config_ack", "config"}
  defp route("POST", ["status"]), do: {"krm.status_report", nil}
  defp route("POST", ["ingest"]), do: {"krm.ingest", "ingest"}
  defp route(_method, _path), do: nil

  defp serve(conn, name, scope, ip, authenticate) do
    {conn, rid} = RequestId.put(conn)

    with {:ok, auth} <- authenticate.(conn),
         :ok <- scope_ok(auth, name, scope),
         {:ok, params, conn, extra} <- body(conn, name, auth),
         {:ok, op} <- found(Ket.Ops.fetch(name)),
         params = known(op, params),
         {:ok, out} <-
           Ket.Ops.run(
             name,
             %{auth.actor | request_id: rid},
             Map.put(params, "env_id", auth.env_id),
             [krm: auth, ip: ip, user_agent: agent(conn)] ++ extra
           ) do
      answer(conn, out)
    else
      {:error, %Error{code: :unauthenticated} = e} ->
        conn |> put_resp_header("www-authenticate", "Bearer") |> Problem.send(e)

      {:error, %Error{} = e} ->
        Problem.send(conn, e)
    end
  end

  defp agent(conn) do
    List.first(get_req_header(conn, "krm-agent")) ||
      List.first(get_req_header(conn, "user-agent"))
  end

  defp found({:ok, op}), do: {:ok, op}
  defp found(:error), do: {:error, Error.new(:not_found, "no such KRM route")}

  # an enrollment key may only say hello; config routes need the `config` scope
  defp scope_ok(%{enroll: e}, "krm.hello", _scope) when is_map(e), do: :ok

  defp scope_ok(%{enroll: e}, _name, _scope) when is_map(e),
    do: forbidden("an enrollment key may only say hello")

  defp scope_ok(_auth, _name, nil), do: :ok

  defp scope_ok(auth, _name, scope) do
    if Ket.Krm.scope?(auth, scope),
      do: :ok,
      else: forbidden("this token lacks the #{scope} scope")
  end

  defp forbidden(msg), do: {:error, Error.new(:forbidden, msg)}

  # an ingest body is a batch, decoded before the Op (which takes it in `opts[:batch]`); the monitor and its rate are
  # checked first and the read + decode hold an edge in-flight slot, so a flood is refused before any decode work
  defp body(conn, "krm.ingest", auth) do
    with {:ok, m} <- Ket.Krm.agent_monitor(auth),
         :ok <- Ingest.rate(m),
         {:ok, params, conn, [batch: batch]} <- Inflight.run(fn -> read_batch(conn) end) do
      {:ok, params, conn, [batch: Map.put(batch, :rated, true)]}
    else
      :full -> {:error, Error.new(:unavailable, "too many requests in flight", %{retry_after: 1})}
      e -> e
    end
  end

  defp body(conn, _name, _auth) do
    with {:ok, params, conn} <- params(conn), do: {:ok, params, conn, []}
  end

  defp read_batch(conn) do
    case read_body(conn, length: @max_batch, read_length: 1_048_576, read_timeout: 15_000) do
      {:ok, raw, conn} ->
        with {:ok, batch} <-
               Ingest.decode(raw, header(conn, "content-type"), encoding(conn)),
             do: {:ok, %{}, conn, [batch: batch]}

      {:more, _, _conn} ->
        {:error, Error.new(:payload_too_large, "the body is over 8 MiB")}

      {:error, _} ->
        {:error, Error.new(:invalid_input, "the body could not be read")}
    end
  end

  defp header(conn, name), do: conn |> get_req_header(name) |> List.first()

  defp encoding(conn) do
    case header(conn, "content-encoding") do
      nil -> nil
      e -> e |> String.trim() |> String.downcase()
    end
  end

  defp params(%{method: "GET"} = conn) do
    conn = fetch_query_params(conn)
    q = conn.query_params

    with {:ok, wait} <- int(q["wait"]) do
      {:ok, %{"have" => q["have"], "wait" => wait} |> Map.reject(fn {_, v} -> is_nil(v) end),
       conn}
    end
  end

  defp params(conn) do
    case read_body(conn, length: @max_body, read_length: 65_536, read_timeout: 15_000) do
      {:ok, "", conn} ->
        {:ok, %{}, conn}

      {:ok, raw, conn} ->
        case Jason.decode(raw) do
          {:ok, %{} = body} -> {:ok, body, conn}
          _ -> {:error, Error.new(:invalid_input, "the body must be a JSON object")}
        end

      {:more, _, _conn} ->
        {:error, Error.new(:payload_too_large, "the body is over 512 KiB")}

      {:error, _} ->
        {:error, Error.new(:invalid_input, "the body could not be read")}
    end
  end

  defp int(nil), do: {:ok, nil}

  defp int(s) do
    case Integer.parse(s) do
      {n, ""} -> {:ok, n}
      _ -> {:error, Error.new(:invalid_input, "wait must be a number of seconds")}
    end
  end

  # forward compatibility: fields this Ket does not know are dropped instead of failing the cast
  defp known(op, params) do
    keys = op.input.schema().properties |> Map.keys() |> Enum.map(&to_string/1)
    Map.take(params, keys)
  end

  defp answer(conn, %{changed: false}),
    do: conn |> put_resp_header("cache-control", "no-store") |> send_resp(304, "")

  defp answer(conn, out) do
    conn
    |> put_resp_content_type("application/json")
    |> put_resp_header("cache-control", "no-store")
    |> send_resp(200, Jason.encode!(out))
  end
end
