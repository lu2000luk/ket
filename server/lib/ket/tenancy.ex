defmodule Ket.Tenancy do
  @moduledoc """
  Orgs, projects, environments, clients (01 §4.1). Orgs, projects and environments are soft-deleted
  (`deleted_at`); `get_*` and `list_*` skip deleted rows. Clients are deleted for real.

  Members, memberships and project grants have schemas only (plus `member_roles/3` for `Ket.Authz`); their
  behaviour is a later step.
  Environment identity secrets are generated here but stored unencrypted until `Ket.Vault` exists (01 §13).
  """
  use Boundary, deps: [Ket.ID, Ket.Keys, Ket.Repo, Ket.Storage, Ket.Types.JSON], exports: []

  import Ecto.Changeset, only: [validate_exclusion: 4, validate_format: 3, validate_length: 3]
  import Ecto.Query

  alias Ket.Repo

  alias Ket.Tenancy.{
    Client,
    Environment,
    Member,
    Membership,
    Org,
    Project,
    ProjectGrant,
    RegistryEntry
  }

  @type result(s) :: {:ok, s} | {:error, Ecto.Changeset.t()}

  # 08 §2.5: the dashboard's and the API's first URL segments are no org slug; `/:org/settings` is the org area
  # and `/:org/:project/agent` the project area, so no project is `settings` and no environment `agent`
  @reserved %{
    Org =>
      ~w(login signup logout forgot reset invite verify sso oauth device setup account admin api i f c ai mcp
        socket assets s docs ofrep approve u),
    Project => ~w(settings),
    Environment => ~w(agent)
  }

  @doc "Reserved slugs per schema (08 §2.5)."
  def reserved_slugs(schema), do: Map.get(@reserved, schema, [])

  @doc false
  def validate_slug(changeset) do
    changeset
    |> validate_format(:slug, ~r/\A[a-z0-9][a-z0-9-]*\z/)
    |> validate_length(:slug, max: 63)
    |> validate_exclusion(:slug, reserved_slugs(changeset.data.__struct__),
      message: "is reserved"
    )
  end

  @doc false
  # clients.platform is a live key of the project's `platform` registry (01 §4.8)
  def validate_platform(changeset) do
    platform = Ecto.Changeset.get_change(changeset, :platform)
    project_id = Ecto.Changeset.get_field(changeset, :project_id)

    if platform && project_id &&
         not Repo.exists?(
           from(r in RegistryEntry,
             where:
               r.project_id == ^project_id and r.kind == :platform and r.key == ^platform and
                 is_nil(r.archived_at)
           )
         ),
       do: Ecto.Changeset.add_error(changeset, :platform, "is not a registered platform"),
       else: changeset
  end

  @spec create_org(map()) :: result(struct())
  def create_org(attrs), do: Repo.insert(Org.changeset(%Org{}, attrs))
  def get_org(id), do: fetch(Org, id)

  @doc "A member by id (git commit identities)."
  def get_member(id), do: fetch(Member, id)

  @doc "A live org by slug."
  def get_org_by_slug(slug) when is_binary(slug),
    do: Repo.one(from(o in live(Org), where: o.slug == ^slug))

  @doc "A live project of `org_id` by slug."
  def get_project_by_slug(org_id, slug) when is_binary(slug),
    do: Repo.one(from(p in live(Project), where: p.org_id == ^org_id and p.slug == ^slug))

  @doc """
  The enabled member with this login email (case-insensitive) and their role in `org_id`, for password logins
  (git over HTTP, 03 §21.5): `{member, role}` or nil.
  """
  def login_member(email, org_id) when is_binary(email) do
    Repo.one(
      from(m in Member,
        join: ms in Membership,
        on: ms.member_id == m.id and ms.org_id == ^org_id,
        where: fragment("lower(?)", m.email) == ^String.downcase(email) and is_nil(m.disabled_at),
        limit: 1,
        select: {m, ms.role}
      )
    )
  end

  @doc "The enabled member with this login email (case-insensitive), any org: dashboard logins (`Ket.Accounts`)."
  def member_by_email(email) when is_binary(email) do
    Repo.one(
      from(m in Member,
        where: fragment("lower(?)", m.email) == ^String.downcase(email) and is_nil(m.disabled_at),
        limit: 1
      )
    )
  end

  @doc "An enabled member by id, or nil."
  def enabled_member(id) do
    case get_member(id) do
      %Member{disabled_at: nil} = m -> m
      _ -> nil
    end
  end

  @doc "Sets a member's `name` and/or `password_hash` (Argon2id, hashed by the caller)."
  def update_member(%Member{} = m, attrs),
    do: m |> Ecto.Changeset.change(Map.take(attrs, [:name, :password_hash])) |> Repo.update()

  @doc """
  The member's TOTP columns (08 §2.8, `Ket.Accounts.TwoFactor`), each one atomic update:
  `{:enable, envelope, step}` (only while 2FA is off), `{:step, step}` (only for a later step than the last accepted
  one: replay protection), `:disable`. True when a row changed.
  """
  @spec put_totp(String.t(), {:enable, binary(), integer()} | {:step, integer()} | :disable) ::
          boolean()
  def put_totp(member_id, {:enable, envelope, step}) do
    changed?(
      from(m in Member, where: m.id == ^member_id and is_nil(m.totp_secret)),
      totp_secret: envelope,
      totp_last_step: step,
      totp_enabled_at: DateTime.utc_now()
    )
  end

  def put_totp(member_id, {:step, step}) do
    changed?(
      from(m in Member,
        where:
          m.id == ^member_id and not is_nil(m.totp_secret) and
            (is_nil(m.totp_last_step) or m.totp_last_step < ^step)
      ),
      totp_last_step: step
    )
  end

  def put_totp(member_id, :disable) do
    changed?(from(m in Member, where: m.id == ^member_id),
      totp_secret: nil,
      totp_last_step: nil,
      totp_enabled_at: nil
    )
  end

  defp changed?(query, set), do: match?({1, _}, Repo.update_all(query, set: set))

  @doc "The member's live orgs with its org role, `[{org, role}]`, by slug (no projects: cheaper than `member_tree/1`)."
  @spec member_orgs(String.t()) :: [{struct(), String.t()}]
  def member_orgs(member_id) do
    Repo.all(
      from(ms in Membership,
        join: o in Org,
        on: o.id == ms.org_id,
        where: ms.member_id == ^member_id and is_nil(o.deleted_at),
        order_by: [o.slug, o.id],
        select: {o, ms.role}
      )
    )
  end

  @doc "Inserts a member (`email`, `name`, `password_hash`); a taken email is a changeset error on `email`."
  @spec create_member(map()) :: result(struct())
  def create_member(attrs) do
    %Member{}
    |> Ecto.Changeset.change(Map.take(attrs, [:email, :name, :password_hash]))
    |> Ecto.Changeset.validate_required([:email, :name])
    |> Ecto.Changeset.unique_constraint(:email)
    |> Repo.insert()
  end

  @doc "Gives `member_id` the org `role` in `org_id` (an existing membership's role is replaced)."
  @spec put_membership(String.t(), String.t(), String.t()) :: result(struct())
  def put_membership(org_id, member_id, role) do
    %Membership{org_id: org_id, member_id: member_id}
    |> Membership.changeset(%{role: role})
    |> Repo.insert(on_conflict: {:replace, [:role]}, conflict_target: [:org_id, :member_id])
  end

  @doc "Whether any member exists (first-run setup, 08 §5.3)."
  def any_member?, do: Repo.exists?(Member)

  @doc """
  What an enabled member can open (08 §2.6 `/me`): its live orgs with its org role, and in each the live projects
  it sees with its project role (nil: org role only) and their live environments. Org `owner`, `admin` and
  `viewer` see every project of the org, `member` only the projects it has a grant on (`Ket.Authz` matrix).
  Ordered by slug.
  """
  @spec member_tree(String.t()) :: [map()]
  def member_tree(member_id) do
    orgs =
      Repo.all(
        from(ms in Membership,
          join: o in Org,
          on: o.id == ms.org_id,
          where: ms.member_id == ^member_id and is_nil(o.deleted_at),
          order_by: [o.slug, o.id],
          select: {o, ms.role}
        )
      )

    grants =
      Repo.all(
        from(g in ProjectGrant, where: g.member_id == ^member_id, select: {g.project_id, g.role})
      )
      |> Map.new()

    projects =
      case orgs do
        [] ->
          []

        _ ->
          Repo.all(
            from(p in live(Project),
              where: p.org_id in ^Enum.map(orgs, fn {o, _} -> o.id end),
              order_by: [p.slug, p.id]
            )
          )
      end

    envs =
      case projects do
        [] ->
          []

        _ ->
          Repo.all(
            from(e in live(Environment),
              where: e.project_id in ^Enum.map(projects, & &1.id),
              order_by: [e.slug, e.id]
            )
          )
      end
      |> Enum.group_by(& &1.project_id)

    for {org, role} <- orgs do
      visible =
        for p <- projects,
            p.org_id == org.id,
            role != "member" or Map.has_key?(grants, p.id),
            do: %{project: p, role: grants[p.id], environments: Map.get(envs, p.id, [])}

      %{org: org, role: role, projects: visible}
    end
  end

  @doc """
  The members of `org_id` (08 §2.5 `/:org/settings/members`): `%{member, role, grants}` per membership, `grants`
  the member's project roles in the org's live projects as `[{project_id, role}]`. Ordered by email.
  """
  @spec list_org_members(String.t()) :: [map()]
  def list_org_members(org_id) do
    rows =
      Repo.all(
        from(ms in Membership,
          join: m in Member,
          on: m.id == ms.member_id,
          where: ms.org_id == ^org_id,
          order_by: [m.email, m.id],
          select: {m, ms.role}
        )
      )

    grants =
      Repo.all(
        from(g in ProjectGrant,
          join: p in Project,
          on: p.id == g.project_id,
          where: p.org_id == ^org_id and is_nil(p.deleted_at),
          order_by: [p.slug, p.id],
          select: {g.member_id, {g.project_id, g.role}}
        )
      )
      |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))

    for {m, role} <- rows, do: %{member: m, role: role, grants: Map.get(grants, m.id, [])}
  end

  @doc """
  The org role of `member_id` in `org_id` and its project roles there (`%{role, grants}`), nil when it is not a
  member. `grants` is `%{project_id => role}`.
  """
  @spec membership(String.t(), String.t()) :: %{role: String.t(), grants: map()} | nil
  def membership(org_id, member_id) do
    case Repo.get_by(Membership, org_id: org_id, member_id: member_id) do
      nil ->
        nil

      ms ->
        grants =
          Repo.all(
            from(g in ProjectGrant,
              join: p in Project,
              on: p.id == g.project_id,
              where: g.member_id == ^member_id and p.org_id == ^org_id,
              select: {g.project_id, g.role}
            )
          )

        %{role: ms.role, grants: Map.new(grants)}
    end
  end

  @doc """
  How many members of `org_id` hold the `owner` role. On Postgres it locks those rows `FOR UPDATE` (call inside the
  write transaction), so two owners demoting each other concurrently cannot both see two owners; SQLite serialises
  writers already.
  """
  @spec owner_count(String.t()) :: non_neg_integer()
  def owner_count(org_id) do
    q =
      from(m in Membership, where: m.org_id == ^org_id and m.role == "owner", select: m.member_id)

    q = if Repo.dialect() == :postgres, do: lock(q, "FOR UPDATE"), else: q
    q |> Repo.all() |> length()
  end

  @doc """
  Sets a member's org role and/or replaces its project roles in `org_id` (`grants`: `%{project_id => role}`, only
  projects of the org). Call inside a write transaction (every write Op is).
  """
  @spec set_membership(String.t(), String.t(), String.t() | nil, map() | nil) ::
          :ok | {:error, Ecto.Changeset.t()}
  def set_membership(org_id, member_id, role, grants) do
    with :ok <- set_org_role(org_id, member_id, role),
         do: set_grants(org_id, member_id, grants)
  end

  defp set_org_role(_org_id, _member_id, nil), do: :ok

  defp set_org_role(org_id, member_id, role) do
    ms = Repo.get_by!(Membership, org_id: org_id, member_id: member_id)

    case Repo.update(Membership.changeset(ms, %{role: role})) do
      {:ok, _} -> :ok
      error -> error
    end
  end

  defp set_grants(_org_id, _member_id, nil), do: :ok

  defp set_grants(org_id, member_id, grants) do
    project_ids = Repo.all(from(p in Project, where: p.org_id == ^org_id, select: p.id))

    Repo.delete_all(
      from(g in ProjectGrant, where: g.member_id == ^member_id and g.project_id in ^project_ids)
    )

    Enum.reduce_while(grants, :ok, fn {project_id, role}, :ok ->
      cs =
        ProjectGrant.changeset(%ProjectGrant{project_id: project_id, member_id: member_id}, %{
          role: role
        })

      case Repo.insert(cs) do
        {:ok, _} -> {:cont, :ok}
        error -> {:halt, error}
      end
    end)
  end

  @doc "Removes `member_id` from `org_id`: its membership and its project roles there (the member itself stays)."
  @spec remove_membership(String.t(), String.t()) :: :ok
  def remove_membership(org_id, member_id) do
    :ok = set_grants(org_id, member_id, %{})

    Repo.delete_all(
      from(m in Membership, where: m.org_id == ^org_id and m.member_id == ^member_id)
    )

    :ok
  end

  def list_orgs, do: list(Org, [])
  def update_org(%Org{} = org, attrs), do: Repo.update(Org.changeset(org, attrs))

  def delete_org(%Org{} = org) do
    env_ids =
      Repo.all(
        from e in Environment,
          join: p in Project,
          on: p.id == e.project_id,
          where: p.org_id == ^org.id,
          select: e.id
      )

    with {:ok, deleted} <- delete_and_shred(org, env_ids) do
      # the org's evidence packs (`Ket.Compliance.Evidence`) sit under no env, so shredding does not reach them
      with {:ok, keys} <- Ket.Storage.list("#{org.id}/compliance"),
           do: Enum.each(keys, &Ket.Storage.delete/1)

      {:ok, deleted}
    end
  end

  # 06 §5.8 crypto-shredding: a deleted environment's object data keys are destroyed, so its sealed objects (and
  # their copies in backups) can never be read again; one transaction, so a deleted env never keeps live keys
  defp delete_and_shred(record, env_ids),
    do: soft_delete(record, fn -> Ket.Storage.shred(env_ids) end)

  @spec create_project(map()) :: result(struct())
  def create_project(attrs) do
    Repo.transact(fn ->
      with {:ok, project} <- Repo.insert(Project.create_changeset(%Project{}, attrs)) do
        Repo.insert_all(RegistryEntry, RegistryEntry.builtin_rows(project.id, DateTime.utc_now()))
        {:ok, project}
      end
    end)
  end

  @doc """
  Creates a project with its environments in one transaction (`projects.create`, `ket admin create --project`):
  `{:ok, {project, envs}}` with the environments in the given order.
  """
  @spec create_project(map(), [map()]) ::
          {:ok, {struct(), [struct()]}} | {:error, Ecto.Changeset.t()}
  def create_project(attrs, envs) do
    Repo.transact(fn ->
      with {:ok, project} <- create_project(attrs),
           {:ok, created} <- create_environments(project, envs),
           do: {:ok, {project, created}}
    end)
  end

  defp create_environments(project, envs) do
    Enum.reduce_while(envs, {:ok, []}, fn e, {:ok, acc} ->
      case create_environment(Map.put(e, :project_id, project.id)) do
        {:ok, env} -> {:cont, {:ok, acc ++ [env]}}
        {:error, _} = err -> {:halt, err}
      end
    end)
  end

  @doc "The environments a new project gets when none are named: `dev` (development) and `prod` (production)."
  @spec default_environments() :: [map()]
  def default_environments,
    do: [
      %{slug: "dev", name: "Development", kind: :development},
      %{slug: "prod", name: "Production", kind: :production}
    ]

  def get_project(id), do: fetch(Project, id)
  def list_projects(org_id), do: list(Project, org_id: org_id)

  def update_project(%Project{} = project, attrs),
    do: Repo.update(Project.changeset(project, attrs))

  def delete_project(%Project{} = project) do
    env_ids = Repo.all(from e in Environment, where: e.project_id == ^project.id, select: e.id)
    delete_and_shred(project, env_ids)
  end

  @doc "Re-reads `project` for a read-modify-write of its `settings`, like `lock_environment/1`."
  @spec lock_project(struct()) :: struct()
  def lock_project(%Project{id: id}) do
    q = from(p in Project, where: p.id == ^id)
    Repo.one!(if Repo.dialect() == :postgres, do: lock(q, "FOR UPDATE"), else: q)
  end

  @doc "Creates an environment with a fresh identity secret (01 §4.7)."
  @spec create_environment(map()) :: result(struct())
  def create_environment(attrs) do
    with {:ok, env} <- Repo.insert(Environment.create_changeset(%Environment{}, attrs)) do
      publish_identity(env)
    end
  end

  @doc """
  Rotates the identity secret (01 §4.7): a new `kid` becomes the newest, the previous one stays valid (two active
  `kid`s, the grace period until the next rotation), older ones are dropped. Returns the env and the new secret
  map (`kid`, `secret`, `created_at`), the only time that secret is returned. Run it in a write transaction
  (`lock_environment/1`).
  """
  @spec rotate_identity_secret(struct()) :: {:ok, struct(), map()} | {:error, Ecto.Changeset.t()}
  def rotate_identity_secret(%Environment{} = env) do
    env = lock_environment(env)
    secret = Environment.new_secret()

    with {:ok, env} <-
           env
           |> Ecto.Changeset.change(
             identity_secrets: [secret | Enum.take(env.identity_secrets, 1)],
             config_version: env.config_version + 1
           )
           |> Repo.update(force: true),
         {:ok, env} <- publish_identity(env) do
      {:ok, env, secret}
    end
  end

  @doc "Sets the env setting `require_verified_identity` (01 §4.7; default on, OD-19)."
  @spec set_require_verified_identity(struct(), boolean()) :: result(struct())
  def set_require_verified_identity(%Environment{} = env, on?) when is_boolean(on?) do
    env = lock_environment(env)

    with {:ok, env} <-
           env
           |> Ecto.Changeset.change(
             settings: Map.put(env.settings, "require_verified_identity", on?),
             config_version: env.config_version + 1
           )
           |> Repo.update(force: true) do
      publish_identity(env)
    end
  end

  defp publish_identity(env) do
    Ket.Keys.put_identity(env.id, env.identity_secrets, env.settings, env.config_version)
    {:ok, env}
  end

  @doc """
  Re-reads `env` for a read-modify-write of its `identity_secrets` / `settings`: `FOR UPDATE` on Postgres; on SQLite
  the caller's `Repo.transact_write/2` (IMMEDIATE) already serializes writers. Call it inside a write transaction
  (every write Op is), else two concurrent writers both compute from the same stale value and one change is lost.
  """
  @spec lock_environment(struct()) :: struct()
  def lock_environment(%Environment{id: id}) do
    q = from(e in Environment, where: e.id == ^id)
    Repo.one!(if Repo.dialect() == :postgres, do: lock(q, "FOR UPDATE"), else: q)
  end

  def get_environment(id), do: fetch(Environment, id)
  def list_environments(project_id), do: list(Environment, project_id: project_id)

  @doc "The first production environment of the oldest project, or nil (the KRM self-monitor's default, 26 §28)."
  @spec first_production_environment() :: struct() | nil
  def first_production_environment do
    Repo.one(
      from(e in live(Environment),
        join: p in ^live(Project),
        on: p.id == e.project_id,
        where: e.kind == :production,
        order_by: [p.inserted_at, p.id, e.inserted_at, e.id],
        limit: 1
      )
    )
  end

  @doc "Every behaviour switch of `env` (`Ket.Tenancy.EnvBehaviour`): the stored ones over its kind's."
  @spec env_behaviour(map()) :: %{String.t() => boolean()}
  defdelegate env_behaviour(env), to: Ket.Tenancy.EnvBehaviour, as: :effective

  @doc "Whether behaviour switch `key` is on for `env` (`Ket.Tenancy.EnvBehaviour`)."
  @spec env_behaviour?(map(), String.t()) :: boolean()
  defdelegate env_behaviour?(env, key), to: Ket.Tenancy.EnvBehaviour, as: :on?

  @doc "The behaviour switch names."
  @spec env_behaviour_keys() :: [String.t()]
  defdelegate env_behaviour_keys(), to: Ket.Tenancy.EnvBehaviour, as: :keys

  @doc "`patch` applied to an environment's stored behaviour switches (`Ket.Tenancy.EnvBehaviour.merge/2`)."
  @spec merge_env_behaviour(map() | nil, map()) :: {:ok, map()} | {:error, String.t()}
  defdelegate merge_env_behaviour(old, patch), to: Ket.Tenancy.EnvBehaviour, as: :merge

  def update_environment(%Environment{} = env, attrs),
    do: Repo.update(Environment.changeset(env, attrs))

  def delete_environment(%Environment{} = env), do: delete_and_shred(env, [env.id])

  @doc "Bumps `environments.config_version` (01 §5.5) in the caller's transaction; returns the new version."
  @spec bump_config_version(String.t()) :: integer()
  def bump_config_version(env_id) do
    q = from(e in Environment, where: e.id == ^env_id)
    {1, _} = Repo.update_all(q, inc: [config_version: 1])
    Repo.one!(from(e in q, select: e.config_version))
  end

  @spec create_client(map()) :: result(struct())
  def create_client(attrs), do: Repo.insert(Client.changeset(%Client{}, attrs))
  def get_client(id), do: fetch(Client, id)
  def list_clients(project_id), do: list(Client, project_id: project_id)
  def update_client(%Client{} = client, attrs), do: Repo.update(Client.changeset(client, attrs))
  def delete_client(%Client{} = client), do: Repo.delete(client)

  @doc """
  Registry entries of a project (01 §4.8), built-ins first, archived ones included. `kind` narrows to one registry.
  Built-ins are seeded rows (`create_project/1`), so there is no read-time merge.
  """
  @spec list_registries(String.t(), atom() | nil) :: [struct()]
  def list_registries(project_id, kind \\ nil) do
    q =
      from(r in RegistryEntry,
        where: r.project_id == ^project_id,
        order_by: [asc: r.kind, desc: r.builtin, asc: r.key]
      )

    Repo.all(if kind, do: where(q, [r], r.kind == ^kind), else: q)
  end

  @doc "One page of `list_registries/2` (`Ket.Repo.Page`): `opts` `kind`, `limit`, `after`."
  @spec page_registries(String.t(), keyword()) :: {:ok, Repo.Page.page()} | {:error, term()}
  def page_registries(project_id, opts) do
    q = from(r in RegistryEntry, where: r.project_id == ^project_id)
    q = if opts[:kind], do: where(q, [r], r.kind == ^opts[:kind]), else: q
    Repo.Page.query(q, [asc: :kind, desc: :builtin, asc: :key], opts[:limit], opts[:after])
  end

  @doc """
  Adds a custom entry or updates `label`/`icon`/`category` of an existing one (built-ins included; their key stays).
  Upserting an archived entry restores it.
  """
  @spec upsert_registry(String.t(), map()) :: result(struct())
  def upsert_registry(project_id, attrs) do
    attrs = Map.put(attrs, :project_id, project_id)

    case registry_get(project_id, attrs[:kind], attrs[:key]) do
      nil ->
        insert_registry(project_id, attrs)

      entry ->
        entry
        |> RegistryEntry.changeset(attrs)
        |> Ecto.Changeset.change(archived_at: nil)
        |> Repo.update()
    end
  end

  defp insert_registry(project_id, attrs) do
    cs = RegistryEntry.changeset(%RegistryEntry{}, attrs)
    kind = Ecto.Changeset.get_field(cs, :kind)

    if kind && length(list_registries(project_id, kind)) >= RegistryEntry.max_per_kind(),
      do:
        {:error,
         Ecto.Changeset.add_error(
           cs,
           :kind,
           "at most #{RegistryEntry.max_per_kind()} entries per kind"
         )},
      else: Repo.insert(cs)
  end

  @doc "Archives a custom entry; a built-in is an error, an unknown entry is `nil`."
  @spec archive_registry(String.t(), atom() | String.t(), String.t()) :: result(struct()) | nil
  def archive_registry(project_id, kind, key) do
    case registry_get(project_id, kind, key) do
      nil -> nil
      entry -> entry |> RegistryEntry.archive_changeset() |> Repo.update()
    end
  end

  defp registry_get(project_id, kind, key) do
    case Enum.find(RegistryEntry.kinds(), &(to_string(&1) == to_string(kind))) do
      nil -> nil
      kind -> Repo.get_by(RegistryEntry, project_id: project_id, kind: kind, key: key)
    end
  end

  @doc """
  Role names of an enabled member: its org role in `org_id` (only org roles) plus its grant on `project_id`
  (only project roles; nil: org role only). A disabled member has none.
  """
  @spec member_roles(String.t(), String.t(), String.t() | nil) :: [String.t()]
  def member_roles(member_id, org_id, project_id) do
    org =
      Repo.all(
        from(m in Membership,
          join: x in Member,
          on: x.id == m.member_id,
          where:
            m.org_id == ^org_id and m.member_id == ^member_id and is_nil(x.disabled_at) and
              m.role in ^Membership.roles(),
          select: m.role
        )
      )

    if project_id,
      do:
        org ++
          Repo.all(
            from(g in ProjectGrant,
              join: x in Member,
              on: x.id == g.member_id,
              where:
                g.project_id == ^project_id and g.member_id == ^member_id and
                  is_nil(x.disabled_at) and g.role in ^ProjectGrant.roles(),
              select: g.role
            )
          ),
      else: org
  end

  @doc """
  Resolves a resource's `org_id/project_id/env_id` from the stored records: every named org, project and env must
  be live and belong to the one above it. Returns the consistent resource (project derived from the env), or `:error`.
  """
  @spec resolve_scope(map()) :: {:ok, map()} | :error
  def resolve_scope(%{org_id: org_id} = res) do
    with %Org{} <- get_org(org_id),
         {:ok, env} <- scope_env(Map.get(res, :env_id), Map.get(res, :project_id)),
         project_id = if(env, do: env.project_id, else: Map.get(res, :project_id)),
         :ok <- scope_project(project_id, org_id) do
      {:ok, %{org_id: org_id, project_id: project_id, env_id: env && env.id}}
    else
      _ -> :error
    end
  end

  defp scope_env(nil, _project_id), do: {:ok, nil}

  defp scope_env(env_id, project_id) do
    case get_environment(env_id) do
      %Environment{project_id: pid} = env when project_id in [nil, pid] -> {:ok, env}
      _ -> :error
    end
  end

  defp scope_project(nil, _org_id), do: :ok

  defp scope_project(project_id, org_id) do
    case get_project(project_id) do
      %Project{org_id: ^org_id} -> :ok
      _ -> :error
    end
  end

  @doc "Whether one of the live envs `env_ids` belongs to `project_id` (one query)."
  @spec any_env_in_project?([String.t()], String.t()) :: boolean()
  def any_env_in_project?(env_ids, project_id) do
    ids =
      for id <- env_ids,
          {:ok, id} <- [Ecto.Type.cast(Environment.__schema__(:type, :id), id)],
          do: id

    ids != [] and
      Repo.exists?(
        from(e in live(Environment), where: e.id in ^ids and e.project_id == ^project_id)
      )
  end

  # A malformed or wrong-prefix id is simply not found; turning it into 400 invalid_id is the API layer's job.
  defp fetch(schema, id) do
    case Ecto.Type.cast(schema.__schema__(:type, :id), id) do
      {:ok, id} -> Repo.one(from(r in live(schema), where: r.id == ^id))
      :error -> nil
    end
  end

  # Slug order keeps listings stable; the id breaks ties.
  defp list(schema, filters) do
    Repo.all(from(r in live(schema), where: ^filters, order_by: [r.slug, r.id]))
  end

  defp live(schema) do
    if :deleted_at in schema.__schema__(:fields),
      do: from(r in schema, where: is_nil(r.deleted_at)),
      else: schema
  end

  # keys of a deleted org, project or environment stop authenticating on every node
  # `also` runs in the same transaction; the cache is evicted after the commit
  defp soft_delete(%schema{} = record, also) do
    with {:ok, deleted} <- Repo.transact_write(fn -> mark_deleted(record, also) end) do
      Ket.Keys.evict(
        Map.fetch!(%{Org => :org, Project => :project, Environment => :env}, schema),
        deleted.id
      )

      {:ok, deleted}
    end
  end

  defp mark_deleted(record, also) do
    with {:ok, d} <-
           record |> Ecto.Changeset.change(deleted_at: DateTime.utc_now()) |> Repo.update() do
      also.()
      {:ok, d}
    end
  end
end
