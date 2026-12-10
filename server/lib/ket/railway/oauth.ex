defmodule Ket.Railway.OAuth do
  @moduledoc """
  Sign in with Railway (27 §16 idea 12, #574): the connect flow's OAuth alternative to pasting a token, shown only
  when the admin registered a Railway OAuth app.

  - **Client** (`configure/1`, `client/0`): the app's `client_id`, its `client_secret` sealed with `Ket.Vault`
    (instance setting `railway.oauth_client`; the secret is never returned) and the `scopes` (default `openid
    email offline_access workspace:viewer project:member`; `offline_access` with `prompt=consent` gives a refresh
    token **[verify the scopes metrics, logs and service updates need]**). The redirect URI to register is
    `KET_PUBLIC_URL` + `/oauth/railway/callback`.
  - **Flow**: `start/2` reads Railway's discovery document (`<API origin>/oauth/.well-known/openid-configuration`,
    the API origin of `KET_RAILWAY_API_URL`) and returns the authorization URL with a random `state` (stored hashed
    for 10 minutes with the admin and org, instance setting `railway.oauth_pending`) and a PKCE S256 challenge.
    `complete/2` takes the `state` once, exchanges the `code` (client secret basic, the PKCE verifier) at the
    token endpoint (on the API's host only), runs the token check (an OAuth token answers like an account token)
    and stores the connection through `Ket.Railway.connect/4` with `oauth: true`, the expiry and the refresh token.
    The ID token is not used (Ket signs nobody in with it), so it is not validated.
  - **Refresh**: `refresh_due/1` (`Ket.Railway.Jobs.OAuthRefresh`) renews access tokens that expire within 15
    minutes (Railway's live one hour) and keeps a rotated refresh token.

  HTTP goes through `Ket.Egress` with the Railway client's `allow_hosts`; tokens never reach a log or an error.
  """
  import Ecto.Query, only: [from: 2]

  require Logger

  alias Ket.Error
  alias Ket.Integrations
  alias Ket.Integrations.Integration
  alias Ket.Railway
  alias Ket.Railway.Client

  @client_key "railway.oauth_client"
  @pending_key "railway.oauth_pending"
  @aad "railway.oauth_client"
  @scopes ~w(openid email offline_access workspace:viewer project:member)
  @state_ttl_ms 600_000
  @max_pending 20
  @refresh_within_ms 900_000
  @timeout 15_000
  @callback_path "/oauth/railway/callback"

  # --- the client ---------------------------------------------------------------------------------------------------

  @doc "The redirect URI to register with the Railway OAuth app."
  @spec redirect_uri() :: String.t()
  def redirect_uri do
    base = Application.get_env(:ket, :boot, [])[:public_url] || "http://localhost:8080"
    String.trim_trailing(base, "/") <> @callback_path
  end

  @doc "The registered client as the Ops show it (no secret): `configured`, `client_id`, `scopes`, `redirect_uri`."
  @spec client() :: map()
  def client do
    c = Railway.setting(@client_key) || %{}

    %{
      configured: is_binary(c["client_id"]) and is_binary(c["secret_enc"]),
      client_id: c["client_id"],
      scopes: c["scopes"] || @scopes,
      redirect_uri: redirect_uri(),
      updated_at: c["updated_at"]
    }
  end

  @doc """
  Registers the Railway OAuth app: `client_id` (nil removes the app), `client_secret` (required with a new
  client id; absent keeps the stored one), `scopes`. `{:ok, {old_view, new_view}}`.
  """
  @spec configure(map()) :: {:ok, {map(), map()}} | {:error, Error.t()}
  def configure(attrs) do
    old = client()
    stored = Railway.setting(@client_key) || %{}

    if Map.has_key?(attrs, :client_id) and is_nil(attrs.client_id) do
      Railway.put_setting(@client_key, nil)
      {:ok, {old, client()}}
    else
      with {:ok, id} <- client_id(attrs[:client_id] || stored["client_id"]),
           {:ok, scopes} <- scopes(attrs[:scopes] || stored["scopes"] || @scopes),
           {:ok, sealed} <- seal(attrs[:client_secret], stored, id) do
        Railway.put_setting(@client_key, %{
          "client_id" => id,
          "secret_enc" => sealed,
          "scopes" => scopes,
          "updated_at" => DateTime.to_iso8601(DateTime.utc_now())
        })

        {:ok, {old, client()}}
      end
    end
  end

  defp client_id(id) when is_binary(id) and byte_size(id) in 1..256, do: {:ok, id}
  defp client_id(_id), do: invalid("client_id: the Railway OAuth app's client id")

  defp scopes(list) when is_list(list) and length(list) in 1..20 do
    if Enum.all?(list, &(is_binary(&1) and &1 =~ ~r/\A[a-z_]+(:[a-z_]+)?\z/)) and "openid" in list,
      do: {:ok, Enum.uniq(list)},
      else: invalid("scopes: Railway scope names, openid included")
  end

  defp scopes(_list), do: invalid("scopes: a list of Railway scope names")

  defp seal(nil, %{"secret_enc" => enc, "client_id" => id}, id) when is_binary(enc),
    do: {:ok, enc}

  defp seal(nil, _stored, _id), do: invalid("client_secret is required with a new client id")

  defp seal(secret, _stored, _id) when is_binary(secret) and byte_size(secret) in 1..2048 do
    case Ket.Vault.encrypt(secret, @aad) do
      {:ok, env, _kid} -> {:ok, Base.encode64(env)}
      {:error, _} -> {:error, Error.new(:unavailable, "the vault cannot seal the client secret")}
    end
  end

  defp seal(_secret, _stored, _id), do: invalid("client_secret: 1 to 2048 characters")

  defp credentials do
    with %{"client_id" => id, "secret_enc" => enc} = c <- Railway.setting(@client_key) || :none,
         {:ok, env} <- Base.decode64(enc),
         {:ok, secret} <- Ket.Vault.decrypt(env, @aad) do
      {:ok, %{id: id, secret: secret, scopes: c["scopes"] || @scopes}}
    else
      :none ->
        {:error,
         Error.new(
           :conflict,
           "Sign in with Railway is not set up: register the OAuth app first",
           %{
             reason: "not_configured"
           }
         )}

      _ ->
        {:error, Error.new(:unavailable, "the Railway OAuth client secret cannot be decrypted")}
    end
  end

  # --- the flow -----------------------------------------------------------------------------------------------------

  @doc """
  Starts one sign-in for member `actor_id` of org `org_id`: `{:ok, %{url, state, expires_at}}`. `opts`: `now` (ms),
  `env_id` (the Ket env for Ket's own metrics, as `railway.connect` takes it).
  """
  @spec start(String.t(), String.t(), keyword()) :: {:ok, map()} | {:error, Error.t()}
  def start(actor_id, org_id, opts \\ []) do
    now = Keyword.get_lazy(opts, :now, fn -> System.system_time(:millisecond) end)

    with {:ok, c} <- credentials(),
         {:ok, meta} <- discover() do
      state = Base.url_encode64(:crypto.strong_rand_bytes(24), padding: false)
      verifier = Base.url_encode64(:crypto.strong_rand_bytes(32), padding: false)
      challenge = Base.url_encode64(:crypto.hash(:sha256, verifier), padding: false)

      put_pending(
        hash(state),
        %{
          "verifier" => verifier,
          "actor" => actor_id,
          "org_id" => org_id,
          "env_id" => opts[:env_id],
          "expires_at" => now + @state_ttl_ms
        },
        now
      )

      query =
        URI.encode_query(%{
          "response_type" => "code",
          "client_id" => c.id,
          "redirect_uri" => redirect_uri(),
          "scope" => Enum.join(c.scopes, " "),
          "state" => state,
          "code_challenge" => challenge,
          "code_challenge_method" => "S256",
          "prompt" => "consent"
        })

      endpoint = meta["authorization_endpoint"]
      sep = if String.contains?(endpoint, "?"), do: "&", else: "?"

      {:ok,
       %{
         url: endpoint <> sep <> query,
         state: state,
         expires_at: iso(now + @state_ttl_ms)
       }}
    end
  end

  @doc "The member and org that started the sign-in of `state` (not consumed), or `not_found`."
  @spec pending(String.t(), integer()) :: {:ok, map()} | {:error, Error.t()}
  def pending(state, now \\ System.system_time(:millisecond)) do
    case is_binary(state) && Map.get(pending_map(), hash(state)) do
      %{"expires_at" => exp} = p when exp > now ->
        {:ok, p}

      _ ->
        {:error,
         Error.new(:not_found, "This Railway sign-in expired or was used: start it again")}
    end
  end

  @doc """
  Finishes the sign-in of `state` with `code`, for member `actor_id` (who must be the one who started it): takes
  the state once, exchanges the code, checks the token and stores the instance connection. `{:ok, install,
  changes, check}`.
  """
  @spec complete(String.t(), String.t(), String.t(), keyword()) ::
          {:ok, Integration.t(), map(), map()} | {:error, Error.t() | Ecto.Changeset.t()}
  def complete(state, code, actor_id, opts \\ []) do
    now = Keyword.get_lazy(opts, :now, fn -> System.system_time(:millisecond) end)

    with {:ok, p} <- pending(state, now),
         :ok <- same_actor(p, actor_id),
         :ok <- take_pending(hash(state)),
         {:ok, c} <- credentials(),
         {:ok, meta} <- discover(),
         {:ok, tokens} <-
           token(meta, c, %{
             "grant_type" => "authorization_code",
             "code" => code,
             "redirect_uri" => redirect_uri(),
             "code_verifier" => p["verifier"]
           }),
         {:ok, check} <- Railway.token_check(tokens.access),
         {:ok, i, changes} <-
           Railway.connect(
             %{org_id: p["org_id"]},
             %{token: tokens.access, env_id: p["env_id"]},
             check,
             actor_id
           ),
         {:ok, i} <- keep_tokens(i, tokens, now) do
      {:ok, i, Map.put(changes, :oauth, [nil, true]), check}
    end
  end

  defp same_actor(%{"actor" => a}, a), do: :ok

  defp same_actor(_p, _actor),
    do: {:error, Error.new(:forbidden, "Another member started this Railway sign-in")}

  defp keep_tokens(i, tokens, now) do
    creds =
      if tokens.refresh, do: %{"refresh_token" => tokens.refresh}, else: %{"refresh_token" => nil}

    config = %{
      "oauth" => true,
      "token_expires_at" => tokens.expires_in && now + tokens.expires_in * 1000
    }

    with {:ok, i, _} <-
           Integrations.update(%{org_id: i.org_id}, i.id, %{config: config, credentials: creds}),
         do: {:ok, i}
  end

  # --- refresh ------------------------------------------------------------------------------------------------------

  @doc "Refreshes every OAuth `railway` install whose token expires within 15 minutes; the ids refreshed."
  @spec refresh_due(integer()) :: [String.t()]
  def refresh_due(now \\ System.system_time(:millisecond)) do
    from(i in Integration,
      where: i.kind == "railway" and is_nil(i.deleted_at) and i.enabled == true
    )
    |> Ket.Repo.all()
    |> Enum.filter(&(&1.config["oauth"] == true and due?(&1.config["token_expires_at"], now)))
    |> Enum.flat_map(fn i ->
      case refresh(i, now) do
        {:ok, _} ->
          [i.id]

        {:error, e} ->
          Logger.warning("Railway OAuth refresh of #{i.id} failed: #{e.message}")
          []
      end
    end)
  end

  defp due?(exp, now), do: not is_integer(exp) or exp - now < @refresh_within_ms

  @doc "Renews the access token of OAuth install `i` with its refresh token. `{:ok, install}`."
  @spec refresh(Integration.t(), integer()) :: {:ok, Integration.t()} | {:error, Error.t()}
  def refresh(%Integration{} = i, now \\ System.system_time(:millisecond)) do
    with {:ok, inst} <- Integrations.resolved(i, nil),
         rt when is_binary(rt) <- inst.credentials["refresh_token"] || no_refresh(),
         {:ok, c} <- credentials(),
         {:ok, meta} <- discover(),
         {:ok, tokens} <-
           token(meta, c, %{"grant_type" => "refresh_token", "refresh_token" => rt}) do
      creds = %{"token" => tokens.access, "refresh_token" => tokens.refresh || rt}
      config = %{"token_expires_at" => tokens.expires_in && now + tokens.expires_in * 1000}

      with {:ok, i, _} <-
             Integrations.update(%{org_id: i.org_id}, i.id, %{config: config, credentials: creds}),
           do: {:ok, i}
    end
  end

  defp no_refresh,
    do:
      {:error,
       Error.new(:conflict, "No refresh token: sign in with Railway again", %{
         reason: "no_refresh_token"
       })}

  # --- HTTP ---------------------------------------------------------------------------------------------------------

  @doc false
  # Railway's OpenID discovery document; its token endpoint must be on the API's host
  def discover do
    api = URI.parse(Client.url())
    url = "#{api.scheme}://#{api.authority}/oauth/.well-known/openid-configuration"

    case http("GET", url, [{"accept", "application/json"}], "") do
      {:ok, %{"authorization_endpoint" => a, "token_endpoint" => t} = meta}
      when is_binary(a) and is_binary(t) ->
        if URI.parse(t).host == api.host,
          do: {:ok, meta},
          else: upstream("Railway's token endpoint is not on #{api.host}")

      {:ok, _} ->
        upstream("Railway's OAuth discovery lacks the authorization or token endpoint")

      {:error, _} = e ->
        e
    end
  end

  defp token(meta, c, form) do
    basic = Base.encode64(URI.encode_www_form(c.id) <> ":" <> URI.encode_www_form(c.secret))

    headers = [
      {"content-type", "application/x-www-form-urlencoded"},
      {"accept", "application/json"},
      {"authorization", "Basic " <> basic}
    ]

    case http("POST", meta["token_endpoint"], headers, URI.encode_query(form)) do
      {:ok, %{"access_token" => a} = body} when is_binary(a) ->
        {:ok,
         %{
           access: a,
           refresh: body["refresh_token"],
           expires_in: if(is_integer(body["expires_in"]), do: body["expires_in"])
         }}

      {:ok, %{"error" => e} = body} ->
        upstream(
          "Railway refused the sign-in: #{e} #{body["error_description"] || ""}"
          |> String.trim()
        )

      {:ok, _} ->
        upstream("Railway's token endpoint answered no access token")

      {:error, _} = e ->
        e
    end
  end

  defp http(method, url, headers, body) do
    opts = [
      timeout: @timeout,
      max_body: 1_048_576,
      overflow: :error,
      allow_hosts: Application.get_env(:ket, Ket.Railway, [])[:allow_hosts] || []
    ]

    case Ket.Egress.request(method, url, [{"user-agent", "ket"} | headers], body, opts) do
      {:ok, %{status: s, body: b}} when s in 200..299 or s in [400, 401] ->
        case Jason.decode(b) do
          {:ok, %{} = m} -> {:ok, m}
          _ -> upstream("Railway OAuth answered HTTP #{s} without JSON")
        end

      {:ok, %{status: s}} ->
        upstream("Railway OAuth answered HTTP #{s}")

      {:error, _} ->
        upstream("Railway OAuth is unreachable")
    end
  end

  # --- pending sign-ins ---------------------------------------------------------------------------------------------

  defp pending_map, do: Railway.setting(@pending_key) || %{}

  # at most 20 live ones; expired ones are dropped on every write
  defp put_pending(key, p, now) do
    live = for {k, v} <- pending_map(), v["expires_at"] > now, into: %{}, do: {k, v}

    live =
      live
      |> Enum.sort_by(fn {_, v} -> v["expires_at"] end, :desc)
      |> Enum.take(@max_pending - 1)
      |> Map.new()

    Railway.put_setting(@pending_key, Map.put(live, key, p))
  end

  defp take_pending(key) do
    map = pending_map()

    if Map.has_key?(map, key) do
      rest = Map.delete(map, key)
      Railway.put_setting(@pending_key, if(rest == %{}, do: nil, else: rest))
      :ok
    else
      {:error, Error.new(:not_found, "This Railway sign-in was already used")}
    end
  end

  defp hash(state), do: :crypto.hash(:sha256, state) |> Base.url_encode64(padding: false)

  defp invalid(msg), do: {:error, Error.new(:invalid_input, msg)}
  defp upstream(msg), do: {:error, Error.new(:upstream_error, msg)}
  defp iso(ms), do: ms |> DateTime.from_unix!(:millisecond) |> DateTime.to_iso8601()
end
