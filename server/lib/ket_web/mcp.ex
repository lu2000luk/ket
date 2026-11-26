defmodule KetWeb.MCP do
  @moduledoc """
  The MCP endpoint (07 §4.3): Streamable HTTP on `POST /mcp` of the public listener (`api` role, routed by
  `KetWeb.PathDispatch`, outside the browser pipeline: Bearer only, no cookie, no CSRF). `GET` and every other
  method answer `405` with `Allow: POST` (2026-07-28 has no GET stream; a 2025 client accepts the 405).

  Per request:

  0. A present `Origin` must name this host or one of `config :ket, KetWeb.MCP, origins: [...]` (else `403`).
  1. `x-request-id` in/out; query `toolsets` (`core` default, `all`, or a comma list), `read_only=1`,
     `profile=docs` (the docs MCP, OD-71; forced on a node with `KET_MCP_PROFILE=docs-only`).
  2. `authorization: Bearer ket_pat_… | ket_sat_… | ket_mcp_…` (`Ket.Keys.authenticate/3` on the `mcp` surface):
     the key's `surfaces` must contain `mcp` and its scopes/grants `mcp:connect` (`Ket.MCP.connect?/1`); app keys
     (`sk`, `pk`) and agent tokens are refused. Missing or unusable: `401` with `WWW-Authenticate: Bearer
     resource_metadata=…, scope="mcp:connect analytics:read …"` (the minimal read set); without `mcp:connect`: `403 insufficient_scope`. The docs profile
     takes no token when `KET_MCP_PUBLIC_DOCS=true` (10 req/s per IP).
  3. Rate limit per token (07 §4.12, `config :ket, KetWeb.MCP, rate: {per_second, burst}`, default 20/s burst 60):
     `429` with `retry-after` and a JSON-RPC error.
  4. Body: one JSON-RPC message, at most 1 MB (`-32700` parse error, `-32600` for a batch or a non-request: 400).
  5. `Ket.MCP.negotiate/2` and `Ket.MCP.check_headers/3` (`-32022`, `-32020`: 400); in compat mode an
     `Mcp-Session-Id` that is not ours answers 404 (`initialize` issues one, `Ket.MCP.Session`).
  6. `Ket.MCP.handle/2`: `200 application/json` with the response, `202` for a notification, `403` with an
     `insufficient_scope` challenge when a tool needs a scope the token lacks.
  """
  import Plug.Conn

  alias Ket.{Ingest, Keys, MCP}
  alias Ket.MCP.Session
  alias Ket.OAuth.Scopes
  alias KetWeb.{EventsTail, RequestId}

  @max_body 1_048_576
  @default_rate {20, 60}
  @public_rate {10, 20}

  @doc false
  def call(%{method: "POST"} = conn) do
    {conn, rid} = RequestId.put(conn)
    conn = fetch_query_params(conn)
    ctx = options(conn.query_params)

    with :ok <- origin(conn),
         {:ok, actor, conn} <- authenticate(conn, ctx, rid),
         {:ok, conn} <- limit(conn, actor),
         {:ok, msg, conn} <- read_json(conn),
         {:ok, era, version} <- negotiate(msg, conn),
         :ok <- headers(msg, era, conn),
         :ok <- session(msg, era, actor, conn) do
      ctx =
        Map.merge(ctx, %{
          actor: actor,
          era: era,
          version: version,
          ip: client_ip(conn),
          user_agent: header(conn, "user-agent"),
          base: base_url(conn)
        })

      :telemetry.execute([:ket, :mcp, :request], %{count: 1}, %{
        method: msg["method"],
        protocol_version: version
      })

      answer(conn, msg, actor, MCP.handle(msg, ctx))
    else
      {:http, conn, status, body} -> send_json(conn, status, body)
    end
  end

  def call(conn) do
    conn
    |> put_resp_header("allow", "POST")
    |> send_json(405, MCP.error_reply(nil, -32_600, "only POST: this server has no GET stream"))
  end

  # Streamable HTTP: a present `Origin` must be this host or listed in `config :ket, KetWeb.MCP, origins: [...]`
  defp origin(conn) do
    case header(conn, "origin") do
      nil ->
        :ok

      o ->
        allowed = Keyword.get(Application.get_env(:ket, __MODULE__, []), :origins, [])

        if URI.parse(o).host == conn.host or o in allowed,
          do: :ok,
          else: {:http, conn, 403, MCP.error_reply(nil, -32_600, "origin not allowed")}
    end
  end

  defp options(q) do
    node_docs? = Keyword.get(Application.get_env(:ket, :boot, []), :mcp_profile) == :docs_only

    %{
      toolsets: toolsets(q["toolsets"]),
      read_only: q["read_only"] in ["1", "true"],
      profile: if(node_docs? or q["profile"] == "docs", do: :docs, else: :full)
    }
  end

  defp toolsets(nil), do: ["core"]
  defp toolsets("all"), do: :all

  defp toolsets(list) when is_binary(list),
    do: list |> String.split(",", trim: true) |> Enum.map(&String.trim/1) |> Enum.take(50)

  defp toolsets(_), do: ["core"]

  # -- 2. auth ----------------------------------------------------------------------------------------------------

  defp authenticate(conn, ctx, rid) do
    case EventsTail.bearer(conn) do
      nil ->
        if ctx.profile == :docs and public_docs?(),
          do: {:ok, nil, conn},
          else: unauthorized(conn, "missing credentials: authorization: Bearer <token>")

      token ->
        bearer(conn, token, rid)
    end
  end

  defp bearer(conn, token, rid) do
    with {:ok, actor} <- Keys.authenticate(token, "mcp", client_ip(conn)),
         true <- actor.kind in [:member, :service_account, :mcp] do
      if MCP.connect?(actor),
        do: {:ok, %{actor | request_id: rid}, conn},
        else: {:http, challenge(conn, 403, "mcp:connect"), 403, insufficient("mcp:connect")}
    else
      _ -> unauthorized(conn, "invalid, expired or revoked token, or not one MCP accepts")
    end
  end

  defp public_docs?,
    do: Keyword.get(Application.get_env(:ket, :boot, []), :mcp_public_docs) == true

  # the scope a client should ask for first: the minimal read set (07 §4.10), write scopes come by step-up
  defp unauthorized(conn, message),
    do:
      {:http, challenge(conn, 401, Enum.join(Scopes.supported(), " ")), 401,
       MCP.error_reply(nil, -32_001, message)}

  defp insufficient(scope),
    do: MCP.error_reply(nil, -32_003, "insufficient_scope: needs #{scope}", %{"scope" => scope})

  # RFC 9728 / RFC 6750 challenge; `KetWeb.OAuth` serves the metadata document
  defp challenge(conn, status, scope) do
    meta = "#{base_url(conn)}/.well-known/oauth-protected-resource/mcp"

    value =
      if status == 403,
        do: ~s(Bearer error="insufficient_scope", scope="#{scope}", resource_metadata="#{meta}"),
        else: ~s(Bearer resource_metadata="#{meta}", scope="#{scope}")

    put_resp_header(conn, "www-authenticate", value)
  end

  defp base_url(conn), do: KetWeb.OAuth.base_url(conn)

  # -- 3. rate limit ----------------------------------------------------------------------------------------------

  defp limit(conn, actor) do
    {key, rate} =
      case actor do
        nil ->
          {{:mcp_ip, client_ip(conn)}, @public_rate}

        a ->
          {{:mcp, a.key_id || a.id},
           Keyword.get(Application.get_env(:ket, __MODULE__, []), :rate, @default_rate)}
      end

    case Ingest.RateLimit.check_api(key, 1, rate) do
      {:ok, _remaining, _reset} ->
        {:ok, conn}

      {:error, secs} ->
        :telemetry.execute([:ket, :mcp, :rate_limited], %{count: 1}, %{class: :request})
        conn = put_resp_header(conn, "retry-after", to_string(secs))

        {:http, conn, 429,
         MCP.error_reply(nil, -32_000, "rate_limited: retry in #{secs} s", %{
           "retry_after" => secs
         })}
    end
  end

  # -- 4/5. body, version, headers, session ----------------------------------------------------------------------

  defp read_json(conn) do
    case read_body(conn, length: @max_body, read_length: 262_144, read_timeout: 15_000) do
      {:ok, raw, conn} ->
        case Jason.decode(raw) do
          {:ok, %{"jsonrpc" => "2.0"} = msg} ->
            {:ok, msg, conn}

          {:ok, _other} ->
            {:http, conn, 400,
             MCP.error_reply(nil, -32_600, "one JSON-RPC 2.0 message per request")}

          {:error, _} ->
            {:http, conn, 400, MCP.error_reply(nil, -32_700, "parse error")}
        end

      {:more, _, conn} ->
        {:http, conn, 413, MCP.error_reply(nil, -32_600, "the request body is over 1 MB")}

      {:error, _} ->
        {:http, conn, 408, MCP.error_reply(nil, -32_600, "the request body timed out")}
    end
  end

  defp negotiate(msg, conn) do
    case MCP.negotiate(msg, header(conn, "mcp-protocol-version")) do
      {:ok, _era, _version} = ok -> ok
      {:error, reply} -> {:http, conn, 400, reply}
    end
  end

  defp headers(msg, era, conn) do
    hs = %{
      method: header(conn, "mcp-method"),
      name: header(conn, "mcp-name"),
      version: header(conn, "mcp-protocol-version")
    }

    case MCP.check_headers(msg, era, hs) do
      :ok -> :ok
      {:error, reply} -> {:http, conn, 400, reply}
    end
  end

  defp session(%{"method" => "initialize"}, _era, _actor, _conn), do: :ok

  defp session(msg, :legacy, actor, conn) do
    case header(conn, "mcp-session-id") do
      nil ->
        :ok

      id ->
        if Session.valid?(id, actor),
          do: :ok,
          else: {:http, conn, 404, MCP.error_reply(msg["id"], -32_001, "session not found")}
    end
  end

  defp session(_msg, :modern, _actor, _conn), do: :ok

  # -- 6. answer --------------------------------------------------------------------------------------------------

  defp answer(conn, _msg, _actor, :accepted), do: send_resp(conn, 202, "")

  defp answer(conn, %{"method" => "initialize"}, actor, {:reply, body}),
    do: conn |> put_resp_header("mcp-session-id", Session.issue(actor)) |> send_json(200, body)

  defp answer(conn, _msg, _actor, {:reply, body}), do: send_json(conn, 200, body)

  defp answer(conn, _msg, _actor, {:step_up, scope, body}),
    do: conn |> challenge(403, scope) |> send_json(403, body)

  # the body is Jason output of a JSON-RPC message
  # sobelow_skip ["XSS.ContentType", "XSS.SendResp"]
  defp send_json(conn, status, body),
    do:
      conn |> put_resp_content_type("application/json") |> send_resp(status, Jason.encode!(body))

  defp header(conn, name), do: conn |> get_req_header(name) |> List.first()

  defp client_ip(conn), do: Ingest.client_ip(conn.remote_ip, header(conn, "x-forwarded-for"))
end
