defmodule Ket.OAuth do
  @moduledoc """
  Ket's own OAuth 2.1 authorization server for MCP clients (07 §4.10, `KetWeb.OAuth` is the transport): authorization
  code + PKCE S256 only, RFC 9728 protected-resource metadata, RFC 8414 AS metadata, RFC 8707 resource indicators
  with the audience bound to `<base>/mcp`, RFC 9207 `iss` on the redirect, RFC 7009 revocation.

  Clients (`client/1`), in the spec's order: a Client ID Metadata Document URL (`Ket.OAuth.CIMD`, cached 24 h), a
  pre-registered client (built-in `ket-cli` with loopback redirects, plus `config :ket, Ket.OAuth, clients: [...]`),
  or an RFC 7591 dynamic registration (`register/1`, deprecated by MCP 2026-07-28 but kept; `application_type`
  required; unused DCR clients are dropped after 90 days).

  The flow: `authorize/2` checks the request and seals it (`request` token, encrypted, 10 min) for the consent
  screen (`consent/2`, the dashboard's `/oauth/consent`); `decide/4` turns the member's choice (org, optional
  project or environment restriction, read-only, scopes) into a 60 s single-use code (stored hashed) and the
  redirect with `code`, `state` and `iss`. `token/3` exchanges it (PKCE verified, client, redirect URI and resource
  re-checked) for an access token `ket_mcp_` (1 h, an `api_keys` row of kind `mcp`, valid on `/mcp` only, with the
  granted scopes and the restriction as key grants) and a refresh token `ket_mcr_` (30 d, stored hashed in
  `oauth_grants`, rotated on every use; presenting a rotated one revokes the grant family). A code presented twice
  revokes what it was exchanged for. The effective permission of every call stays `scopes ∩ the member's roles now
  ∩ restrictions` (`Ket.Authz`). An org may limit the client hosts it accepts (`settings.mcp.allowed_client_hosts`).
  """
  use Boundary,
    deps: [
      Ket.Authz,
      Ket.Config,
      Ket.Egress,
      Ket.Error,
      Ket.ID,
      Ket.Keys,
      Ket.Repo,
      Ket.Tenancy,
      Ket.Types.JSON
    ],
    exports: [CIMD, Client, Grant, Scopes]

  import Ecto.Query

  require Logger

  alias Ket.{Error, Keys, Repo, Tenancy}
  alias Ket.OAuth.{CIMD, Client, Code, Grant, Scopes}
  alias Ket.Repo.Page

  @code_ttl 60
  @access_ttl 3_600
  @request_ttl 600
  @cimd_fresh 86_400
  @cimd_stale 7 * 86_400
  @dcr_idle 90 * 86_400
  @salt "ket.oauth.authorize.v1"
  @builtin %{
    "ket-cli" => %{
      name: "Ket CLI",
      redirect_uris: ["http://127.0.0.1/callback", "http://localhost/callback"]
    }
  }

  # -- metadata -----------------------------------------------------------------------------------------------------

  @doc "The protected resource (RFC 8707 audience) of the MCP server at `base`: `<base>/mcp`."
  @spec resource(String.t()) :: String.t()
  def resource(base), do: base <> "/mcp"

  @doc "RFC 9728 protected resource metadata of `/mcp`."
  @spec resource_metadata(String.t()) :: map()
  def resource_metadata(base),
    do: %{
      "resource" => resource(base),
      "authorization_servers" => [base],
      "scopes_supported" => Scopes.supported(),
      "bearer_methods_supported" => ["header"],
      "resource_name" => "Ket MCP",
      "resource_documentation" => base <> "/docs/admin/mcp.md"
    }

  @doc "RFC 8414 authorization server metadata (also served as the OIDC discovery alias, AS fields only)."
  @spec server_metadata(String.t()) :: map()
  def server_metadata(base),
    do: %{
      "issuer" => base,
      "authorization_endpoint" => base <> "/oauth/authorize",
      "token_endpoint" => base <> "/oauth/token",
      "registration_endpoint" => base <> "/oauth/register",
      "revocation_endpoint" => base <> "/oauth/revoke",
      "response_types_supported" => ["code"],
      "response_modes_supported" => ["query"],
      "grant_types_supported" => ["authorization_code", "refresh_token"],
      "code_challenge_methods_supported" => ["S256"],
      "token_endpoint_auth_methods_supported" => auth_methods(),
      "revocation_endpoint_auth_methods_supported" => auth_methods(),
      "client_id_metadata_document_supported" => true,
      "authorization_response_iss_parameter_supported" => true,
      "scopes_supported" => Scopes.all()
    }

  defp auth_methods, do: ["none", "client_secret_basic", "client_secret_post"]

  # -- clients ------------------------------------------------------------------------------------------------------

  @doc "The client `client_id` names (CIMD URL, pre-registered or registered), or `invalid_client`."
  @spec client(term()) :: {:ok, Client.t()} | {:error, Error.t()}
  def client(client_id) when is_binary(client_id) and byte_size(client_id) in 1..2000 do
    cond do
      Map.has_key?(preregistered(), client_id) -> builtin(client_id)
      CIMD.url?(client_id) -> cimd(client_id)
      true -> known(client_id)
    end
  end

  def client(_client_id), do: {:error, Error.new(:invalid_client, "client_id is required")}

  defp preregistered do
    configured =
      for c <- List.wrap(Application.get_env(:ket, __MODULE__, [])[:clients]),
          into: %{},
          do: {c[:client_id], %{name: c[:name], redirect_uris: c[:redirect_uris]}}

    Map.merge(@builtin, configured)
  end

  defp known(client_id) do
    case Repo.get_by(Client, client_id: client_id) do
      %Client{disabled_at: nil} = c -> {:ok, c}
      _ -> {:error, Error.new(:invalid_client, "unknown client_id")}
    end
  end

  defp builtin(client_id) do
    spec = preregistered()[client_id]

    attrs = %{
      kind: :preregistered,
      name: spec.name,
      host: host_of(hd(spec.redirect_uris)),
      redirect_uris: spec.redirect_uris
    }

    case Repo.get_by(Client, client_id: client_id) do
      nil -> insert_client(Map.put(attrs, :client_id, client_id))
      %Client{disabled_at: nil} = c -> {:ok, c}
      _ -> {:error, Error.new(:invalid_client, "this client is disabled")}
    end
  end

  defp cimd(url) do
    row = Repo.get_by(Client, client_id: url)
    now = DateTime.utc_now()

    cond do
      row && row.disabled_at ->
        {:error, Error.new(:invalid_client, "this client is disabled")}

      row && age(row.metadata_fetched_at, now) < @cimd_fresh ->
        {:ok, row}

      true ->
        refetch(url, row, now)
    end
  end

  defp refetch(url, row, now) do
    case CIMD.fetch(url) do
      {:ok, doc} ->
        attrs = %{
          client_id: url,
          kind: :cimd,
          name: String.slice(doc["client_name"], 0, 200),
          host: host_of(url),
          redirect_uris: doc["redirect_uris"],
          application_type: if(doc["application_type"] == "web", do: "web", else: "native"),
          metadata: doc |> client_metadata() |> Map.put("client_name", doc["client_name"]),
          metadata_fetched_at: now
        }

        if row, do: update_client(row, attrs), else: insert_client(attrs)

      {:error, msg} ->
        # a client that answered before keeps working through a short outage of its metadata host
        if row && age(row.metadata_fetched_at, now) < @cimd_stale do
          Logger.warning("CIMD refetch failed, using the cached document: #{msg}")
          {:ok, row}
        else
          {:error, Error.new(:invalid_client, msg)}
        end
    end
  end

  defp age(nil, _now), do: @cimd_stale
  defp age(at, now), do: DateTime.diff(now, at)

  defp insert_client(attrs) do
    case %Client{} |> Ecto.Changeset.change(attrs) |> Repo.insert() do
      {:ok, c} ->
        {:ok, c}

      # two first requests of one client raced: the other insert won
      {:error, _} ->
        known(attrs.client_id)
    end
  end

  defp update_client(row, attrs) do
    case row |> Ecto.Changeset.change(attrs) |> Repo.update() do
      {:ok, c} -> {:ok, c}
      {:error, _} -> {:error, Error.new(:invalid_client, "could not store the client")}
    end
  end

  defp host_of(uri), do: URI.parse(uri).host

  @doc "Whether `given` is one of the client's redirect URIs (exact; any port on a loopback IP, RFC 8252 §7.3)."
  @spec redirect_allowed?(Client.t(), String.t()) :: boolean()
  def redirect_allowed?(%Client{redirect_uris: uris}, given) when is_binary(given),
    do: Enum.any?(List.wrap(uris), &same_redirect?(&1, given))

  def redirect_allowed?(_client, _given), do: false

  defp same_redirect?(same, same), do: true

  defp same_redirect?(registered, given) do
    r = URI.parse(registered)
    g = URI.parse(given)

    r.scheme == "http" and CIMD.loopback?(r.host) and g.scheme == "http" and g.host == r.host and
      g.path == r.path and g.query == r.query and g.fragment == nil
  end

  # -- authorization request ----------------------------------------------------------------------------------------

  @doc """
  Checks an authorization request (the `/oauth/authorize` query). `{:ok, request_token, client}`: show the consent
  screen; `{:redirect, url}`: a request error the client learns through its redirect URI (RFC 6749 §4.1.2.1);
  `{:error, %Ket.Error{}}`: the client or redirect URI is bad, so nothing may be redirected (show the error).
  """
  @spec authorize(map(), String.t()) ::
          {:ok, String.t(), Client.t()} | {:redirect, String.t()} | {:error, Error.t()}
  def authorize(params, base) do
    with {:ok, client} <- client(params["client_id"]),
         {:ok, redirect} <- redirect_uri(client, params["redirect_uri"]) do
      state = params["state"]

      case check_request(params, base) do
        {:ok, scopes} ->
          {:ok, seal(client, redirect, params, scopes, base), client}

        {:error, %Error{} = e} ->
          {:redirect,
           with_query(redirect, %{
             "error" => to_string(e.code),
             "error_description" => e.message,
             "state" => state,
             "iss" => base
           })}
      end
    end
  end

  defp redirect_uri(client, nil) do
    case List.wrap(client.redirect_uris) do
      [only] -> {:ok, only}
      _ -> {:error, Error.new(:invalid_redirect_uri, "redirect_uri is required")}
    end
  end

  defp redirect_uri(client, uri) do
    if redirect_allowed?(client, uri),
      do: {:ok, uri},
      else:
        {:error,
         Error.new(:invalid_redirect_uri, "redirect_uri is not registered for this client")}
  end

  @challenge ~r/\A[A-Za-z0-9\-._~]{43,128}\z/

  defp check_request(params, base) do
    cond do
      params["response_type"] != "code" ->
        {:error, Error.new(:unsupported_response_type, "response_type must be code")}

      params["code_challenge_method"] != "S256" ->
        {:error, Error.new(:invalid_request, "PKCE with code_challenge_method=S256 is required")}

      not matches?(@challenge, params["code_challenge"]) ->
        {:error, Error.new(:invalid_request, "code_challenge must be 43-128 URL-safe characters")}

      params["resource"] != resource(base) ->
        {:error, Error.new(:invalid_target, "resource must be #{resource(base)}")}

      not state?(params["state"]) ->
        {:error, Error.new(:invalid_request, "state is at most 1000 bytes")}

      true ->
        scopes(params["scope"])
    end
  end

  defp matches?(re, value), do: is_binary(value) and Regex.match?(re, value)

  defp state?(state), do: is_nil(state) or (is_binary(state) and byte_size(state) <= 1000)

  defp scopes(scope) do
    case Scopes.parse(scope) do
      {:ok, scopes} ->
        {:ok, scopes}

      {:error, bad} ->
        {:error, Error.new(:invalid_scope, "unknown scopes: #{Enum.join(bad, " ")}")}
    end
  end

  defp seal(client, redirect, params, scopes, base) do
    Plug.Crypto.encrypt(secret(), @salt, %{
      "c" => client.id,
      "r" => redirect,
      "cc" => params["code_challenge"],
      "s" => scopes,
      "st" => params["state"],
      "res" => resource(base)
    })
  end

  defp open(token) when is_binary(token) do
    case Plug.Crypto.decrypt(secret(), @salt, token, max_age: @request_ttl) do
      {:ok, %{"c" => client_id} = req} ->
        case Repo.get(Client, client_id) do
          %Client{disabled_at: nil} = c -> {:ok, req, c}
          _ -> {:error, Error.new(:invalid_client, "this client is no longer available")}
        end

      _ ->
        {:error, Error.new(:invalid_request, "the authorization request expired: start again")}
    end
  end

  defp open(_token), do: {:error, Error.new(:invalid_request, "request is required")}

  defp secret,
    do:
      Application.get_env(:ket, :boot, [])[:secret_key_base] ||
        "ket-dev-oauth-request-key-base-not-for-production"

  # -- consent ------------------------------------------------------------------------------------------------------

  @doc """
  What the consent screen shows for sealed request `token` to `member_id`: the client (name, host, kind, logo),
  the redirect host, the requested scopes as sentences, and the member's orgs with their projects and environments,
  per org the requested scopes the member holds (`held`; the rest is shown greyed and not granted) and whether the
  org accepts this client (`allowed`).
  """
  @spec consent(String.t(), String.t()) :: {:ok, map()} | {:error, Error.t()}
  def consent(token, member_id) do
    with {:ok, req, client} <- open(token) do
      {:ok,
       %{
         client: client_view(client),
         redirect_uri: req["r"],
         redirect_host: host_of(req["r"]),
         resource: req["res"],
         scopes:
           for(
             s <- req["s"],
             do: %{scope: s, description: Scopes.describe(s), read: Scopes.read?(s)}
           ),
         orgs: for(o <- Tenancy.member_tree(member_id), do: org_view(o, req["s"], client))
       }}
    end
  end

  @doc "A client as the dashboard shows it."
  @spec client_view(Client.t()) :: map()
  def client_view(%Client{} = c),
    do: %{
      id: c.id,
      client_id: c.client_id,
      name: c.name,
      host: c.host,
      kind: to_string(c.kind),
      logo_uri: c.metadata["logo_uri"],
      client_uri: c.metadata["client_uri"]
    }

  defp org_view(%{org: o, role: role, projects: projects}, scopes, client) do
    roles = [role | Enum.map(projects, & &1.role)] |> Enum.reject(&is_nil/1)

    %{
      id: o.id,
      slug: o.slug,
      name: o.name,
      held: Enum.filter(scopes, &held?(roles, &1)),
      allowed: client_allowed?(o, client),
      projects:
        for %{project: p, environments: envs} <- projects do
          %{
            id: p.id,
            slug: p.slug,
            name: p.name,
            environments:
              for(e <- envs, do: %{id: e.id, slug: e.slug, name: e.name, kind: e.kind})
          }
        end
    }
  end

  defp held?(roles, scope) do
    perm = String.replace_suffix(scope, ":*", ":admin")
    Enum.any?(roles, &Ket.Authz.role_grants?(&1, perm))
  end

  defp client_allowed?(org, client) do
    case get_in(org.settings || %{}, ["mcp", "allowed_client_hosts"]) do
      [_ | _] = hosts -> client.host in hosts
      _ -> true
    end
  end

  # -- decision -----------------------------------------------------------------------------------------------------

  @doc """
  The member's decision on sealed request `token` (`decision`: `approve`, `org_id`, optional `project_ids` or
  `env_ids` restriction, `read_only`, optional `scopes` subset): `{:ok, redirect_url}` with a fresh code (or
  `error=access_denied` when declined), or `{:error, %Ket.Error{}}` for a choice that cannot be granted.
  """
  @spec decide(String.t(), String.t(), map(), String.t()) ::
          {:ok, String.t()} | {:error, Error.t()}
  def decide(token, member_id, decision, base) do
    with {:ok, req, client} <- open(token) do
      if decision["approve"] == true,
        do: grant_code(req, client, member_id, decision, base),
        else:
          {:ok,
           with_query(req["r"], %{
             "error" => "access_denied",
             "error_description" => "the member declined",
             "state" => req["st"],
             "iss" => base
           })}
    end
  end

  defp grant_code(req, client, member_id, decision, base) do
    with {:ok, entry} <- member_org(member_id, decision["org_id"]),
         :ok <- allowed(entry.org, client),
         {:ok, restrictions} <- restrictions(entry, decision),
         scopes = granted(req["s"], decision["scopes"], entry, restrictions),
         {:ok, code} <- insert_code(req, client, member_id, entry.org.id, scopes, restrictions) do
      {:ok, with_query(req["r"], %{"code" => code, "state" => req["st"], "iss" => base})}
    end
  end

  defp member_org(member_id, org_id) do
    case Enum.find(Tenancy.member_tree(member_id), &(&1.org.id == org_id)) do
      nil -> {:error, Error.new(:invalid_input, "pick one of your orgs")}
      entry -> {:ok, entry}
    end
  end

  defp allowed(org, client) do
    if client_allowed?(org, client),
      do: :ok,
      else:
        {:error,
         Error.new(:access_denied, "#{org.name} does not allow MCP clients from #{client.host}")}
  end

  defp restrictions(entry, decision) do
    projects = Enum.map(entry.projects, & &1.project.id)
    envs = for p <- entry.projects, e <- p.environments, do: e.id
    read_only = decision["read_only"] == true

    case {ids(decision["env_ids"]), ids(decision["project_ids"])} do
      {:error, _} ->
        {:error, Error.new(:invalid_input, "env_ids must be a list of ids")}

      {_, :error} ->
        {:error, Error.new(:invalid_input, "project_ids must be a list of ids")}

      {[_ | _] = e, _} ->
        subset(e, envs, %{"env_ids" => e, "read_only" => read_only})

      {[], [_ | _] = p} ->
        subset(p, projects, %{"project_ids" => p, "read_only" => read_only})

      {[], []} ->
        {:ok, %{"read_only" => read_only}}
    end
  end

  defp ids(nil), do: []

  defp ids(list) when is_list(list) and length(list) <= 100,
    do: if(Enum.all?(list, &is_binary/1), do: Enum.uniq(list), else: :error)

  defp ids(_), do: :error

  defp subset(chosen, available, restrictions) do
    if chosen -- available == [],
      do: {:ok, restrictions},
      else:
        {:error, Error.new(:invalid_input, "restrict to projects and environments you can see")}
  end

  defp granted(requested, chosen, entry, restrictions) do
    roles = [entry.role | Enum.map(entry.projects, & &1.role)] |> Enum.reject(&is_nil/1)
    picked = if is_list(chosen), do: Enum.filter(requested, &(&1 in chosen)), else: requested
    held = Enum.filter(picked, &held?(roles, &1))
    if restrictions["read_only"], do: Scopes.read_only(held), else: Scopes.normalize(held)
  end

  defp insert_code(req, client, member_id, org_id, scopes, restrictions) do
    raw = random(32)
    now = DateTime.utc_now()
    # expired codes are useless: each new code sweeps the old ones
    Repo.delete_all(from c in Code, where: c.expires_at < ^DateTime.add(now, -3_600))

    %Code{
      code_hash: hash(raw),
      client_id: client.id,
      member_id: member_id,
      org_id: org_id,
      redirect_uri: req["r"],
      code_challenge: req["cc"],
      scopes: scopes,
      restrictions: restrictions,
      resource: req["res"],
      expires_at: DateTime.add(now, @code_ttl),
      inserted_at: now
    }
    |> Repo.insert()
    |> case do
      {:ok, _} -> {:ok, raw}
      {:error, _} -> {:error, Error.new(:internal, "could not store the authorization code")}
    end
  end

  # -- token endpoint -----------------------------------------------------------------------------------------------

  @doc """
  The token endpoint (`grant_type` `authorization_code` or `refresh_token`): `{:ok, token_response}` or an error
  whose code is the RFC 6749 `error`. `basic` is the `{client_id, client_secret}` of an HTTP Basic header, or nil.
  """
  @spec token(map(), {String.t(), String.t()} | nil, String.t()) ::
          {:ok, map()} | {:error, Error.t()}
  def token(params, basic, base) do
    case params["grant_type"] do
      "authorization_code" -> exchange(params, basic, base)
      "refresh_token" -> refresh(params, basic, base)
      nil -> {:error, Error.new(:invalid_request, "grant_type is required")}
      _ -> {:error, Error.new(:unsupported_grant_type, "use authorization_code or refresh_token")}
    end
  end

  defp exchange(params, basic, base) do
    with {:ok, client} <- authenticate_client(params, basic),
         {:ok, code} <- take_code(params["code"], client, params["redirect_uri"]),
         :ok <- same(code.client_id, client.id, "the code was issued to another client"),
         :ok <- same(params["redirect_uri"], code.redirect_uri, "redirect_uri does not match"),
         :ok <- pkce(params["code_verifier"], code.code_challenge),
         :ok <- target(params["resource"], code.resource, base) do
      Repo.transact_write(fn -> issue_for_code(client, code) end)
    end
  end

  defp issue_for_code(client, code) do
    with {:ok, res, grant} <- issue(client, code, code.scopes, nil) do
      Repo.update_all(from(c in Code, where: c.code_hash == ^code.code_hash),
        set: [family_id: grant.family_id]
      )

      {:ok, res}
    end
  end

  defp take_code(raw, client, redirect_uri) when is_binary(raw) and byte_size(raw) <= 200 do
    h = hash(raw)
    now = DateTime.utc_now()

    case Repo.get(Code, h) do
      nil ->
        {:error, Error.new(:invalid_grant, "unknown authorization code")}

      %Code{used_at: used} = c when used != nil ->
        # RFC 6749 §4.1.2: a code used twice revokes what it was exchanged for, but only when its own client
        # replays it (a leaked spent code alone must not end the member's session)
        if replayed_by_owner?(c, client, redirect_uri), do: revoke_family(c.family_id)

        {:error, Error.new(:invalid_grant, "the authorization code was already used")}

      %Code{} = c ->
        if DateTime.compare(c.expires_at, now) == :gt and use_code(h, now),
          do: {:ok, c},
          else: {:error, Error.new(:invalid_grant, "the authorization code expired")}
    end
  end

  defp take_code(_raw, _client, _redirect_uri),
    do: {:error, Error.new(:invalid_request, "code is required")}

  defp replayed_by_owner?(c, client, redirect_uri),
    do: c.family_id != nil and c.client_id == client.id and c.redirect_uri == redirect_uri

  defp use_code(h, now) do
    {n, _} =
      Repo.update_all(from(c in Code, where: c.code_hash == ^h and is_nil(c.used_at)),
        set: [used_at: now]
      )

    n == 1
  end

  defp same(a, a, _msg), do: :ok
  defp same(_a, _b, msg), do: {:error, Error.new(:invalid_grant, msg)}

  @verifier ~r/\A[A-Za-z0-9\-._~]{43,128}\z/

  defp pkce(verifier, challenge) when is_binary(verifier) do
    computed = :crypto.hash(:sha256, verifier) |> Base.url_encode64(padding: false)

    if Regex.match?(@verifier, verifier) and Plug.Crypto.secure_compare(computed, challenge),
      do: :ok,
      else: {:error, Error.new(:invalid_grant, "code_verifier does not match the code_challenge")}
  end

  defp pkce(_verifier, _challenge),
    do: {:error, Error.new(:invalid_request, "code_verifier is required")}

  # RFC 8707: a token request may repeat the resource; it must be this server's MCP endpoint
  defp target(nil, _bound, _base), do: :ok

  defp target(given, bound, base) do
    if given == bound and given == resource(base),
      do: :ok,
      else: {:error, Error.new(:invalid_target, "resource must be #{resource(base)}")}
  end

  defp refresh(params, basic, base) do
    with {:ok, client} <- authenticate_client(params, basic),
         {:ok, g} <- refresh_grant(params["refresh_token"]),
         :ok <- same(g.client_id, client.id, "the refresh token was issued to another client"),
         :ok <- target(params["resource"], g.resource, base),
         {:ok, scopes} <- narrow(params["scope"], g.scopes) do
      client |> rotate_and_issue(g, scopes) |> after_rotate(g)
    end
  end

  defp rotate_and_issue(client, g, scopes) do
    Repo.transact_write(fn ->
      if rotate(g), do: reissue(client, g, scopes), else: {:error, :reused}
    end)
  end

  defp reissue(client, g, scopes) do
    with {:ok, res, _} <- issue(client, g, scopes), do: {:ok, res}
  end

  # the family is revoked outside the rolled-back transaction, so a concurrent reuse still kills it
  defp after_rotate({:error, :reused}, g), do: reused(g)
  defp after_rotate(result, _g), do: result

  defp refresh_grant(token) when is_binary(token) and byte_size(token) <= 200 do
    now = DateTime.utc_now()

    case Repo.get_by(Grant, refresh_hash: hash(token)) do
      nil -> {:error, Error.new(:invalid_grant, "unknown refresh token")}
      %Grant{revoked_at: at} = g when at != nil -> reused(g)
      %Grant{} = g -> live(g, now)
    end
  end

  defp refresh_grant(_token),
    do: {:error, Error.new(:invalid_request, "refresh_token is required")}

  defp live(g, now) do
    if DateTime.compare(g.expires_at, now) == :gt,
      do: {:ok, g},
      else: {:error, Error.new(:invalid_grant, "the refresh token expired")}
  end

  # a rotated (or revoked) refresh token presented again: whoever holds it, the family is revoked (theft detection)
  defp reused(g) do
    revoke_family(g.family_id)
    {:error, Error.new(:invalid_grant, "the refresh token was already used or revoked")}
  end

  defp rotate(g) do
    {n, _} =
      Repo.update_all(from(x in Grant, where: x.id == ^g.id and is_nil(x.revoked_at)),
        set: [revoked_at: DateTime.utc_now()]
      )

    n == 1
  end

  # a refresh may ask for fewer scopes, never more
  defp narrow(nil, scopes), do: {:ok, scopes}

  defp narrow(scope, scopes) do
    case Scopes.parse(scope) do
      {:ok, asked} ->
        if asked -- scopes == [],
          do: {:ok, asked},
          else: {:error, Error.new(:invalid_scope, "a refresh cannot add scopes")}

      {:error, bad} ->
        {:error, Error.new(:invalid_scope, "unknown scopes: #{Enum.join(bad, " ")}")}
    end
  end

  defp authenticate_client(params, basic) do
    {id, secret} = basic || {params["client_id"], params["client_secret"]}

    with {:ok, client} <- client_for_token(id) do
      cond do
        client.token_endpoint_auth_method == "none" ->
          {:ok, client}

        is_binary(secret) and client.secret_hash != nil and
            Plug.Crypto.secure_compare(hash(secret), client.secret_hash) ->
          {:ok, client}

        true ->
          {:error, Error.new(:invalid_client, "client authentication failed")}
      end
    end
  end

  # the token endpoint never fetches: a CIMD client was stored when it started the flow
  defp client_for_token(id) when is_binary(id) do
    if Map.has_key?(preregistered(), id), do: builtin(id), else: known(id)
  end

  defp client_for_token(_id), do: {:error, Error.new(:invalid_client, "client_id is required")}

  defp issue(client, %Grant{} = g, scopes), do: issue(client, g, scopes, g.family_id)

  # one grant row (the new refresh generation) and one access token, in the caller's transaction; `from` is the
  # code or the previous generation (member, org, restrictions, resource)
  defp issue(client, from, scopes, family) do
    now = DateTime.utc_now()
    refresh = Keys.new_token(:mcr)
    id = Ket.ID.generate("aut")
    family = family || id

    grant = %Grant{
      id: id,
      client_id: client.id,
      member_id: from.member_id,
      org_id: from.org_id,
      scopes: scopes,
      restrictions: from.restrictions,
      resource: from.resource,
      refresh_hash: hash(refresh),
      family_id: family,
      expires_at: DateTime.add(now, Ket.Config.setting(:oauth_refresh_ttl_days), :day),
      last_used_at: now
    }

    with {:ok, grant} <- Repo.insert(grant),
         {:ok, access, _key} <- access_token(client, grant, now) do
      Repo.update_all(from(c in Client, where: c.id == ^client.id), set: [last_used_at: now])

      {:ok,
       %{
         "access_token" => access,
         "token_type" => "Bearer",
         "expires_in" => @access_ttl,
         "refresh_token" => refresh,
         "scope" => Enum.join(scopes, " ")
       }, grant}
    else
      {:error, :not_live} ->
        {:error, Error.new(:invalid_grant, "the org is gone")}

      {:error, %Ecto.Changeset{}} ->
        {:error, Error.new(:invalid_grant, "the member left the org")}

      {:error, %Error{}} = e ->
        e
    end
  end

  defp access_token(client, grant, now) do
    Keys.issue(%{
      kind: :mcp,
      org_id: grant.org_id,
      member_id: grant.member_id,
      name: String.slice("OAuth: " <> client.name, 0, 200),
      scopes: grant.scopes,
      grants: restriction_grants(grant.restrictions),
      surfaces: ["mcp"],
      expires_at: DateTime.add(now, @access_ttl),
      oauth_grant_id: grant.family_id,
      created_by: grant.member_id
    })
  end

  @doc """
  The key grants (`Ket.Keys.Grants`) of a consent restriction: everything (a role grant that only narrows the
  member's own roles) in the chosen environments or projects, plus `mcp:connect` and `projects:read` org-wide so
  the client can connect and list where it may act. nil = no restriction.
  """
  @spec restriction_grants(map()) :: [map()] | nil
  def restriction_grants(%{"env_ids" => [_ | _] = envs}), do: restricted(%{"envs" => envs})
  def restriction_grants(%{"project_ids" => [_ | _] = ps}), do: restricted(%{"projects" => ps})
  def restriction_grants(_restrictions), do: nil

  defp restricted(scope),
    do: [
      Map.put(scope, "role", "owner"),
      %{"perm" => "mcp:connect", "projects" => "*"},
      %{"perm" => "projects:read", "projects" => "*"}
    ]

  # -- revocation, registration, grants -------------------------------------------------------------------------------

  @doc "RFC 7009: revokes an access or refresh token (always `:ok`: an unknown token is not an error)."
  @spec revoke(term()) :: :ok
  def revoke("ket_mcr_" <> _ = token) do
    case Repo.get_by(Grant, refresh_hash: hash(token)) do
      %Grant{family_id: f} -> revoke_family(f)
      nil -> :ok
    end
  end

  def revoke(token) when is_binary(token) do
    case Keys.authenticate(token, "mcp") do
      {:ok, %{key_kind: :mcp, key_id: id}} -> Keys.revoke(id)
      _ -> :ok
    end

    :ok
  end

  def revoke(_token), do: :ok

  @doc "Revokes grant family `family_id`: its refresh tokens and every access token minted from it, on every node."
  @spec revoke_family(String.t()) :: :ok
  def revoke_family(family_id) do
    Repo.update_all(from(g in Grant, where: g.family_id == ^family_id and is_nil(g.revoked_at)),
      set: [revoked_at: DateTime.utc_now()]
    )

    Keys.revoke_oauth(family_id)
  end

  @doc """
  RFC 7591 dynamic client registration (07 §4.10): `redirect_uris` (HTTPS, loopback HTTP or an app scheme; `web`
  clients HTTPS only), `application_type` (`native` or `web`, required, SEP-837), optional `client_name`,
  `token_endpoint_auth_method` (`none` default, or `client_secret_basic`/`client_secret_post`: a secret is issued),
  `grant_types` ⊆ authorization_code, refresh_token. `{:ok, response}` (RFC 7591 §3.2.1) or
  `invalid_redirect_uri` / `invalid_client_metadata`.
  """
  @spec register(term()) :: {:ok, map()} | {:error, Error.t()}
  def register(meta) when is_map(meta) do
    with {:ok, app_type} <- app_type(meta["application_type"]),
         {:ok, uris} <- dcr_redirects(meta["redirect_uris"], app_type),
         {:ok, method} <- auth_method(meta["token_endpoint_auth_method"]),
         :ok <- only(meta["grant_types"], ~w(authorization_code refresh_token), "grant_types"),
         :ok <- only(meta["response_types"], ~w(code), "response_types"),
         {:ok, host} <- dcr_host(uris),
         {:ok, name} <- client_name(meta["client_name"], uris) do
      sweep_dcr()
      secret = if method != "none", do: random(32)
      client_id = "ket-dcr-" <> random(18)

      attrs = %{
        client_id: client_id,
        kind: :dcr,
        name: name,
        host: host || name,
        redirect_uris: uris,
        application_type: app_type,
        token_endpoint_auth_method: method,
        secret_hash: secret && hash(secret),
        metadata: client_metadata(meta)
      }

      with {:ok, c} <- insert_client(attrs), do: {:ok, registration(c, secret)}
    end
  end

  def register(_meta),
    do: {:error, Error.new(:invalid_client_metadata, "the body must be a JSON object")}

  defp app_type(t) when t in ["native", "web"], do: {:ok, t}

  defp app_type(_t),
    do:
      {:error,
       Error.new(:invalid_client_metadata, "application_type (native or web) is required")}

  defp dcr_redirects([_ | _] = uris, app_type) when length(uris) <= 20 do
    ok =
      Enum.all?(uris, fn u ->
        CIMD.redirect_ok?(u) and
          (app_type == "native" or
             (URI.parse(u).scheme == "https" and not CIMD.loopback?(URI.parse(u).host)))
      end)

    if ok,
      do: {:ok, Enum.uniq(uris)},
      else:
        {:error,
         Error.new(
           :invalid_redirect_uri,
           "redirect_uris must be HTTPS, loopback HTTP or an app scheme (web clients: HTTPS)"
         )}
  end

  defp dcr_redirects(_uris, _app_type),
    do: {:error, Error.new(:invalid_redirect_uri, "redirect_uris: 1 to 20 URIs are required")}

  # the consent screen and the org's allowed_client_hosts judge a client by one host, so every non-loopback
  # redirect URI must share it (else a "claude.ai" client could also send the code to another site)
  defp dcr_host(uris) do
    case uris
         |> Enum.map(&host_of/1)
         |> Enum.reject(&(is_nil(&1) or CIMD.loopback?(&1)))
         |> Enum.uniq() do
      [] -> {:ok, host_of(hd(uris))}
      [host] -> {:ok, host}
      _ -> {:error, Error.new(:invalid_redirect_uri, "redirect_uris must all use one host")}
    end
  end

  @url_fields ~w(client_uri logo_uri policy_uri tos_uri)
  @text_fields ~w(software_id software_version)

  # optional display metadata: HTTPS URLs and short strings only, anything else is dropped
  defp client_metadata(meta) do
    for {k, v} <- meta,
        is_binary(v) and byte_size(v) <= 2000,
        (k in @url_fields and String.starts_with?(v, "https://")) or
          (k in @text_fields and byte_size(v) <= 200),
        into: %{},
        do: {k, v}
  end

  defp auth_method(nil), do: {:ok, "none"}

  defp auth_method(m) when m in ["none", "client_secret_basic", "client_secret_post"],
    do: {:ok, m}

  defp auth_method(_m),
    do:
      {:error,
       Error.new(
         :invalid_client_metadata,
         "token_endpoint_auth_method: none, client_secret_basic or client_secret_post"
       )}

  defp only(nil, _allowed, _field), do: :ok

  defp only(list, allowed, field) when is_list(list) do
    if list -- allowed == [],
      do: :ok,
      else:
        {:error,
         Error.new(:invalid_client_metadata, "#{field}: only #{Enum.join(allowed, ", ")}")}
  end

  defp only(_list, _allowed, field),
    do: {:error, Error.new(:invalid_client_metadata, "#{field} must be a list")}

  defp client_name(name, _uris) when is_binary(name) and byte_size(name) in 1..200,
    do: {:ok, name}

  defp client_name(nil, uris), do: {:ok, host_of(hd(uris)) || "MCP client"}

  defp client_name(_name, _uris),
    do: {:error, Error.new(:invalid_client_metadata, "client_name: 1 to 200 bytes")}

  defp registration(c, secret) do
    base = %{
      "client_id" => c.client_id,
      "client_id_issued_at" => DateTime.to_unix(c.inserted_at),
      "client_name" => c.name,
      "redirect_uris" => c.redirect_uris,
      "application_type" => c.application_type,
      "grant_types" => ["authorization_code", "refresh_token"],
      "response_types" => ["code"],
      "token_endpoint_auth_method" => c.token_endpoint_auth_method
    }

    if secret,
      do: Map.merge(base, %{"client_secret" => secret, "client_secret_expires_at" => 0}),
      else: base
  end

  # registered clients nobody used for 90 days (and that hold no code or grant) are dropped
  defp sweep_dcr do
    cutoff = DateTime.add(DateTime.utc_now(), -@dcr_idle)

    from(c in Client,
      as: :c,
      where: c.kind == :dcr and coalesce(c.last_used_at, c.inserted_at) < ^cutoff,
      where: not exists(from(g in Grant, where: g.client_id == parent_as(:c).id, select: 1)),
      where: not exists(from(x in Code, where: x.client_id == parent_as(:c).id, select: 1))
    )
    |> Repo.delete_all()
  end

  @doc """
  The live grants (connected apps) of org `org_id`, newest first, `limit`/`after` paged; opts `member_id` (one
  member's), `limit`, `after`. Rows are the current generation of each family, `client` preloaded.
  """
  @spec grants(String.t(), keyword()) ::
          {:ok, {[Grant.t()], String.t() | nil}} | {:error, Error.t()}
  def grants(org_id, opts) do
    q =
      from(g in Grant,
        where: g.org_id == ^org_id and is_nil(g.revoked_at) and g.expires_at > ^DateTime.utc_now()
      )

    q = if opts[:member_id], do: where(q, [g], g.member_id == ^opts[:member_id]), else: q

    with {:ok, {rows, next}} <-
           Page.query(q, [desc: :inserted_at, desc: :id], opts[:limit], opts[:after]),
         do: {:ok, {Repo.preload(rows, :client), next}}
  end

  @doc "The live grant of family `family_id` in `org_id` (`client` preloaded), or `not_found`."
  @spec grant(String.t(), String.t()) :: {:ok, Grant.t()} | {:error, Error.t()}
  def grant(org_id, family_id) do
    with {:ok, _} <- Ket.ID.decode(family_id, "aut"),
         %Grant{} = g <-
           Repo.one(
             from(g in Grant,
               where: g.org_id == ^org_id and g.family_id == ^family_id and is_nil(g.revoked_at),
               limit: 1
             )
           ) do
      {:ok, Repo.preload(g, :client)}
    else
      _ -> {:error, Error.new(:not_found, "no such connected app")}
    end
  end

  @doc "A grant as `oauth.grants_*` answers it: its id is the family's."
  @spec render(Grant.t()) :: map()
  def render(%Grant{} = g),
    do: %{
      id: g.family_id,
      member_id: g.member_id,
      client: client_view(g.client),
      scopes: g.scopes,
      restrictions: %{
        project_ids: g.restrictions["project_ids"] || [],
        env_ids: g.restrictions["env_ids"] || [],
        read_only: g.restrictions["read_only"] == true
      },
      last_used_at: g.last_used_at,
      expires_at: g.expires_at,
      created_at: created_at(g.family_id)
    }

  # the family id is a UUIDv7: its first 48 bits are the first grant's creation time
  defp created_at(id) do
    {:ok, <<ms::48, _::80>>} = Ket.ID.decode(id, "aut")
    DateTime.from_unix!(ms * 1000, :microsecond)
  end

  # -- helpers ------------------------------------------------------------------------------------------------------

  defp with_query(uri, params) do
    query = params |> Enum.reject(fn {_, v} -> is_nil(v) end) |> URI.encode_query()
    uri |> URI.parse() |> URI.append_query(query) |> URI.to_string()
  end

  defp random(n), do: :crypto.strong_rand_bytes(n) |> Base.url_encode64(padding: false)

  defp hash(raw), do: :crypto.hash(:sha256, raw)
end
