defmodule KetWeb.Edge.Envelope do
  @moduledoc """
  Crash envelope routes (06 §2.2.1, §2.2.3) on the public listener, through the ingest admission path (02 §6.3):
  the key is checked before the body is read, the request holds an in-flight slot, and the whole body read has a
  deadline (60 s: envelopes are up to 25 MiB compressed, the event routes' 20 s would cut off slow mobile uploads).

  - `POST /i/v1/envelope` (Ket SDKs; Sentry SDKs through `tunnel`): `{"accepted": 0|1, "id", "duplicate",
    "warnings"}`.
  - `POST /i/v1/sentry/api/<n>/envelope/` and the legacy `.../store/` (a bare event body): the Sentry response
    `{"id": "<32 hex>"}`. The DSN is `http(s)://<ket_pk_…>@<edge host>/i/v1/sentry/<n>`; the key decides the env,
    so `<n>` is not checked.

  The key comes from `Authorization: Bearer`, `X-Sentry-Auth: Sentry sentry_key=…`, `?sentry_key=`, `?api_key=` or
  `?k=`, else from the envelope header's `dsn` (checked before any item is read). A 429 carries `Retry-After` and
  `X-Sentry-Rate-Limits: <secs>::project` (all categories), which Sentry SDKs honour; CORS exposes both.
  """
  import Plug.Conn

  alias Ket.Crashes.Ingest, as: Crashes
  alias Ket.Error
  alias Ket.Ingest
  alias Ket.Ingest.Inflight
  alias KetWeb.Plugs.ClientIP

  @max_body 25 * 1024 * 1024
  @read_opts [length: 1_048_576, read_length: 262_144, read_timeout: 5_000]
  @deadline_ms 60_000

  @spec call(Plug.Conn.t(), :ket | :sentry | :store) :: Plug.Conn.t()
  def call(conn, kind) do
    conn = fetch_query_params(conn)

    ip = ClientIP.ip(conn)

    with {:ok, auth} <- Ingest.early_auth(token(conn), :envelope, ip),
         :ok <- length_ok(conn),
         %Plug.Conn{} = conn <- Inflight.run(fn -> run(conn, kind, auth) end) do
      conn
    else
      :full ->
        close(conn, Error.new(:unavailable, "too many requests in flight", %{retry_after: 1}))

      {:error, %Error{} = e} ->
        close(conn, e)
    end
  end

  defp length_ok(conn) do
    case Integer.parse(header(conn, "content-length") || "0") do
      {n, _} when n > @max_body ->
        {:error, Error.new(:payload_too_large, "the envelope is too large")}

      _ ->
        :ok
    end
  end

  defp run(conn, kind, auth) do
    ip = ClientIP.ip(conn)

    req = %{
      kind: kind,
      auth: auth,
      ip: ip,
      encoding: conn |> header("content-encoding") |> downcase(),
      user_token: header(conn, "ket-user-token"),
      region: ClientIP.region(conn),
      user_agent: header(conn, "user-agent"),
      gpc: header(conn, "sec-gpc") == "1"
    }

    case Inflight.deadline(@deadline_ms, fn -> Crashes.read(req, &read/1, conn) end) do
      {{:ok, received}, conn} ->
        # the parser stopped early (framing lost, item cap): the unread rest of the body ends the connection
        conn = if received.drained?, do: conn, else: put_resp_header(conn, "connection", "close")

        case accept(received) do
          {:ok, response} -> json(conn, 200, body(kind, response))
          {:error, e} -> problem(conn, e)
        end

      {{:error, e}, conn} ->
        close(conn, e)
    end
  end

  defp accept(received),
    do: Ket.Trace.span("crashes.accept", fn -> Crashes.accept(received) |> trace_crash() end)

  # 13 §15.5 `crash`: the occurrence this envelope stored
  defp trace_crash({:ok, %{id: id}} = ok) when is_binary(id) do
    Ket.Trace.link("crash", id)
    ok
  end

  defp trace_crash(other), do: other

  defp read(conn) do
    case read_body(conn, @read_opts) do
      {:ok, chunk, conn} -> {:done, chunk, conn}
      {:more, chunk, conn} -> {:more, chunk, conn}
      {:error, _} -> {:error, Error.new(:request_timeout, "the request body timed out"), conn}
    end
  end

  defp body(:ket, %{warnings: w} = r) when w == %{}, do: Map.delete(r, :warnings)
  defp body(:ket, r), do: r

  defp body(_sentry, %{id: nil}), do: %{}
  defp body(_sentry, %{id: id}), do: %{id: String.replace(id, "-", "")}

  defp close(conn, e), do: conn |> put_resp_header("connection", "close") |> problem(e)

  defp problem(conn, %Error{code: :rate_limited, details: %{retry_after: secs}} = e) do
    conn |> put_resp_header("x-sentry-rate-limits", "#{secs}::project") |> KetWeb.Problem.send(e)
  end

  defp problem(conn, e), do: KetWeb.Problem.send(conn, e)

  defp token(conn) do
    case header(conn, "authorization") do
      "Bearer " <> t ->
        t

      _ ->
        q = conn.query_params

        sentry_key(header(conn, "x-sentry-auth")) || q["sentry_key"] || q["api_key"] || q["k"]
    end
  end

  # `Sentry sentry_version=7, sentry_client=…, sentry_key=<key>[, sentry_secret=…]`
  defp sentry_key("Sentry " <> params) do
    params
    |> String.split(",")
    |> Enum.find_value(fn p ->
      case String.split(String.trim(p), "=", parts: 2) do
        ["sentry_key", key] -> key
        _ -> nil
      end
    end)
  end

  defp sentry_key(_), do: nil

  defp downcase(nil), do: nil
  defp downcase(s), do: String.downcase(s)

  defp header(conn, name), do: conn |> get_req_header(name) |> List.first()

  defp json(conn, status, body),
    do:
      conn |> put_resp_content_type("application/json") |> send_resp(status, Jason.encode!(body))
end
