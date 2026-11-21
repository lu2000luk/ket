defmodule Ket.Tenancy do
  @moduledoc """
  Orgs, projects, environments, clients (01 §4.1). Orgs, projects and environments are soft-deleted
  (`deleted_at`); `get_*` and `list_*` skip deleted rows. Clients are deleted for real.

  Members, memberships and project grants have schemas only (plus `member_roles/3` for `Ket.Authz`); their
  behaviour is a later step.
  Environment identity secrets are generated here but stored unencrypted until `Ket.Vault` exists (01 §13).
  """
  use Boundary, deps: [Ket.ID, Ket.Keys, Ket.Repo, Ket.Types.JSON], exports: []

  import Ecto.Changeset, only: [validate_format: 3, validate_length: 3]
  import Ecto.Query

  alias Ket.Repo
  alias Ket.Tenancy.{Client, Environment, Member, Membership, Org, Project, ProjectGrant}

  @type result(s) :: {:ok, s} | {:error, Ecto.Changeset.t()}

  @doc false
  def validate_slug(changeset) do
    changeset
    |> validate_format(:slug, ~r/\A[a-z0-9][a-z0-9-]*\z/)
    |> validate_length(:slug, max: 63)
  end

  @spec create_org(map()) :: result(struct())
  def create_org(attrs), do: Repo.insert(Org.changeset(%Org{}, attrs))
  def get_org(id), do: fetch(Org, id)
  def list_orgs, do: list(Org, [])
  def update_org(%Org{} = org, attrs), do: Repo.update(Org.changeset(org, attrs))
  def delete_org(%Org{} = org), do: soft_delete(org)

  @spec create_project(map()) :: result(struct())
  def create_project(attrs), do: Repo.insert(Project.create_changeset(%Project{}, attrs))
  def get_project(id), do: fetch(Project, id)
  def list_projects(org_id), do: list(Project, org_id: org_id)

  def update_project(%Project{} = project, attrs),
    do: Repo.update(Project.changeset(project, attrs))

  def delete_project(%Project{} = project), do: soft_delete(project)

  @doc "Creates an environment with a fresh identity secret (01 §4.7)."
  @spec create_environment(map()) :: result(struct())
  def create_environment(attrs),
    do: Repo.insert(Environment.create_changeset(%Environment{}, attrs))

  def get_environment(id), do: fetch(Environment, id)
  def list_environments(project_id), do: list(Environment, project_id: project_id)

  def update_environment(%Environment{} = env, attrs),
    do: Repo.update(Environment.changeset(env, attrs))

  def delete_environment(%Environment{} = env), do: soft_delete(env)

  @spec create_client(map()) :: result(struct())
  def create_client(attrs), do: Repo.insert(Client.changeset(%Client{}, attrs))
  def get_client(id), do: fetch(Client, id)
  def list_clients(project_id), do: list(Client, project_id: project_id)
  def update_client(%Client{} = client, attrs), do: Repo.update(Client.changeset(client, attrs))
  def delete_client(%Client{} = client), do: Repo.delete(client)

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
  defp soft_delete(%schema{} = record) do
    with {:ok, deleted} <-
           record |> Ecto.Changeset.change(deleted_at: DateTime.utc_now()) |> Repo.update() do
      Ket.Keys.evict(
        Map.fetch!(%{Org => :org, Project => :project, Environment => :env}, schema),
        deleted.id
      )

      {:ok, deleted}
    end
  end
end
