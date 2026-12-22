defmodule Ket.Accounts do
  @moduledoc """
  Dashboard sign-in and sessions (01 §4.4, 08 §2.8). Members, memberships and grants live in `Ket.Tenancy`.

  - `login/3`: email + password (Argon2id) → a session. The cookie value is 32 random bytes (base64url); the row
    keeps only its SHA-256 (`token_hash`). Sessions last `KET_SESSION_TTL_DAYS` (default 14 days) from sign-in; `last_seen_at` is written
    at most every 5 minutes.
  - `authenticate/1`: cookie value → `{session, member}` while the session is live and the member enabled. Every
    call reads the DB (one indexed lookup), so logout, revoke and disabling a member take effect at once.
    shortcut: no ETS session cache (01 §4.4 "60 s TTL"); add it with PubSub eviction when `/api/v1` load needs it.
  - CSRF (double submit, 01 §4.4): `csrf_token/1` is derived from the cookie value, so it needs no storage and only
    a page that can read `/api/v1/me` (same origin) learns it.
  - Sudo mode (08 §2.8): `reauth/3` stamps `sudo_at`; `sudo?/1` is true for 10 minutes after it (and after login).
  - `actor/2`: the `%Ket.Actor{kind: :member}` a session acts as in one org, for the REST layer.

  - Two-factor sign-in (#126, `Ket.Accounts.TwoFactor`): a member with 2FA signs in with the password plus `code`
    (TOTP) or `recovery_code` in `meta`; without either the answer is `totp_required`, a wrong one `invalid_totp`.
    Wrong codes count against the same limiter as wrong passwords (keyed `2fa:<email>`).
  - SSO (#126, `Ket.Accounts.SSO`): `sso_login/3` opens a session for a member the IdP signed in
    (`auth_method: "sso"`, no second factor here: the IdP owns it). Password sign-in is refused with `sso_required`
    when one of the member's orgs enforces SSO (owners exempt, audited).
  - `gate/3`: whether a session may act in an org (enforced SSO, required 2FA), checked per call by the REST layer.

  Magic links, OAuth logins and passkeys are later steps.
  """
  use Boundary,
    deps: [
      Ket.Actor,
      Ket.Audit,
      Ket.Authz,
      Ket.Config,
      Ket.Egress,
      Ket.Error,
      Ket.ID,
      Ket.Repo,
      Ket.Tenancy,
      Ket.Types.JSON,
      Ket.Vault
    ],
    exports: [SSO, SSO.Connection, SSO.Domain, TwoFactor]

  import Ecto.Query

  alias Ket.Accounts.{Limiter, Session, SSO, TwoFactor}
  alias Ket.{Actor, Error, Repo, Tenancy}

  @sudo_s 600
  @seen_s 300
  @min_password 12
  @max_password 1024

  @doc false
  def child_spec(opts), do: Limiter.child_spec(opts)

  @doc "How long a session and its cookie last from sign-in, in seconds (`KET_SESSION_TTL_DAYS`)."
  @spec session_ttl_s() :: pos_integer()
  def session_ttl_s, do: Ket.Config.setting(:session_ttl_days) * 86_400

  @doc """
  Signs in with email and password. `meta`: `ip` (rate limits, shown in the session list), `user_agent`.
  `{:ok, token, session, member}`; errors: `invalid_credentials` (unknown email, wrong password, disabled member,
  no password set — one answer for all), `totp_required`, `rate_limited`.
  """
  @spec login(String.t(), String.t(), map()) ::
          {:ok, String.t(), Session.t(), struct()} | {:error, Error.t()}
  def login(email, password, meta) when is_binary(email) and is_binary(password) do
    ip = meta[:ip] || "unknown"

    with {:ok, member} <- Limiter.check(ip, email, fn -> verify(email, password) end) |> wrap(),
         :ok <- second_factor(member, ip, meta),
         :ok <- SSO.password_allowed(member, meta) do
      {token, session} = open_session(member, "password", meta)
      {:ok, token, session, member}
    end
  end

  def login(_email, _password, _meta), do: {:error, invalid_credentials()}

  @doc """
  A session for a member the IdP of `org_id`'s connection signed in (`Ket.Accounts.SSO.finish/3`):
  `{:ok, token, session, member}`. Only `org_id` counts it as an SSO session.
  """
  @spec sso_login(struct(), String.t(), map()) ::
          {:ok, String.t(), Session.t(), struct()} | {:error, Error.t()}
  def sso_login(member, org_id, meta) do
    case Tenancy.enabled_member(member.id) do
      nil ->
        {:error, Error.new(:sso_no_account, "this account is disabled")}

      member ->
        {token, session} = open_session(member, "sso", Map.put(meta, :sso_org_id, org_id))
        {:ok, token, session, member}
    end
  end

  defp open_session(member, method, meta) do
    token = Base.url_encode64(:crypto.strong_rand_bytes(32), padding: false)
    now = now()
    # expired rows of this member go when it signs in again
    Repo.delete_all(from(s in Session, where: s.member_id == ^member.id and s.expires_at <= ^now))

    session =
      Repo.insert!(%Session{
        member_id: member.id,
        token_hash: hash(token),
        ip: meta[:ip],
        user_agent: meta[:user_agent] |> to_string() |> String.slice(0, 512),
        auth_method: method,
        sso_org_id: meta[:sso_org_id],
        sudo_at: now,
        last_seen_at: now,
        expires_at: DateTime.add(now, session_ttl_s())
      })

    {token, session}
  end

  @doc """
  Whether `session` may act in `org_id` (`Ket.Accounts.SSO.gate/3`): enforced SSO and required 2FA. `:ok` for a
  nil org (the call names none; authz refuses it later).
  """
  @spec gate(Session.t(), String.t() | nil) :: :ok | {:error, Error.t()}
  def gate(_session, nil), do: :ok

  def gate(%Session{} = s, org_id) do
    case Tenancy.enabled_member(s.member_id) do
      nil -> {:error, Error.new(:unauthenticated, "sign in first")}
      # an SSO session from another org's IdP meets neither this org's enforced SSO nor its 2FA rule
      member -> SSO.gate(member, sso_method(s, org_id), org_id)
    end
  end

  defp sso_method(%Session{auth_method: "sso", sso_org_id: org_id}, org_id), do: "sso"
  defp sso_method(_s, _org_id), do: "password"

  @doc "The live session and enabled member of a cookie value, or `:error`."
  @spec authenticate(String.t() | nil) :: {:ok, Session.t(), struct()} | :error
  def authenticate(token) when is_binary(token) and byte_size(token) in 40..64 do
    now = now()

    with %Session{} = s <- Repo.one(from(s in Session, where: s.token_hash == ^hash(token))),
         true <- DateTime.after?(s.expires_at, now),
         %{} = member <- Tenancy.enabled_member(s.member_id) do
      {:ok, touch(s, now), member}
    else
      _ -> :error
    end
  end

  def authenticate(_token), do: :error

  @doc "Ends the session of a cookie value (no error when it is already gone)."
  @spec logout(String.t() | nil) :: :ok
  def logout(token) when is_binary(token) do
    Repo.delete_all(from(s in Session, where: s.token_hash == ^hash(token)))
    :ok
  end

  def logout(_token), do: :ok

  @doc "The CSRF token for a cookie value (header `x-ket-csrf` on cookie-authenticated mutations)."
  @spec csrf_token(String.t()) :: String.t()
  def csrf_token(token),
    do: Base.url_encode64(:crypto.hash(:sha256, ["ket-csrf", 0, token]), padding: false)

  @doc "Constant-time check of an `x-ket-csrf` header value against the cookie value."
  @spec valid_csrf?(String.t(), String.t() | nil) :: boolean()
  def valid_csrf?(token, header) when is_binary(header),
    do: Plug.Crypto.secure_compare(csrf_token(token), header)

  def valid_csrf?(_token, _header), do: false

  @doc "Whether the session re-authenticated in the last 10 minutes (08 §2.8)."
  @spec sudo?(Session.t()) :: boolean()
  def sudo?(%Session{sudo_at: nil}), do: false
  def sudo?(%Session{sudo_at: at}), do: DateTime.diff(now(), at) < @sudo_s

  @doc "When sudo mode ends, or nil."
  def sudo_until(%Session{sudo_at: nil}), do: nil
  def sudo_until(%Session{sudo_at: at}), do: DateTime.add(at, @sudo_s)

  @doc "Re-authenticates `session` with the member's password: starts sudo mode."
  @spec reauth(Session.t(), String.t(), map()) :: {:ok, Session.t()} | {:error, Error.t()}
  def reauth(%Session{} = s, password, meta) when is_binary(password) do
    member = Tenancy.enabled_member(s.member_id)
    email = (member && member.email) || ""

    with {:ok, _} <-
           Limiter.check(meta[:ip] || "unknown", email, fn -> verify(email, password) end)
           |> wrap() do
      {:ok, s |> Ecto.Changeset.change(sudo_at: now()) |> Repo.update!()}
    end
  end

  def reauth(_s, _password, _meta), do: {:error, invalid_credentials()}

  @doc "The member's live sessions, newest first."
  @spec list_sessions(String.t()) :: [Session.t()]
  def list_sessions(member_id) do
    Repo.all(
      from(s in Session,
        where: s.member_id == ^member_id and s.expires_at > ^now(),
        order_by: [desc: s.inserted_at, desc: s.id]
      )
    )
  end

  @doc "Deletes one of the member's sessions; `not_found` for another member's or an unknown id."
  @spec revoke_session(String.t(), String.t()) :: :ok | {:error, Error.t()}
  def revoke_session(member_id, session_id) do
    with {:ok, id} <- Ecto.Type.cast(Session.__schema__(:type, :id), session_id),
         {1, _} <-
           Repo.delete_all(from(s in Session, where: s.id == ^id and s.member_id == ^member_id)) do
      :ok
    else
      _ -> {:error, Error.new(:not_found, "no such session")}
    end
  end

  @doc """
  Changes the member's password after checking the current one, and ends every other session of the member.
  New passwords are #{@min_password}..#{@max_password} characters.
  """
  @spec change_password(Session.t(), String.t(), String.t(), map()) :: :ok | {:error, Error.t()}
  def change_password(%Session{} = s, current, new, meta)
      when is_binary(current) and is_binary(new) do
    member = Tenancy.enabled_member(s.member_id)
    email = (member && member.email) || ""

    with :ok <- validate_password(new),
         {:ok, member} <-
           Limiter.check(meta[:ip] || "unknown", email, fn -> verify(email, current) end)
           |> wrap(),
         {:ok, _} <- Tenancy.update_member(member, %{password_hash: Argon2.hash_pwd_salt(new)}) do
      Repo.delete_all(from(x in Session, where: x.member_id == ^member.id and x.id != ^s.id))

      :ok
    end
  end

  def change_password(_s, _current, _new, _meta),
    do: {:error, Error.new(:invalid_input, "current_password and new_password are required")}

  @doc """
  `ket admin create <email>` (11 §9.1, the operator's way in on a fresh install): a member with `password`
  (#{@min_password}..#{@max_password} characters) who is `owner` of an org. Options: `:name` (default the email's
  local part), `:org` (a slug: that org, created when missing; default: the only org, or a new org `default` when
  there is none), `:project` (a project slug: that project of the org, created when missing with the
  `dev` and `prod` environments of `projects.create`), `:reset` (an enabled member with this email gets the new
  password and the owner role instead of a `conflict`). Ends the member's sessions on a reset. Audited as
  `admin.create` by actor `system`/`cli`. `{:ok, %{member: member, org: org, project: project | nil, created:
  boolean}}`.
  """
  @spec create_admin(String.t(), String.t(), keyword) :: {:ok, map()} | {:error, Error.t()}
  def create_admin(email, password, opts \\ []) when is_binary(email) and is_binary(password) do
    email = String.trim(email)

    with :ok <- validate_email(email),
         :ok <- validate_password(password) do
      # immediate on SQLite: the running server writes the same file from another process
      Repo.transact_write(fn -> admin_in_tx(email, password, opts) end)
    end
  end

  defp admin_in_tx(email, password, opts) do
    hash = Argon2.hash_pwd_salt(password)

    with {:ok, org} <- admin_org(opts[:org]),
         {:ok, member, created?} <- admin_member(email, hash, opts),
         {:ok, _} <- Tenancy.put_membership(org.id, member.id, "owner") |> changeset_error(),
         {:ok, project} <- admin_project(org, opts[:project]),
         {:ok, _} <- audit_admin(org, member, created?) do
      if not created?, do: Repo.delete_all(from(s in Session, where: s.member_id == ^member.id))
      {:ok, %{member: member, org: org, project: project, created: created?}}
    end
  end

  defp admin_member(email, hash, opts) do
    reset? = opts[:reset] == true

    case Tenancy.member_by_email(email) do
      nil ->
        name = opts[:name] || email |> String.split("@") |> hd()

        with {:ok, m} <-
               Tenancy.create_member(%{email: email, name: name, password_hash: hash})
               |> changeset_error(),
             do: {:ok, m, true}

      member when reset? ->
        with {:ok, m} <-
               Tenancy.update_member(member, %{password_hash: hash}) |> changeset_error(),
             do: {:ok, m, false}

      _member ->
        {:error,
         Error.new(
           :conflict,
           "a member with this email exists (pass --reset to set a new password)"
         )}
    end
  end

  defp admin_org(nil) do
    case Tenancy.list_orgs() do
      [] ->
        admin_org("default")

      [org] ->
        {:ok, org}

      _ ->
        {:error, Error.new(:invalid_input, "this install has several orgs: name one with --org")}
    end
  end

  defp admin_org(slug) when is_binary(slug) do
    case Tenancy.get_org_by_slug(slug) do
      nil -> Tenancy.create_org(%{slug: slug, name: slug}) |> changeset_error()
      org -> {:ok, org}
    end
  end

  defp admin_project(_org, nil), do: {:ok, nil}

  defp admin_project(org, slug) do
    case Tenancy.get_project_by_slug(org.id, slug) do
      nil ->
        with {:ok, {project, _envs}} <-
               %{org_id: org.id, slug: slug, name: slug}
               |> Tenancy.create_project(Tenancy.default_environments())
               |> changeset_error(),
             do: {:ok, project}

      project ->
        {:ok, project}
    end
  end

  defp audit_admin(org, member, created?) do
    Ket.Audit.record(%{
      org_id: org.id,
      actor_kind: "system",
      actor_id: "cli",
      via: "cli",
      op: "admin.create",
      resource_type: "members",
      resource_id: member.id,
      changes: %{"created" => created?, "role" => "owner"}
    })
    |> changeset_error()
  end

  defp changeset_error({:ok, _} = ok), do: ok

  defp changeset_error({:error, %Ecto.Changeset{errors: errors}}) do
    msg = Enum.map_join(errors, ", ", fn {field, {m, _}} -> "#{field} #{m}" end)
    {:error, Error.new(:invalid_input, msg)}
  end

  defp validate_email(email) do
    if email =~ ~r/\A[^@\s]+@[^@\s]+\z/ and byte_size(email) <= 320,
      do: :ok,
      else: {:error, Error.new(:invalid_input, "expected an email address")}
  end

  @doc "Updates the member's own profile (`name`, 1..200 characters)."
  @spec update_profile(struct(), map()) :: {:ok, struct()} | {:error, Error.t()}
  def update_profile(member, %{"name" => name}) when is_binary(name) do
    name = String.trim(name)

    if String.length(name) in 1..200,
      do: Tenancy.update_member(member, %{name: name}),
      else: {:error, Error.new(:invalid_input, "name must be 1..200 characters")}
  end

  def update_profile(_member, _attrs), do: {:error, Error.new(:invalid_input, "name is required")}

  @doc """
  The `/me` document (08 §2.6) without the transport fields: the member, and the orgs → projects → environments
  it can open with its roles and effective permissions (`perms`: the permissions to evaluate, e.g. every Op's).
  Org `permissions` hold what the org role alone grants (org-level Ops); project ones add the project grant.
  """
  @spec me(struct(), [String.t()]) :: map()
  def me(member, perms) do
    perms = Enum.uniq(perms)

    orgs =
      for %{org: o, role: role, projects: projects} <- Tenancy.member_tree(member.id) do
        %{
          id: o.id,
          slug: o.slug,
          name: o.name,
          role: role,
          permissions: granted(perms, [role]),
          projects:
            for %{project: p, role: prole, environments: envs} <- projects do
              %{
                id: p.id,
                slug: p.slug,
                name: p.name,
                timezone: p.timezone,
                role: prole,
                permissions: granted(perms, Enum.reject([role, prole], &is_nil/1)),
                environments:
                  for(
                    e <- envs,
                    do: %{
                      id: e.id,
                      slug: e.slug,
                      name: e.name,
                      kind: e.kind,
                      behaviour: Ket.Tenancy.env_behaviour(e)
                    }
                  )
              }
            end
        }
      end

    %{member: %{id: member.id, email: member.email, name: member.name}, orgs: orgs}
  end

  @doc "The member actor of `session` acting in `org_id` (permissions come from `Ket.Authz` per call)."
  @spec actor(Session.t(), String.t() | nil, String.t() | nil) :: Actor.t()
  def actor(%Session{member_id: id}, org_id, request_id \\ nil),
    do: %Actor{kind: :member, id: id, org_id: org_id, request_id: request_id}

  defp granted(perms, roles),
    do:
      perms
      |> Enum.filter(fn p -> Enum.any?(roles, &Ket.Authz.role_grants?(&1, p)) end)
      |> Enum.sort()

  defp verify(email, password) do
    case Tenancy.member_by_email(email) do
      %{password_hash: hash} = m when is_binary(hash) ->
        if Argon2.verify_pass(password, hash), do: {:ok, m}, else: {:error, :invalid}

      _ ->
        # same cost as a real check, so an unknown email does not answer faster
        Argon2.no_user_verify()
        {:error, :invalid}
    end
  end

  defp wrap({:ok, _} = ok), do: ok

  defp wrap({:error, :rate_limited}),
    do:
      {:error,
       Error.new(:rate_limited, "too many attempts, try again later", %{retry_after: 300})}

  defp wrap({:error, _}), do: {:error, invalid_credentials()}

  defp invalid_credentials,
    do: Error.new(:invalid_credentials, "email or password is incorrect")

  @doc """
  Checks a current second factor of the member (`"code"` or `"recovery_code"` in `input`) under the sign-in
  limiter, e.g. before turning 2FA off. `:ok` for a member without 2FA.
  """
  @spec check_second_factor(struct(), map(), String.t() | nil) :: :ok | {:error, Error.t()}
  def check_second_factor(member, input, ip),
    do:
      second_factor(member, ip || "unknown", %{
        code: input["code"],
        recovery_code: input["recovery_code"]
      })

  defp second_factor(%{totp_secret: nil}, _ip, _meta), do: :ok

  defp second_factor(member, ip, meta) do
    input = Map.take(meta, [:code, :recovery_code]) |> Map.new(fn {k, v} -> {to_string(k), v} end)

    if Enum.any?(Map.values(input), &(is_binary(&1) and &1 != "")),
      do: check_factor(member, ip, input),
      else: {:error, Error.new(:totp_required, "enter the code from your authenticator app")}
  end

  defp check_factor(member, ip, input) do
    ip
    |> Limiter.check("2fa:" <> member.email, fn ->
      case TwoFactor.verify(member, input) do
        :ok -> {:ok, member}
        {:error, _} -> {:error, :invalid}
      end
    end)
    |> case do
      {:ok, _} -> :ok
      {:error, :rate_limited} -> wrap({:error, :rate_limited})
      {:error, _} -> {:error, Error.new(:invalid_totp, "the code is wrong or was used already")}
    end
  end

  defp validate_password(pw) do
    if String.length(pw) in @min_password..@max_password,
      do: :ok,
      else:
        {:error,
         Error.new(
           :invalid_input,
           "the new password must be #{@min_password}..#{@max_password} characters"
         )}
  end

  defp touch(%Session{last_seen_at: seen} = s, now) do
    if DateTime.diff(now, seen) >= @seen_s,
      do: s |> Ecto.Changeset.change(last_seen_at: now) |> Repo.update!(),
      else: s
  end

  defp hash(token), do: :crypto.hash(:sha256, token) |> Base.encode16(case: :lower)

  defp now, do: DateTime.utc_now()
end
