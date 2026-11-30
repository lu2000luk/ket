defmodule KetWeb.Session do
  @moduledoc """
  Dashboard sign-in and bootstrap endpoints (01 §4.4, 08 §2.6, §2.8) on the public listener (`api` role), routed by
  `KetWeb.PathDispatch`:

  | Route | Auth | Does |
  |---|---|---|
  | `GET /api/v1/instance` | none | `version`, `auth_methods`, `setup_required` (no member yet), `source_url` (AGPL §13) |
  | `POST /api/v1/session` `{email, password}` | none | signs in: sets cookie `ket_session`, answers the `/me` document |
  | `DELETE /api/v1/session` | cookie + CSRF | signs out, clears the cookie (204) |
  | `POST /api/v1/session/reauth` `{password}` | cookie + CSRF | sudo mode for 10 minutes |
  | `GET /api/v1/me` | cookie or member token | member, orgs → projects → environments with roles and permissions, `socket_token`; with the cookie also `csrf_token`, `session` |
  | `PATCH /api/v1/me` `{name}` | cookie + CSRF | profile |
  | `POST /api/v1/me/password` `{current_password, new_password}` | cookie + CSRF | password; ends the other sessions |
  | `GET /api/v1/me/sessions` | cookie | the member's sessions (`current` marks this one) |
  | `DELETE /api/v1/me/sessions/:id` | cookie + CSRF | revokes one (204) |

  Cookie: `ket_session`, `HttpOnly; Secure; SameSite=Lax; Path=/`, 14 days (`Secure` is dropped only when
  `KET_PUBLIC_URL` is `http://`, since browsers discard Secure cookies on plain-HTTP origins). Mutations need header `x-ket-csrf` =
  `csrf_token` of `/me`; request bodies must be `application/json` (≤ 16 kB), so a cross-site form cannot post
  them. Errors are RFC 9457 problems; a missing or ended session is `401 unauthenticated`.
  `GET /api/v1/me` also takes `authorization: Bearer <member token>` (`pat`, `mcp`, `agt`, on the `rest` surface):
  the same document for the token's member, with `credential: {key_id, kind}` instead of `csrf_token` and `session`;
  its `permissions` are the member's roles (a token's grants narrow them further per call). The other routes are
  cookie only: they act on the browser session.

  The REST layer (`KetWeb.OpsRouter`, `KetWeb.EventsTail`) also takes the cookie: `rest_actor/1` (CSRF on writes)
  then `in_org/2` per call, since a session is not bound to one org.
  """
  import Plug.Conn

  alias Ket.{Accounts, Error, Keys}
  alias KetWeb.{EventsTail, Problem}

  @cookie "ket_session"
  @max_age 14 * 86_400
  @max_body 16_384

  @spec call(Plug.Conn.t(), [String.t()]) :: Plug.Conn.t()
  def call(conn, path) do
    conn = put_resp_header(conn, "cache-control", "no-store")

    case route(conn.method, path, conn) do
      %Plug.Conn{} = conn -> conn
      {:error, %Error{} = e} -> Problem.send(conn, e)
    end
  end

  defp route("GET", ["instance"], conn) do
    json(conn, 200, %{
      version: to_string(Application.spec(:ket, :vsn)),
      auth_methods: ["password"],
      setup_required: not Ket.Tenancy.any_member?(),
      source_url: Application.get_env(:ket, :boot, [])[:source_url]
    })
  end

  defp route("POST", ["session"], conn) do
    with {:ok, body, conn} <- body(conn),
         {:ok, token, session, member} <-
           Accounts.login(body["email"], body["password"], meta(conn)) do
      conn
      |> put_resp_cookie(@cookie, token,
        http_only: true,
        secure: secure?(),
        same_site: "Lax",
        max_age: @max_age
      )
      |> json(200, me(token, session, member))
    end
  end

  defp route("DELETE", ["session"], conn) do
    with {:ok, token, _session, _member} <- authed(conn, :write) do
      Accounts.logout(token)

      conn
      |> delete_resp_cookie(@cookie, http_only: true, secure: secure?(), same_site: "Lax")
      |> send_resp(204, "")
    end
  end

  defp route("POST", ["session", "reauth"], conn) do
    with {:ok, token, session, member} <- authed(conn, :write),
         {:ok, body, conn} <- body(conn),
         {:ok, session} <- Accounts.reauth(session, body["password"], meta(conn)) do
      json(conn, 200, me(token, session, member))
    end
  end

  defp route("GET", ["me"], conn) do
    case EventsTail.bearer(conn) do
      nil ->
        with {:ok, token, session, member} <- authed(conn, :read),
             do: json(conn, 200, me(token, session, member))

      bearer ->
        with {:ok, actor, member} <- token_member(bearer, conn) do
          {socket, _exp} = Keys.socket_token(%{"k" => actor.key_id})

          doc =
            member
            |> Accounts.me(me_permissions())
            |> Map.merge(%{
              credential: %{key_id: actor.key_id, kind: to_string(actor.key_kind)},
              socket_token: socket,
              features: %{}
            })

          json(conn, 200, doc)
        end
    end
  end

  defp route("PATCH", ["me"], conn) do
    with {:ok, token, session, member} <- authed(conn, :write),
         {:ok, body, conn} <- body(conn),
         {:ok, member} <- profile(member, body) do
      json(conn, 200, me(token, session, member))
    end
  end

  defp route("POST", ["me", "password"], conn) do
    with {:ok, _token, session, _member} <- authed(conn, :write),
         {:ok, body, conn} <- body(conn),
         :ok <-
           Accounts.change_password(
             session,
             body["current_password"],
             body["new_password"],
             meta(conn)
           ) do
      send_resp(conn, 204, "")
    end
  end

  defp route("GET", ["me", "sessions"], conn) do
    with {:ok, _token, session, member} <- authed(conn, :read) do
      rows =
        for s <- Accounts.list_sessions(member.id) do
          %{
            id: s.id,
            ip: s.ip,
            user_agent: s.user_agent,
            inserted_at: s.inserted_at,
            last_seen_at: s.last_seen_at,
            expires_at: s.expires_at,
            current: s.id == session.id
          }
        end

      json(conn, 200, %{items: rows})
    end
  end

  defp route("DELETE", ["me", "sessions", id], conn) do
    with {:ok, _token, _session, member} <- authed(conn, :write),
         :ok <- Accounts.revoke_session(member.id, id) do
      send_resp(conn, 204, "")
    end
  end

  defp route(_method, _path, _conn), do: {:error, Error.new(:not_found, "no such route")}

  defp profile(member, body) do
    case Accounts.update_profile(member, body) do
      {:ok, m} -> {:ok, m}
      {:error, %Error{}} = err -> err
      {:error, %Ecto.Changeset{} = cs} -> {:error, Error.from_changeset(cs)}
    end
  end

  # a member token (pat and the tokens acting for a member) on the rest surface
  defp token_member(bearer, conn) do
    with {:ok, actor} <- Keys.authenticate(bearer, "rest", meta(conn).ip),
         id when is_binary(id) <- member_of(actor),
         %{} = member <- Ket.Tenancy.get_member(id) do
      {:ok, actor, member}
    else
      _ -> {:error, Error.new(:unauthenticated, "a live member token is required")}
    end
  end

  defp member_of(%Ket.Actor{kind: :member, id: id}), do: id
  defp member_of(%Ket.Actor{kind: kind, on_behalf_of: id}) when kind in [:mcp, :agent], do: id
  defp member_of(_actor), do: nil

  # every Op's permission plus the specials Ops check on top of it (pii:read for raw SQL rows, secrets:reveal, ...):
  # the dashboard gates pages on this list, so a special missing here hid pages from owners
  defp me_permissions,
    do: Enum.uniq(Enum.map(Ket.Ops.all(), & &1.permission) ++ Ket.Authz.permissions())

  defp me(token, session, member) do
    perms = me_permissions()
    {socket, _exp} = Keys.socket_token(%{"s" => session.id})

    member
    |> Accounts.me(perms)
    |> Map.merge(%{
      csrf_token: Accounts.csrf_token(token),
      # 08 §2.7: the realtime socket's token (1 h); refetch /me for a fresh one
      socket_token: socket,
      session: %{
        id: session.id,
        expires_at: session.expires_at,
        sudo_until: Accounts.sudo_until(session)
      },
      # dashboard feature flags (08 §2.6); none yet
      features: %{}
    })
  end

  # browsers drop Secure cookies on http:// origins, so a plain-HTTP install could never keep a session
  defp secure?,
    do: not String.starts_with?(Application.get_env(:ket, :boot, [])[:public_url] || "", "http:")

  @doc """
  The member actor of the request's `ket_session` cookie for the REST layer, `org_id` nil until `in_org/2`; methods
  other than GET/HEAD need `x-ket-csrf`. `:none` without the cookie.
  """
  @spec rest_actor(Plug.Conn.t()) ::
          {:ok, Ket.Actor.t(), String.t()} | :none | {:error, Error.t()}
  def rest_actor(conn) do
    conn = fetch_cookies(conn)

    if conn.req_cookies[@cookie] do
      mode = if conn.method in ["GET", "HEAD"], do: :read, else: :write

      with {:ok, token, session, _member} <- authed(conn, mode),
           do: {:ok, Accounts.actor(session, nil), token}
    else
      :none
    end
  end

  @doc """
  A session actor (`org_id` nil) placed in the org of the resource `input` names (`env_id`, `project_id` or
  `org_id`); any other actor, or an input naming none that exists, is returned unchanged (authz then refuses it).
  """
  @spec in_org(Ket.Actor.t(), map()) :: Ket.Actor.t()
  def in_org(%Ket.Actor{kind: :member, org_id: nil} = actor, input) when is_map(input) do
    %{actor | org_id: org_of(input)}
  end

  def in_org(actor, _input), do: actor

  defp org_of(%{"env_id" => id}) when is_binary(id) do
    with %{project_id: pid} <- Ket.Tenancy.get_environment(id),
         do: org_of(%{"project_id" => pid})
  end

  defp org_of(%{"project_id" => id}) when is_binary(id) do
    with %{org_id: org_id} <- Ket.Tenancy.get_project(id), do: org_id
  end

  defp org_of(%{"org_id" => id}) when is_binary(id), do: id
  defp org_of(_input), do: nil

  defp authed(conn, mode) do
    conn = fetch_cookies(conn)
    token = conn.req_cookies[@cookie]

    case Accounts.authenticate(token) do
      {:ok, session, member} ->
        if mode == :read or Accounts.valid_csrf?(token, csrf_header(conn)),
          do: {:ok, token, session, member},
          else: {:error, Error.new(:forbidden, "missing or wrong x-ket-csrf header")}

      :error ->
        {:error, Error.new(:unauthenticated, "sign in first")}
    end
  end

  defp csrf_header(conn), do: conn |> get_req_header("x-ket-csrf") |> List.first()

  defp body(conn) do
    with true <-
           json?(conn) || {:error, Error.new(:invalid_input, "the body must be application/json")},
         {:ok, raw, conn} <- read_body(conn, length: @max_body),
         {:ok, %{} = map} <- Jason.decode(raw) do
      {:ok, map, conn}
    else
      {:error, %Error{}} = err -> err
      {:more, _, _} -> {:error, Error.new(:payload_too_large, "the body is over 16 kB")}
      _ -> {:error, Error.new(:invalid_input, "the body must be a JSON object")}
    end
  end

  defp json?(conn) do
    case get_req_header(conn, "content-type") do
      [type | _] -> type |> String.downcase() |> String.starts_with?("application/json")
      [] -> false
    end
  end

  defp meta(conn) do
    %{
      ip:
        Ket.Ingest.client_ip(
          conn.remote_ip,
          conn |> get_req_header("x-forwarded-for") |> List.first()
        ),
      user_agent: conn |> get_req_header("user-agent") |> List.first()
    }
  end

  defp json(conn, status, body) do
    conn
    |> put_resp_content_type("application/json")
    |> send_resp(status, Jason.encode!(body))
  end
end
