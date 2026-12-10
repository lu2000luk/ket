defmodule Ket.Accounts.SSO do
  @moduledoc """
  Org single sign-on (08 §9.3, #126): OIDC connections, verified domains, JIT provisioning and enforced SSO.
  The OpenID Connect protocol work is `Ket.Accounts.OIDC`; the browser routes are `KetWeb.Session`.

  Connections (`sso_connections`): `config` holds `issuer`, `client_id`, `scopes` (default `openid email
  profile`), `token_auth` (`client_secret_basic` default, `client_secret_post`), the claim names (`email_claim`
  `email`, `name_claim` `name`, `groups_claim`), `role_map` (`%{group => org role}`, never `owner`: on every SSO
  sign-in the member gets the highest mapped role of its groups), `require_email_verified` (default true) and
  `allowed_domains` (empty: any). The client secret is a `Ket.Vault` envelope (AAD `"ket-sso:<id>"`), never
  returned. `jit_enabled` creates unknown members on first sign-in with `default_role`; `enforced` makes the org
  refuse password sign-in and password sessions of its members (`gate/3`), org owners exempt as break-glass
  (each such sign-in is audited `auth.sso_bypass`). An SSO session counts as SSO (and as the 2FA of
  `require_2fa`) only in the org whose connection signed it in; other orgs treat it as a password session.

  Sign-in: `start/2` discovers the IdP and answers its authorization URL plus a sealed state (state, nonce, PKCE
  verifier, connection, `next`; encrypted with the secret key base, 10 min) for a short cookie; `finish/3` checks
  the state, exchanges the code, validates the ID token and finds or provisions the member:

  - a member with that email in the org signs in (not an owner with 2FA through a connection with
    `require_email_verified: false`);
  - a member with that email outside the org joins it only when the email's domain is verified for the org
    (a connection cannot take over another org's member by asserting its email);
  - no member: created when `jit_enabled`, else `sso_no_account`.
  The email must be verified by the IdP (`email_verified`) unless the connection sets
  `require_email_verified: false`.

  Verified domains (`verified_domains`): `add_domain/2` gives a token; `verify_domain/2` looks for the DNS TXT
  record `ket-verification=<token>` on the domain (`config :ket, Ket.Accounts.SSO, dns: fun` in tests). A verified
  domain lets the login page find the org's SSO from an email (`discover/1`).
  """
  import Ecto.Query

  alias Ket.Accounts.{OIDC, TwoFactor}
  alias Ket.Accounts.SSO.{Connection, Domain}
  alias Ket.{Error, Repo, Tenancy}
  alias Ket.Repo.Page

  @state_ttl 600
  @salt "ket.sso.state.v1"
  @roles ~w(admin member viewer)
  @rank %{"viewer" => 0, "member" => 1, "admin" => 2}
  @config_keys ~w(issuer client_id scopes token_auth email_claim name_claim groups_claim role_map
    require_email_verified allowed_domains)a

  # -- connections -------------------------------------------------------------------------------------------------

  @doc "The org's connections, oldest first, paged."
  @spec list(String.t(), pos_integer() | nil, String.t() | nil) ::
          {:ok, Page.page()} | {:error, Error.t()}
  def list(org_id, limit, cursor),
    do:
      Page.query(
        from(c in Connection, where: c.org_id == ^org_id),
        [asc: :inserted_at, asc: :id],
        limit,
        cursor
      )

  @doc "One connection of the org."
  @spec get(String.t(), String.t()) :: {:ok, Connection.t()} | {:error, Error.t()}
  def get(org_id, id) do
    case Ket.ID.decode(id, "sso") != :error &&
           Repo.one(from(c in Connection, where: c.id == ^id and c.org_id == ^org_id)) do
      %Connection{} = c -> {:ok, c}
      _ -> {:error, Error.new(:not_found, "no such SSO connection")}
    end
  end

  @doc """
  Creates an OIDC connection. Attrs (atom keys): `name`, `issuer`, `client_id`, `client_secret`, the other
  `config` keys, `jit_enabled`, `default_role`, `enforced`, `enabled`.
  """
  @spec create(String.t(), map()) :: {:ok, Connection.t()} | {:error, Error.t()}
  def create(org_id, attrs) do
    id = Ket.ID.generate("sso")

    with {:ok, config} <- config(%{}, attrs),
         :ok <- require_config(config),
         {:ok, role} <- role(attrs[:default_role] || "member"),
         {:ok, env, kid} <- seal(id, attrs[:client_secret]) do
      %Connection{
        id: id,
        org_id: org_id,
        name: attrs[:name] || host(config["issuer"]),
        protocol: :oidc,
        config: config,
        secret_enc: env,
        secret_kid: kid,
        jit_enabled: Map.get(attrs, :jit_enabled, true) != false,
        default_role: role,
        enforced: attrs[:enforced] == true,
        enabled: Map.get(attrs, :enabled, true) != false
      }
      |> Repo.insert()
      |> changeset_error()
    end
  end

  @doc "Updates a connection (a given `client_secret` replaces the stored one). `{:ok, {old, new}}`."
  @spec update(String.t(), String.t(), map()) ::
          {:ok, {Connection.t(), Connection.t()}} | {:error, Error.t()}
  def update(org_id, id, attrs) do
    with {:ok, c} <- get(org_id, id),
         {:ok, config} <- config(c.config, attrs),
         :ok <- require_config(config),
         {:ok, role} <- role(attrs[:default_role] || c.default_role),
         {:ok, secret} <- maybe_seal(c.id, attrs[:client_secret]) do
      changes =
        attrs
        |> Map.take([:name, :jit_enabled, :enforced, :enabled])
        |> Enum.reject(fn {_k, v} -> is_nil(v) end)
        |> Map.new()
        |> Map.merge(%{config: config, default_role: role})
        |> Map.merge(secret)

      with {:ok, new} <- c |> Ecto.Changeset.change(changes) |> Repo.update() |> changeset_error(),
           do: {:ok, {c, new}}
    end
  end

  @doc "Deletes a connection; members it created keep their accounts (and can be given a password)."
  @spec delete(String.t(), String.t()) :: {:ok, Connection.t()} | {:error, Error.t()}
  def delete(org_id, id) do
    with {:ok, c} <- get(org_id, id), do: Repo.delete(c) |> changeset_error()
  end

  @doc "Checks a connection's IdP: discovery, and that its endpoints answer. `%{ok, error, issuer, endpoints}`."
  @spec test(String.t(), String.t()) :: {:ok, map()} | {:error, Error.t()}
  def test(org_id, id) do
    with {:ok, c} <- get(org_id, id) do
      case OIDC.discover(c.config["issuer"]) do
        {:ok, meta} ->
          {:ok,
           %{
             ok: true,
             error: nil,
             issuer: meta["issuer"],
             authorization_endpoint: meta["authorization_endpoint"],
             token_endpoint: meta["token_endpoint"],
             jwks_uri: meta["jwks_uri"]
           }}

        {:error, why} ->
          {:ok,
           %{
             ok: false,
             error: why,
             issuer: c.config["issuer"],
             authorization_endpoint: nil,
             token_endpoint: nil,
             jwks_uri: nil
           }}
      end
    end
  end

  @doc "Whether the org has an enabled connection that enforces SSO."
  @spec enforced?(String.t()) :: boolean()
  def enforced?(org_id),
    do:
      Repo.exists?(from(c in Connection, where: c.org_id == ^org_id and c.enabled and c.enforced))

  @doc "Whether any enabled connection exists (the login page shows the SSO button)."
  @spec any?() :: boolean()
  def any?, do: Repo.exists?(from(c in Connection, where: c.enabled))

  defp config(current, attrs) do
    # nil = not given (an Op input struct carries every key); [] or %{} clears a list or map
    # a `v = Map.get(...)` filter would also drop `false` (require_email_verified: false)
    given =
      for k <- @config_keys,
          Map.get(attrs, k) != nil,
          into: %{},
          do: {Atom.to_string(k), Map.get(attrs, k)}

    merged = Map.merge(current, given)

    with :ok <- check_issuer(merged["issuer"]),
         :ok <- check_role_map(merged["role_map"]) do
      {:ok, merged}
    end
  end

  defp require_config(%{"issuer" => i, "client_id" => c}) when is_binary(i) and is_binary(c),
    do: :ok

  defp require_config(_),
    do: {:error, Error.new(:invalid_input, "issuer and client_id are required")}

  defp check_issuer(nil), do: :ok

  defp check_issuer(url) do
    case URI.new(url) do
      {:ok, %URI{scheme: "https", host: h}} when is_binary(h) and h != "" -> :ok
      # a local IdP during setup (Keycloak on the same network) may be plain http
      {:ok, %URI{scheme: "http", host: h}} when is_binary(h) and h != "" -> :ok
      _ -> {:error, Error.new(:invalid_input, "issuer must be an http(s) URL")}
    end
  end

  defp check_role_map(nil), do: :ok

  defp check_role_map(map) when is_map(map) do
    if Enum.all?(map, fn {k, v} -> is_binary(k) and v in @roles end),
      do: :ok,
      else:
        {:error,
         Error.new(:invalid_input, "role_map values must be one of #{Enum.join(@roles, ", ")}")}
  end

  defp check_role_map(_), do: {:error, Error.new(:invalid_input, "role_map must be an object")}

  defp role(r) when r in @roles, do: {:ok, r}

  defp role(_),
    do:
      {:error,
       Error.new(:invalid_input, "default_role must be one of #{Enum.join(@roles, ", ")}")}

  defp seal(_id, nil), do: {:ok, nil, nil}

  defp seal(id, secret) when is_binary(secret) and byte_size(secret) in 1..2048 do
    case Ket.Vault.encrypt(secret, aad(id)) do
      {:ok, env, kid} ->
        {:ok, env, kid}

      {:error, _} ->
        {:error, Error.new(:unavailable, "no encryption key configured (KET_ENCRYPTION_KEYS)")}
    end
  end

  defp seal(_id, _secret),
    do: {:error, Error.new(:invalid_input, "client_secret must be 1 to 2048 characters")}

  defp maybe_seal(_id, nil), do: {:ok, %{}}

  defp maybe_seal(id, secret) do
    with {:ok, env, kid} <- seal(id, secret), do: {:ok, %{secret_enc: env, secret_kid: kid}}
  end

  defp client_secret(%Connection{secret_enc: nil}), do: {:ok, nil}

  defp client_secret(%Connection{id: id, secret_enc: env}) do
    case Ket.Vault.decrypt(env, aad(id)) do
      {:ok, s} -> {:ok, s}
      {:error, _} -> {:error, Error.new(:unavailable, "the client secret cannot be decrypted")}
    end
  end

  defp aad(id), do: "ket-sso:" <> id

  defp host(url), do: (url && URI.parse(url).host) || "SSO"

  # -- verified domains --------------------------------------------------------------------------------------------

  @doc "The org's domains, by name."
  @spec list_domains(String.t()) :: [Domain.t()]
  def list_domains(org_id),
    do: Repo.all(from(d in Domain, where: d.org_id == ^org_id, order_by: [asc: d.domain]))

  @doc "Claims a domain for the org: an unverified row with its token. `conflict` when any org has it."
  @spec add_domain(String.t(), String.t()) :: {:ok, Domain.t()} | {:error, Error.t()}
  def add_domain(org_id, domain) when is_binary(domain) do
    domain = domain |> String.trim() |> String.downcase() |> String.trim_trailing(".")

    if domain =~ ~r/\A(?=.{1,253}\z)([a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z]{2,63}\z/ do
      %Domain{
        org_id: org_id,
        domain: domain,
        token: Base.url_encode64(:crypto.strong_rand_bytes(18), padding: false)
      }
      |> Ecto.Changeset.change()
      |> Ecto.Changeset.unique_constraint(:domain, message: "is claimed already")
      |> Repo.insert()
      |> changeset_error()
    else
      {:error, Error.new(:invalid_input, "expected a domain name such as acme.com")}
    end
  end

  @doc "One domain of the org."
  @spec get_domain(String.t(), String.t()) :: {:ok, Domain.t()} | {:error, Error.t()}
  def get_domain(org_id, id) do
    case Ket.ID.decode(id, "dom") != :error &&
           Repo.one(from(d in Domain, where: d.id == ^id and d.org_id == ^org_id)) do
      %Domain{} = d -> {:ok, d}
      _ -> {:error, Error.new(:not_found, "no such domain")}
    end
  end

  @doc "The TXT record value that verifies a domain."
  @spec txt_record(Domain.t()) :: String.t()
  def txt_record(%Domain{token: t}), do: "ket-verification=" <> t

  @doc "Looks up the domain's TXT records; sets `verified_at` when the token is there. Always stamps `checked_at`."
  @spec verify_domain(String.t(), String.t()) :: {:ok, Domain.t()} | {:error, Error.t()}
  def verify_domain(org_id, id) do
    with {:ok, d} <- get_domain(org_id, id) do
      now = DateTime.utc_now()
      found? = txt_record(d) in txt(d.domain)

      changes =
        if found?,
          do: [checked_at: now, verified_at: d.verified_at || now],
          else: [checked_at: now, verified_at: nil]

      d |> Ecto.Changeset.change(changes) |> Repo.update() |> changeset_error()
    end
  end

  @doc "Removes a domain claim."
  @spec delete_domain(String.t(), String.t()) :: {:ok, Domain.t()} | {:error, Error.t()}
  def delete_domain(org_id, id) do
    with {:ok, d} <- get_domain(org_id, id), do: Repo.delete(d) |> changeset_error()
  end

  defp txt(domain) do
    case Keyword.get(Application.get_env(:ket, __MODULE__, []), :dns) do
      fun when is_function(fun, 1) ->
        fun.(domain)

      nil ->
        domain
        |> String.to_charlist()
        |> :inet_res.lookup(:in, :txt, timeout: 5_000)
        |> Enum.map(fn parts -> Enum.map_join(parts, &to_string/1) end)
    end
  end

  defp verified_org?(org_id, domain),
    do:
      Repo.exists?(
        from(d in Domain,
          where: d.org_id == ^org_id and d.domain == ^domain and not is_nil(d.verified_at)
        )
      )

  # -- sign-in -----------------------------------------------------------------------------------------------------

  @doc """
  The org whose SSO an email should use: its domain is verified for an org with an enabled connection.
  `{:ok, %{org_slug, connection}}` or `:none`.
  """
  @spec discover(String.t()) :: {:ok, map()} | :none
  def discover(email) when is_binary(email) do
    with [_, domain] <- String.split(String.downcase(String.trim(email)), "@"),
         %{org_id: org_id} <-
           Repo.one(from(d in Domain, where: d.domain == ^domain and not is_nil(d.verified_at))),
         %Connection{} = c <- first_enabled(org_id),
         %{slug: slug} <- Tenancy.get_org(org_id) do
      {:ok, %{org_slug: slug, connection: c.name}}
    else
      _ -> :none
    end
  end

  def discover(_email), do: :none

  defp first_enabled(org_id),
    do:
      Repo.one(
        from(c in Connection,
          where: c.org_id == ^org_id and c.enabled and c.protocol == :oidc,
          order_by: [asc: c.inserted_at, asc: c.id],
          limit: 1
        )
      )

  @doc """
  Starts a sign-in at the org `slug` (its first enabled OIDC connection, or `connection_id`). `opts`:
  `redirect_uri` (required), `next` (a relative path), `login_hint`, `connection_id`.
  `{:ok, authorize_url, sealed_state}`.
  """
  @spec start(String.t(), keyword()) :: {:ok, String.t(), String.t()} | {:error, Error.t()}
  def start(slug, opts) do
    with %{id: org_id} <- Tenancy.get_org_by_slug(slug) || no_sso(),
         %Connection{} = c <- pick(org_id, opts[:connection_id]) || no_sso(),
         {:ok, meta} <- OIDC.discover(c.config["issuer"]) |> idp_error() do
      {verifier, challenge} = OIDC.pkce()
      state = rand()
      nonce = rand()

      url =
        OIDC.authorize_url(meta, %{
          "client_id" => c.config["client_id"],
          "redirect_uri" => opts[:redirect_uri],
          "scope" => c.config["scopes"] || "openid email profile",
          "state" => state,
          "nonce" => nonce,
          "code_challenge" => challenge,
          "login_hint" => opts[:login_hint]
        })

      sealed =
        Plug.Crypto.encrypt(
          key_base(),
          @salt,
          %{s: state, n: nonce, v: verifier, c: c.id, next: safe_next(opts[:next])},
          max_age: @state_ttl
        )

      {:ok, url, sealed}
    end
  end

  defp pick(org_id, nil), do: first_enabled(org_id)

  defp pick(org_id, id) do
    case get(org_id, id) do
      {:ok, %Connection{enabled: true, protocol: :oidc} = c} -> c
      _ -> nil
    end
  end

  defp no_sso, do: {:error, Error.new(:not_found, "this organization has no single sign-on")}

  @doc """
  Finishes a sign-in from the IdP's redirect: `params` (`code`, `state`, or `error`), the sealed state of
  `start/2` (from the cookie) and the same `redirect_uri`. `{:ok, member, %{next, connection}}`; errors carry a
  code the login page explains (`sso_failed`, `sso_no_account`, `sso_email_unverified`, `sso_domain_not_allowed`).
  """
  @spec finish(map(), String.t() | nil, String.t()) ::
          {:ok, struct(), map()} | {:error, Error.t()}
  def finish(params, sealed, redirect_uri) do
    with {:ok, st} <- open_state(sealed),
         :ok <- idp_answer(params),
         true <-
           (is_binary(params["state"]) and Plug.Crypto.secure_compare(params["state"], st.s)) ||
             failed("the sign-in state does not match; start again"),
         {:ok, c} <- live_connection(st.c),
         {:ok, secret} <- client_secret(c),
         {:ok, meta} <- OIDC.discover(c.config["issuer"]) |> idp_error(),
         {:ok, claims} <-
           OIDC.exchange(
             meta,
             Map.merge(c.config, %{"client_secret" => secret, "redirect_uri" => redirect_uri}),
             params["code"] || "",
             %{verifier: st.v, nonce: st.n}
           )
           |> idp_error(),
         {:ok, member} <- provision(c, claims) do
      Repo.update_all(from(x in Connection, where: x.id == ^c.id),
        set: [last_login_at: DateTime.utc_now()]
      )

      {:ok, member, %{next: st.next, connection: c}}
    end
  end

  defp open_state(sealed) when is_binary(sealed) do
    case Plug.Crypto.decrypt(key_base(), @salt, sealed, max_age: @state_ttl) do
      {:ok, %{s: _, n: _, v: _, c: _} = st} -> {:ok, st}
      _ -> failed("the sign-in took too long or was started in another browser; start again")
    end
  end

  defp open_state(_), do: failed("the sign-in was started in another browser; start again")

  defp idp_answer(%{"error" => e} = p) when is_binary(e),
    do:
      failed(
        "the identity provider answered #{e}" <>
          if(p["error_description"], do: ": #{p["error_description"]}", else: "")
      )

  defp idp_answer(%{"code" => c}) when is_binary(c) and c != "", do: :ok
  defp idp_answer(_), do: failed("the identity provider sent no code")

  defp live_connection(id) do
    case Repo.get(Connection, id) do
      %Connection{enabled: true} = c -> {:ok, c}
      _ -> failed("this SSO connection was removed or turned off")
    end
  end

  defp idp_error({:ok, _} = ok), do: ok
  defp idp_error({:error, why}) when is_binary(why), do: failed(why)

  defp failed(message), do: {:error, Error.new(:sso_failed, message)}

  # the member of the claims: see the moduledoc for the rules
  defp provision(c, claims) do
    cfg = c.config
    email = claims[cfg["email_claim"] || "email"]

    verified? =
      claims["email_verified"] in [true, "true"] or cfg["require_email_verified"] == false

    with true <-
           (is_binary(email) and email =~ ~r/\A[^@\s]+@[^@\s]+\z/) ||
             {:error, Error.new(:sso_failed, "the identity provider sent no email")},
         true <-
           verified? ||
             {:error,
              Error.new(:sso_email_unverified, "the identity provider has not verified #{email}")},
         domain = email |> String.split("@") |> List.last() |> String.downcase(),
         true <-
           domain_allowed?(cfg["allowed_domains"], domain) ||
             {:error,
              Error.new(
                :sso_domain_not_allowed,
                "#{domain} may not sign in through this connection"
              )},
         {:ok, member} <- member_for(c, email, domain, claims) do
      map_role(c, member, claims)
      {:ok, member}
    end
  end

  defp domain_allowed?(list, domain) when is_list(list) and list != [],
    do: domain in Enum.map(list, &String.downcase/1)

  defp domain_allowed?(_list, _domain), do: true

  defp member_for(c, email, domain, claims) do
    case Tenancy.member_by_email(email) do
      nil ->
        jit(c, email, claims)

      member ->
        cond do
          Tenancy.membership(c.org_id, member.id) != nil ->
            linkable(c, member)

          verified_org?(c.org_id, domain) ->
            join(c, member)

          true ->
            {:error,
             Error.new(
               :sso_no_account,
               "#{email} has a Ket account outside this organization; verify #{domain} for it first"
             )}
        end
    end
  end

  # an unverified email claim must not stand in for an owner's own second factor
  defp linkable(%{config: %{"require_email_verified" => false}} = c, member) do
    if owner?(c.org_id, member.id) and TwoFactor.enabled?(member),
      do:
        {:error,
         Error.new(
           :sso_email_unverified,
           "an owner with two-factor sign-in needs a connection that requires verified emails"
         )},
      else: {:ok, member}
  end

  defp linkable(_c, member), do: {:ok, member}

  defp jit(%{jit_enabled: false}, email, _claims),
    do:
      {:error,
       Error.new(
         :sso_no_account,
         "#{email} has no account in this organization; ask an admin to invite you"
       )}

  defp jit(c, email, claims) do
    name = claims[c.config["name_claim"] || "name"]

    name =
      if is_binary(name) and name != "",
        do: String.slice(name, 0, 200),
        else: email |> String.split("@") |> hd()

    Repo.transact(fn ->
      with {:ok, m} <- Tenancy.create_member(%{email: email, name: name}) |> changeset_error(),
           {:ok, _} <- Tenancy.put_membership(c.org_id, m.id, c.default_role) |> changeset_error(),
           {:ok, _} <- audit(c, m, "members.jit", %{"role" => c.default_role}) do
        {:ok, m}
      end
    end)
  end

  defp join(c, member) do
    Repo.transact(fn ->
      with {:ok, _} <-
             Tenancy.put_membership(c.org_id, member.id, c.default_role) |> changeset_error(),
           {:ok, _} <- audit(c, member, "members.jit", %{"role" => c.default_role}),
           do: {:ok, member}
    end)
  end

  # role_map: the best role of the member's IdP groups; an owner keeps its role
  defp map_role(%{config: %{"role_map" => map}} = c, member, claims) when map_size(map) > 0 do
    groups = List.wrap(claims[c.config["groups_claim"] || "groups"])
    roles = for g <- groups, is_binary(g), r = map[g], r != nil, do: r

    with [_ | _] <- roles,
         best = Enum.max_by(roles, &@rank[&1]),
         %{role: current} when current not in ["owner", best] <-
           Tenancy.membership(c.org_id, member.id) do
      Tenancy.put_membership(c.org_id, member.id, best)
      audit(c, member, "members.sso_role", %{"role" => [current, best]})
    end

    :ok
  end

  defp map_role(_c, _member, _claims), do: :ok

  defp audit(c, member, op, changes) do
    Ket.Audit.record(%{
      org_id: c.org_id,
      actor_kind: "system",
      actor_id: c.id,
      via: "sso",
      op: op,
      resource_type: "members",
      resource_id: member.id,
      changes: changes
    })
    |> changeset_error()
  end

  # -- gates -------------------------------------------------------------------------------------------------------

  @doc """
  Whether a member may act in an org with a session of `auth_method`: `:ok`, `{:error, sso_required}` (the org
  enforces SSO, the session is not an SSO one and the member is not an org owner) or `{:error,
  two_factor_required}` (the org requires 2FA and the member has none; an SSO session counts as the IdP's).
  """
  @spec gate(struct(), String.t() | nil, String.t() | nil) :: :ok | {:error, Error.t()}
  def gate(_member, _auth_method, nil), do: :ok

  def gate(member, auth_method, org_id) do
    org = Tenancy.get_org(org_id)

    cond do
      org == nil ->
        :ok

      auth_method != "sso" and enforced?(org_id) and not owner?(org_id, member.id) ->
        {:error,
         Error.new(:sso_required, "#{org.name} requires single sign-on", %{org_slug: org.slug})}

      auth_method != "sso" and TwoFactor.require_2fa?(org) and not TwoFactor.enabled?(member) ->
        {:error,
         Error.new(
           :two_factor_required,
           "#{org.name} requires two-factor sign-in: turn it on in your account security settings",
           %{org_slug: org.slug}
         )}

      true ->
        :ok
    end
  end

  @doc """
  Password sign-in check: `{:error, sso_required}` when one of the member's orgs enforces SSO and the member is
  not its owner; an owner passes and the bypass is audited in that org (`auth.sso_bypass`).
  """
  @spec password_allowed(struct(), map()) :: :ok | {:error, Error.t()}
  def password_allowed(member, meta) do
    orgs = Tenancy.member_orgs(member.id)
    enforcing = for {o, role} <- orgs, enforced?(o.id), do: {o, role}

    case Enum.find(enforcing, fn {_o, role} -> role != "owner" end) do
      {o, _} ->
        {:error,
         Error.new(:sso_required, "#{o.name} requires single sign-on", %{org_slug: o.slug})}

      nil ->
        for {o, _} <- enforcing do
          Ket.Audit.record(%{
            org_id: o.id,
            actor_kind: "member",
            actor_id: member.id,
            via: "dashboard",
            op: "auth.sso_bypass",
            resource_type: "members",
            resource_id: member.id,
            changes: %{"ip" => meta[:ip]}
          })
        end

        :ok
    end
  end

  defp owner?(org_id, member_id),
    do: match?(%{role: "owner"}, Tenancy.membership(org_id, member_id))

  # -- helpers -----------------------------------------------------------------------------------------------------

  # browsers drop tab/newline and read `\` as `/`, so `/\t/evil` would leave the site: refuse any control,
  # space or backslash
  defp safe_next("/" <> rest = path) do
    if String.starts_with?(rest, "/") or path =~ ~r/[\x00-\x20\x7f\\]/ or
         URI.parse(path).host != nil,
       do: "/",
       else: String.slice(path, 0, 2_000)
  end

  defp safe_next(_), do: "/"

  defp rand, do: Base.url_encode64(:crypto.strong_rand_bytes(24), padding: false)

  defp changeset_error({:ok, _} = ok), do: ok
  defp changeset_error({:error, %Error{}} = e), do: e
  defp changeset_error({:error, %Ecto.Changeset{} = cs}), do: {:error, Error.from_changeset(cs)}

  defp key_base,
    do:
      Application.get_env(:ket, :boot, [])[:secret_key_base] ||
        "ket-dev-sso-state-key-base-not-for-production"
end
