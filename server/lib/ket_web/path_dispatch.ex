defmodule KetWeb.PathDispatch do
  @moduledoc """
  The public listener's first plug (01 §2.3, OD-86): resolves the client address (`KetWeb.Plugs.ClientIP`, 12 §3.2),
  gives the request its `req_` id, response id headers and trace (`KetWeb.RequestId`, 13 §12), then routes by path
  prefix before any session, CSRF or parser plug; after the answer the trace is decided (13 §16).

  A handler that raises a server error (status ≥ 500 by `Plug.Exception`) before its response started gets a `500
  internal` problem with the request id headers instead of the listener's bare 500 (logged, the trace kept as an
  error); after the response started, and for client errors (a body read that timed out, a bad request), the
  exception goes on to Bandit as before.

  `/i/ /f/ /c/ /ofrep/ /otlp/ /logpush/` and the redirects `/r/<code>` and `/l/<slug>` go to `KetWeb.Edge.Router`; `/ai/` to `KetWeb.AI` (04 §2.1); everything else answers a 404
  `Ket.Error` until `KetWeb.Endpoint` exists, except presigned object downloads `GET /api/v1/objects/<token>`
  (`KetWeb.Objects`), the single-use ctx of an external script delivery `GET /api/v1/script-ctx/<token>` (`KetWeb.ScriptCtx`, 12 §5.3), presigned uploads `PUT /api/v1/uploads/<token>` (`KetWeb.Uploads`), uploaded entity icons
  `GET /api/v1/icons/<file>` (`KetWeb.Icons`), messaging provider callbacks `POST /api/v1/messaging/callbacks/<provider>/<chn_id>`
  (`KetWeb.MessagingCallbacks`), signed message click links `GET /l/v1/c/<token>` (`KetWeb.MessageLinks`, edge), the preference center and unsubscribe pages `/p/v1/prefs/<token>`, `/p/v1/u/<token>` (`KetWeb.Preferences`, edge), data request forms `/p/v1/dsr/…` (`KetWeb.DataRequests`, edge), signing pages `/p/v1/sign/…` and the check of a signed file `/p/v1/legal/verify` (`KetWeb.LegalPages`, edge), dashboard sign-in and bootstrap `/api/v1/instance`, `/api/v1/session*`, `/api/v1/me*`
  (`KetWeb.Session`), the MCP server `/mcp` (`KetWeb.MCP`, 07 §4.3), the KRM agent API `/krm/v1/*` (`KetWeb.Krm`, 26 §9.3), its OAuth server `/oauth/{authorize,token,register,revoke}`, the Sign in with Railway callback `/oauth/railway/callback` (`KetWeb.RailwayOAuth`, 27 §16)
  and `/.well-known/*` (`KetWeb.OAuth`, 07 §4.10), the shadcn registry items `/r/<name>.json` (static files of the release, e.g. the consent
  banner, 06 §5.3.5), the bundled Doris UDAF jar `GET /_ket/doris/ket-udf.jar` (11 §7.6), the proxy debug answer `GET /_ket/whoami` (`KetWeb.Whoami`, 12 §3.4), the Tempo and Jaeger query APIs `/obs/v1/` (`KetWeb.Obs`, 21 §5.3), the rest of `/api/v1` (`KetWeb.OpsRouter`: every Op, the live tail stream, batch, the OpenAPI
  document), the docs `/docs`, `/docs/*`, `/llms.txt` and `/llms-full.txt` (`KetWeb.Docs`, 30 §13.2) and git smart HTTP `/<org>/<project>.git/...` (`KetWeb.Git`, 03 §21.5). A prefix whose role does not run on this node (`edge` for the
  edge prefixes, `ai` for `/ai/`, `api` for the rest) answers `misdirected_request` (421, a load balancer
  misconfiguration). Plug opts: `roles:` (default: all three).
  """
  @behaviour Plug

  require Logger

  alias Ket.Error

  alias KetWeb.{
    DataRequests,
    Docs,
    Edge.Router,
    Git,
    Icons,
    LegalPages,
    MaintenanceGate,
    MCP,
    MessageLinks,
    MessagingCallbacks,
    OAuth,
    Objects,
    OpsRouter,
    Plugs.ClientIP,
    Preferences,
    Problem,
    RailwayOAuth,
    RequestId,
    ScriptCtx,
    Session,
    UiPreview,
    Uploads,
    Whoami
  }

  @edge ~w(i f c u ofrep otlp logpush)
  # priv/static/r, built by packages/ui (`pnpm --filter @ket/ui registry`)
  @registry ~w(consent-banner.json)
  @roles ~w(edge api ai)a

  @doc """
  Bandit child spec for the public listener (02 §6.2). `opts`: `port`, `ip` (default `:any`), `roles`, and the `config :ket, :boot` limits
  `http_acceptors` / `http_max_connections` (defaults 256 / 16,384).
  """
  def child_spec(opts) do
    Supervisor.child_spec(
      {Bandit,
       plug: {__MODULE__, roles: opts[:roles]},
       port: opts[:port],
       ip: opts[:ip] || :any,
       thousand_island_options: [
         num_acceptors: opts[:acceptors] || 256,
         num_connections: opts[:max_connections] || 16_384,
         # an idle socket (keep-alive or a stalled request line/header) is closed after 60 s of silence; this is per
         # receive, the edge router bounds a whole request body itself
         read_timeout: 60_000,
         # slow-client guard (04 §3.3 `ai_client_stall_ms`): a send blocked 60 s closes the socket, so a stream
         # write fails instead of holding its upstream forever
         transport_options: [send_timeout: 60_000, send_timeout_close: true]
       ],
       http_1_options: [
         max_request_line_length: 4096,
         max_header_length: 8192,
         max_header_count: 50
       ],
       http_options: [compress: false]},
      id: __MODULE__
    )
  end

  @impl true
  def init(opts), do: Keyword.get(opts, :roles) || @roles

  # the client address, scheme and CDN geo of every path (12 §3.2), then the request id and trace, then maintenance
  # mode (13 §8.6, `KetWeb.MaintenanceGate`: free while nothing is in maintenance), before any routing
  @impl true
  def call(conn, roles) do
    conn = conn |> ClientIP.call([]) |> RequestId.start()

    conn =
      try do
        gate(conn, roles)
      catch
        kind, reason -> crashed(conn, kind, reason, __STACKTRACE__)
      end

    RequestId.finish(conn)
  end

  # on Railway the healthcheck reaches only the service port (27 §4): status only, the admin port keeps the details
  defp gate(%{method: "GET", path_info: ["_health", check]} = conn, roles)
       when check in ["live", "ready"] do
    if Ket.Railway.public_health?(), do: health(conn, check), else: route(conn, roles)
  end

  defp gate(conn, roles) do
    case MaintenanceGate.check(conn) do
      {:ok, conn} -> route(conn, roles)
      {:error, e} -> Problem.send(conn, e)
    end
  end

  defp health(conn, "live") do
    if Ket.Roles.failed() == [],
      do: health_reply(conn, 200, "live"),
      else: health_reply(conn, 503, "failed")
  end

  defp health(conn, "ready") do
    {ready?, _checks, _details} = Ket.Health.report(Ket.Health.checks())
    if ready?, do: health_reply(conn, 200, "ready"), else: health_reply(conn, 503, "unavailable")
  end

  defp health_reply(conn, status, text) do
    conn
    |> Plug.Conn.put_resp_content_type("application/json")
    |> Plug.Conn.send_resp(status, Jason.encode!(%{status: text}))
  end

  defp crashed(conn, kind, reason, stack) do
    status = if kind == :error, do: Plug.Exception.status(unwrap(reason))

    if kind == :error and status >= 500 and not RequestId.response_started?() do
      Logger.error(
        "request #{RequestId.id(conn)} crashed: " <>
          Exception.format(kind, unwrap(reason), unwrap_stack(reason, stack))
      )

      Ket.Trace.error(Exception.format_banner(kind, unwrap(reason)))
      Problem.send(conn, Error.new(:internal, "internal error"))
    else
      # the trace still ends with this request (Bandit reuses the process), as the error it is
      RequestId.finish(%{conn | status: status || conn.status})
      :erlang.raise(kind, reason, stack)
    end
  end

  defp unwrap(%Plug.Conn.WrapperError{reason: r}), do: r
  defp unwrap(r), do: r

  defp unwrap_stack(%Plug.Conn.WrapperError{stack: s}, _), do: s
  defp unwrap_stack(_, s), do: s

  # the proxy/CDN debug answer (12 §3.4): any member session or API key, on whichever role serves the API
  defp route(%{method: "GET", path_info: ["_ket", "whoami"]} = conn, roles),
    do: serve(conn, roles, :api, fn -> Whoami.call(conn) end)

  # signed click links of sent messages (05 §11.3 step 10): no session, the token is the authority
  defp route(%{path_info: ["l", "v1", "c", token]} = conn, roles),
    do: serve(conn, roles, :edge, fn -> MessageLinks.call(conn, token) end)

  # data request forms (14 §16): no session; link tokens and the form's own checks are the authority
  defp route(%{path_info: ["p", "v1", "dsr" | rest]} = conn, roles),
    do: serve(conn, roles, :edge, fn -> DataRequests.call(conn, rest) end)

  # signing pages and the check of a signed file (22 §14): the signer's link token and codes are the authority
  defp route(%{path_info: ["p", "v1", "sign" | rest]} = conn, roles),
    do: serve(conn, roles, :edge, fn -> LegalPages.call(conn, ["sign" | rest]) end)

  defp route(%{path_info: ["p", "v1", "legal", "verify" | rest]} = conn, roles),
    do: serve(conn, roles, :edge, fn -> LegalPages.call(conn, ["legal", "verify" | rest]) end)

  # published legal documents and the links of notice mails (22 §13): public, or a signed link token
  defp route(%{path_info: ["p", "v1", "legal" | rest]} = conn, roles),
    do: serve(conn, roles, :edge, fn -> KetWeb.Legal.call(conn, rest) end)

  # the preference center and unsubscribe pages (05 §11.8): no session, the signed user token is the authority
  defp route(%{path_info: ["p", "v1", kind, token]} = conn, roles) when kind in ["prefs", "u"],
    do: serve(conn, roles, :edge, fn -> Preferences.call(conn, kind, token) end)

  defp route(%{path_info: [prefix | _]} = conn, roles) when prefix in @edge,
    do: serve(conn, roles, :edge, fn -> Router.call(conn, Router.init([])) end)

  defp route(%{path_info: ["api", "v1", "objects", token]} = conn, roles),
    do: serve(conn, roles, :api, fn -> Objects.call(conn, token) end)

  defp route(%{path_info: ["api", "v1", "uploads", token]} = conn, roles),
    do: serve(conn, roles, :api, fn -> Uploads.call(conn, token) end)

  # the whole ctx of a cut external script delivery (12 §5.3): the single-use token is the authority
  defp route(%{path_info: ["api", "v1", "script-ctx", token]} = conn, roles),
    do: serve(conn, roles, :api, fn -> ScriptCtx.call(conn, token) end)

  # uploaded entity icons (`KetWeb.Icons`): content-addressed, no session
  defp route(%{path_info: ["api", "v1", "icons", file]} = conn, roles),
    do: serve(conn, roles, :api, fn -> Icons.call(conn, file) end)

  # compiled UI Kit files for a dashboard preview (`KetWeb.UiPreview`): the signed path token is the authority
  defp route(%{path_info: ["api", "v1", "ui-preview", token, file]} = conn, roles),
    do: serve(conn, roles, :api, fn -> UiPreview.call(conn, token, file) end)

  # the KRM agent API (26 §9.3): a ket_krm_ token, no session
  defp route(%{path_info: ["krm", "v1" | rest]} = conn, roles),
    do: serve(conn, roles, :api, fn -> KetWeb.Krm.call(conn, rest) end)

  # the MCP server (07 §4.3): Bearer only, outside the browser pipeline
  defp route(%{path_info: ["obs", "v1" | _]} = conn, roles),
    do: serve(conn, roles, :api, fn -> KetWeb.Obs.call(conn) end)

  defp route(%{path_info: ["mcp"]} = conn, roles),
    do: serve(conn, roles, :api, fn -> MCP.call(conn) end)

  # the OAuth 2.1 authorization server and its metadata (07 §4.10); other `/oauth/*` paths are dashboard routes
  defp route(%{path_info: [".well-known" | _]} = conn, roles),
    do: serve(conn, roles, :api, fn -> OAuth.call(conn) end)

  defp route(%{path_info: ["oauth", seg | _]} = conn, roles)
       when seg in ["authorize", "token", "register", "revoke"],
       do: serve(conn, roles, :api, fn -> OAuth.call(conn) end)

  # the OIDC SSO callback (08 §9.3): the IdP redirects the browser here
  defp route(%{path_info: ["oauth", "oidc", "callback"]} = conn, roles),
    do: serve(conn, roles, :api, fn -> Session.call(conn, ["sso", "callback"]) end)

  # Sign in with Railway returns here (27 §16 idea 12)
  defp route(%{path_info: ["oauth", "railway", "callback"]} = conn, roles),
    do: serve(conn, roles, :api, fn -> RailwayOAuth.call(conn) end)

  # the consent screen's session routes (07 §4.10)
  defp route(%{path_info: ["api", "v1", "oauth", _]} = conn, roles),
    do: serve(conn, roles, :api, fn -> OAuth.call(conn) end)

  # messaging provider callbacks (05 §11.4): the connection's callback credentials authenticate them
  defp route(%{path_info: ["api", "v1", "messaging", "callbacks", provider, id]} = conn, roles),
    do: serve(conn, roles, :api, fn -> MessagingCallbacks.call(conn, provider, id) end)

  # dashboard sign-in and bootstrap (01 §4.4, 08 §2.8)
  defp route(%{path_info: ["api", "v1", top | _] = path} = conn, roles)
       when top in ["instance", "session", "me"],
       do: serve(conn, roles, :api, fn -> Session.call(conn, tl(tl(path))) end)

  defp route(%{path_info: ["api", "v1" | _]} = conn, roles),
    do: serve(conn, roles, :api, fn -> OpsRouter.call(conn, []) end)

  # the docs (30 §13.2): raw bundled markdown, or a stream to the docs container (KET_DOCS_UPSTREAM); the root
  # `llms.txt` files are always this node's own
  defp route(%{path_info: ["docs" | _]} = conn, roles),
    do: serve(conn, roles, :api, fn -> Docs.call(conn) end)

  defp route(%{path_info: [file]} = conn, roles) when file in ["llms.txt", "llms-full.txt"],
    do: serve(conn, roles, :api, fn -> Docs.call(conn) end)

  # git smart HTTP (03 §21.5): `/<org>/<project>.git/...`; project slugs never contain a dot
  defp route(%{path_info: [org, repo | rest]} = conn, roles)
       when byte_size(repo) > 4 and binary_part(repo, byte_size(repo) - 4, 4) == ".git",
       do: serve(conn, roles, :api, fn -> Git.call(conn, org, repo, rest) end)

  defp route(%{path_info: ["r", name]} = conn, roles) when name in @registry,
    do: serve(conn, roles, :api, fn -> registry(conn, name) end)

  # referral share links and tracked links (05 §14.1-§14.2): edge redirects
  defp route(%{path_info: [p, _]} = conn, roles) when p in ["r", "l"],
    do: serve(conn, roles, :edge, fn -> Router.call(conn, Router.init([])) end)

  defp route(%{path_info: ["ai" | _]} = conn, roles),
    do: serve(conn, roles, :ai, fn -> KetWeb.AI.call(conn) end)

  # the bundled ket_funnel UDAF jar Doris BEs fetch at registration (11 §5 KET_DORIS_UDF_URL, §7.6)
  defp route(%{method: "GET", path_info: ["_ket", "doris", "ket-udf.jar"]} = conn, roles),
    do: serve(conn, roles, :api, fn -> udf_jar(conn) end)

  defp route(conn, roles),
    do:
      serve(conn, roles, :api, fn ->
        Problem.send(conn, Error.new(:not_found, "no such route"))
      end)

  # `name` is one of @registry, never a client path
  # sobelow_skip ["Traversal.SendFile"]
  defp registry(conn, name) do
    conn
    |> Plug.Conn.put_resp_content_type("application/json")
    |> Plug.Conn.put_resp_header("access-control-allow-origin", "*")
    |> Plug.Conn.put_resp_header("cache-control", "public, max-age=3600")
    |> Plug.Conn.send_file(200, Application.app_dir(:ket, Path.join("priv/static/r", name)))
  end

  # a fixed release path, never a client path; absent in builds without a JDK
  # sobelow_skip ["Traversal.SendFile"]
  defp udf_jar(conn) do
    path = Application.app_dir(:ket, "priv/doris/udf/ket-udf.jar")

    if File.regular?(path) do
      conn
      |> Plug.Conn.put_resp_content_type("application/java-archive", nil)
      |> Plug.Conn.send_file(200, path)
    else
      Problem.send(conn, Error.new(:not_found, "no ket_funnel jar in this build"))
    end
  end

  # 13 §15.1 `ket.route`: the prefix dispatch and role check; the handler's own spans follow it
  defp serve(conn, roles, role, fun) do
    served? = Ket.Trace.span("ket.route", %{"ket.role" => role}, fn -> role in roles end)

    if served?,
      do: fun.(),
      else:
        Problem.send(
          conn,
          Error.new(:misdirected_request, "this node does not serve #{role} paths")
        )
  end
end
