defmodule KetWeb.OAuth do
  @moduledoc """
  Transport of the OAuth 2.1 authorization server (07 §4.10, `Ket.OAuth`) on the public listener (`api` role):

  | Route | Auth | Does |
  |---|---|---|
  | `GET /.well-known/oauth-protected-resource[/mcp]` | none | RFC 9728 metadata of `/mcp` |
  | `GET /.well-known/oauth-authorization-server`, `/.well-known/openid-configuration` | none | RFC 8414 metadata |
  | `GET /oauth/authorize` | none | checks the request; 302 to the dashboard's `/oauth/consent?request=…` (or to the client with an error) |
  | `GET /api/v1/oauth/consent?request=…` | session cookie | the consent screen's data (`Ket.OAuth.consent/2`) |
  | `POST /api/v1/oauth/decision` | cookie + `x-ket-csrf`, JSON | `{redirect_to}`: the client's redirect with `code`, `state`, `iss` |
  | `POST /oauth/token` | client (none / Basic / post) | `authorization_code` + PKCE, `refresh_token` |
  | `POST /oauth/register` | none | RFC 7591 registration (10 an hour per IP) |
  | `POST /oauth/revoke` | none | RFC 7009 |

  The metadata, token, registration and revocation endpoints answer CORS `*` (browser-based MCP clients; no cookie
  is read there). Token errors are RFC 6749 `{error, error_description}` with `cache-control: no-store`; the token
  endpoint takes 30 requests a minute per client. The consent page is `config :ket, KetWeb.OAuth, consent_url:`
  (default `<base>/oauth/consent`, the dashboard route; it reads and answers the request through the two
  `/api/v1/oauth/*` session routes, like every dashboard call).
  """
  import Plug.Conn

  alias Ket.{Error, OAuth}
  alias Ket.Ingest.RateLimit
  alias KetWeb.{Problem, Session}

  @max_body 16_384

  @doc "The public base URL: `KET_PUBLIC_URL`, else this request's scheme, host and (non-default) port."
  @spec base_url(Plug.Conn.t()) :: String.t()
  def base_url(conn) do
    case Keyword.get(Application.get_env(:ket, :boot, []), :public_url) do
      url when is_binary(url) ->
        String.trim_trailing(url, "/")

      _ ->
        port =
          if {conn.scheme, conn.port} in [{:http, 80}, {:https, 443}],
            do: "",
            else: ":#{conn.port}"

        "#{conn.scheme}://#{conn.host}#{port}"
    end
  end

  @doc false
  def call(%{method: "OPTIONS"} = conn) do
    conn
    |> cors()
    |> put_resp_header("access-control-allow-methods", "GET, POST, OPTIONS")
    |> put_resp_header(
      "access-control-allow-headers",
      "authorization, content-type, mcp-protocol-version"
    )
    |> put_resp_header("access-control-max-age", "86400")
    |> send_resp(204, "")
  end

  def call(%{method: "GET", path_info: [".well-known", "oauth-protected-resource" | rest]} = conn)
      when rest in [[], ["mcp"]],
      do: conn |> cors() |> json(200, OAuth.resource_metadata(base_url(conn)))

  def call(%{method: "GET", path_info: [".well-known", doc]} = conn)
      when doc in ["oauth-authorization-server", "openid-configuration"],
      do: conn |> cors() |> json(200, OAuth.server_metadata(base_url(conn)))

  def call(%{method: "GET", path_info: ["oauth", "authorize"]} = conn) do
    conn = fetch_query_params(conn)
    base = base_url(conn)

    # unauthenticated and may fetch a client metadata document: one bucket per IP
    with :ok <- limited(RateLimit.check_local({:oauth_authorize, client_ip(conn)}, 1, 30)),
         {:ok, token, _client} <- OAuth.authorize(conn.query_params, base) do
      redirect(conn, consent_url(base) <> "?" <> URI.encode_query(%{"request" => token}))
    else
      {:redirect, url} -> redirect(conn, url)
      {:error, %Error{} = e} -> problem(conn, e)
    end
  end

  def call(%{method: "GET", path_info: ["api", "v1", "oauth", "consent"]} = conn) do
    conn = fetch_query_params(conn)

    with {:ok, actor} <- member(conn),
         {:ok, data} <- OAuth.consent(conn.query_params["request"], actor.id) do
      json(conn, 200, data)
    else
      {:error, %Error{} = e} -> problem(conn, e)
    end
  end

  def call(%{method: "POST", path_info: ["api", "v1", "oauth", "decision"]} = conn) do
    with {:ok, actor} <- member(conn),
         {:ok, body, conn} <- json_body(conn),
         {:ok, url} <- OAuth.decide(body["request"], actor.id, body, base_url(conn)) do
      json(conn, 200, %{redirect_to: url})
    else
      {:error, %Error{} = e} -> problem(conn, e)
    end
  end

  def call(%{method: "POST", path_info: ["oauth", "token"]} = conn) do
    conn = cors(conn)

    with {:ok, params, conn} <- form_body(conn),
         basic = basic(conn),
         :ok <- token_limit(conn, basic, params),
         {:ok, tokens} <- OAuth.token(params, basic, base_url(conn)) do
      conn |> no_store() |> json(200, tokens)
    else
      {:error, %Error{} = e} -> oauth_error(conn, e)
    end
  end

  def call(%{method: "POST", path_info: ["oauth", "register"]} = conn) do
    conn = cors(conn)
    ip = client_ip(conn)

    with :ok <- limited(RateLimit.check_local({:oauth_register, ip}, 10 / 3600, 10)),
         {:ok, body, conn} <- json_body(conn),
         {:ok, client} <- OAuth.register(body) do
      conn |> no_store() |> json(201, client)
    else
      {:error, %Error{} = e} -> oauth_error(conn, e)
    end
  end

  def call(%{method: "POST", path_info: ["oauth", "revoke"]} = conn) do
    conn = cors(conn)

    case form_body(conn) do
      {:ok, params, conn} ->
        OAuth.revoke(params["token"])
        conn |> no_store() |> send_resp(200, "")

      {:error, e} ->
        oauth_error(conn, e)
    end
  end

  def call(conn), do: problem(conn, Error.new(:not_found, "no such route"))

  # -- helpers ------------------------------------------------------------------------------------------------------

  defp consent_url(base),
    do:
      Keyword.get(Application.get_env(:ket, __MODULE__, []), :consent_url) ||
        base <> "/oauth/consent"

  # the dashboard session: a GET needs the cookie, a POST also `x-ket-csrf`
  defp member(conn) do
    case Session.rest_actor(conn) do
      {:ok, actor, _token} -> {:ok, actor}
      {:error, %Error{}} = e -> e
      :none -> {:error, Error.new(:unauthenticated, "sign in to Ket first")}
    end
  end

  defp json_body(conn) do
    with true <-
           content_type?(conn, "application/json") || invalid("the body must be application/json"),
         {:ok, raw, conn} <- read_body(conn, length: @max_body),
         {:ok, %{} = map} <- Jason.decode(raw) do
      {:ok, map, conn}
    else
      {:error, %Error{}} = e -> e
      {:more, _, _} -> {:error, Error.new(:invalid_request, "the body is over 16 kB")}
      _ -> invalid("the body must be a JSON object")
    end
  end

  # OAuth endpoints take application/x-www-form-urlencoded (RFC 6749 §4.1.3); JSON is accepted too
  defp form_body(conn) do
    if content_type?(conn, "application/json") do
      json_body(conn)
    else
      case read_body(conn, length: @max_body) do
        {:ok, raw, conn} -> decode_form(raw, conn)
        _ -> {:error, Error.new(:invalid_request, "the body is over 16 kB")}
      end
    end
  end

  defp decode_form(raw, conn) do
    {:ok, URI.decode_query(raw), conn}
  rescue
    ArgumentError -> invalid("the body is not application/x-www-form-urlencoded")
  end

  defp invalid(msg), do: {:error, Error.new(:invalid_request, msg)}

  defp content_type?(conn, type) do
    case get_req_header(conn, "content-type") do
      [ct | _] -> ct |> String.downcase() |> String.starts_with?(type)
      [] -> false
    end
  end

  # RFC 6749 §2.3.1: client_id and secret are form-urlencoded inside the Basic credentials
  defp basic(conn) do
    with ["Basic " <> b64 | _] <- get_req_header(conn, "authorization"),
         {:ok, pair} <- Base.decode64(String.trim(b64)),
         [id, secret] <- String.split(pair, ":", parts: 2) do
      {URI.decode_www_form(id), URI.decode_www_form(secret)}
    else
      _ -> nil
    end
  rescue
    ArgumentError -> nil
  end

  # client_id is public, so the bucket is per client and IP (a stranger cannot starve a client's users)
  defp token_limit(conn, basic, params) do
    client = if basic, do: elem(basic, 0), else: params["client_id"]
    client = if is_binary(client) and byte_size(client) <= 200, do: client, else: :other
    limited(RateLimit.check_local({:oauth_token, client, client_ip(conn)}, 0.5, 30))
  end

  defp limited(:ok), do: :ok

  defp limited({:error, secs}),
    do:
      {:error,
       Error.new(:rate_limited, "too many requests: retry in #{secs} s", %{retry_after: secs})}

  defp oauth_error(conn, %Error{} = e) do
    conn =
      if e.details[:retry_after],
        do: put_resp_header(conn, "retry-after", to_string(e.details.retry_after)),
        else: conn

    conn =
      if e.code == :invalid_client,
        do: put_resp_header(conn, "www-authenticate", ~s(Basic realm="ket")),
        else: conn

    code = if e.code in [:rate_limited, :internal], do: "server_error", else: to_string(e.code)

    conn
    |> no_store()
    |> json(e.status, %{error: code, error_description: e.message})
  end

  defp problem(conn, e),
    do: conn |> put_resp_header("cache-control", "no-store") |> Problem.send(e)

  defp redirect(conn, url) do
    conn
    |> put_resp_header("location", url)
    |> put_resp_header("cache-control", "no-store")
    |> send_resp(302, "")
  end

  defp cors(conn), do: put_resp_header(conn, "access-control-allow-origin", "*")

  defp no_store(conn),
    do:
      conn
      |> put_resp_header("cache-control", "no-store")
      |> put_resp_header("pragma", "no-cache")

  # the body is Jason output of server data
  # sobelow_skip ["XSS.ContentType", "XSS.SendResp"]
  defp json(conn, status, body),
    do:
      conn |> put_resp_content_type("application/json") |> send_resp(status, Jason.encode!(body))

  defp client_ip(conn),
    do:
      Ket.Ingest.client_ip(
        conn.remote_ip,
        conn |> get_req_header("x-forwarded-for") |> List.first()
      )
end
