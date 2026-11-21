defmodule Ket.Authz do
  @moduledoc """
  The single permission check (01 §4.5): `can?(actor, permission, resource)`, `resource` a map with `org_id` and
  optional `project_id`/`env_id`. `Ket.Ops` calls it for every Op; contexts never re-check.

  An actor passes when all hold: the permission is registered, the resource is in the actor's org, the actor's
  `scopes` cover the permission (07 §4.11 hierarchy), its `env_ids` restriction contains the resource, and its kind
  grants the permission:

  | Actor | Grants |
  |---|---|
  | `:system` | everything |
  | `:member` | union of its org role and its project grant (`role_grants?/2`) |
  | `:mcp`, `:agent` | the same, for the member in `on_behalf_of` (∩ the token's scopes) |
  | `:api_key` (`sk` only) | every non org-level permission of its environment and project (01 §4.3) |
  | `:script` | what its explicit `scopes` list (the deployment's granted capabilities) covers; never `:all`, never project-admin-only or org-level permissions (03 §9.4) |
  | others (`pk`, `vk`, `:service_account`) | nothing yet |
  """
  use Boundary, deps: [Ket.Actor, Ket.Tenancy], exports: []

  alias Ket.Actor

  # 01 §4.5 resources plus `projects` and `keys` (07 §3.10); later plans register theirs with their Ops
  @resources ~w(analytics insights cohorts sql events users computed crashes feedback flags experiments scripts
    config secrets connectors jobs ai pipelines messaging offers audiences alerts compliance audit members instance
    agent mcp projects keys)
  @actions ~w(read write delete deploy admin)
  @specials ~w(pii:read data:export members:manage secrets:reveal scripts:grant ai:debug messaging:send
    audiences:sync instance:admin)
  # granted only by org owner/admin (06 §10: audit:read and compliance:admin are org-level)
  @org_only_resources ~w(members instance audit)
  @org_only ~w(compliance:admin)

  @doc "True when `permission` is a registered `<resource>:<action>` or special permission."
  @spec valid?(String.t()) :: boolean()
  def valid?(permission) when permission in @specials, do: true

  def valid?(permission) do
    case String.split(permission, ":") do
      [r, a] -> r in @resources and a in @actions
      _ -> false
    end
  end

  @spec can?(Actor.t(), String.t(), map()) :: boolean()
  def can?(%Actor{kind: :system}, permission, _resource), do: valid?(permission)

  def can?(%Actor{} = actor, permission, %{org_id: org_id} = resource) when is_binary(org_id) do
    # org/project/env come from the stored records, never from the caller's word; deleted or mismatched: no
    with true <- valid?(permission) and actor.org_id == org_id,
         {:ok, res} <- Ket.Tenancy.resolve_scope(resource) do
      scoped?(actor.scopes, permission) and env_allowed?(actor.env_ids, res) and
        kind_grants?(actor, permission, res)
    else
      _ -> false
    end
  end

  def can?(_actor, _permission, _resource), do: false

  defp kind_grants?(%Actor{kind: :member, id: id}, perm, res), do: member_grants?(id, perm, res)

  defp kind_grants?(%Actor{kind: kind, on_behalf_of: id}, perm, res) when kind in [:mcp, :agent],
    do: member_grants?(id, perm, res)

  # org-level Ops need a member token (01 §4.3)
  defp kind_grants?(%Actor{kind: :api_key, key_kind: :sk}, perm, res),
    do: res.project_id != nil and not org_only?(perm)

  # the scope check (explicit capability list) and env_ids (the invocation's environment) already ran; specials
  # (scripts:grant, data:export, ...) never go to a script, or `scripts:admin` would let one widen its own grants
  defp kind_grants?(%Actor{kind: :script, scopes: scopes}, perm, res),
    do:
      is_list(scopes) and res.project_id != nil and not restricted?(perm) and
        perm not in @specials

  # shortcut: service accounts have no stored role yet; add them with that step
  defp kind_grants?(_actor, _perm, _res), do: false

  # shortcut: two DB reads per check; an ETS role cache (07 §4.10) when Ops get hot
  defp member_grants?(nil, _perm, _res), do: false

  defp member_grants?(member_id, perm, res) do
    member_id
    |> Ket.Tenancy.member_roles(res.org_id, res.project_id)
    |> Enum.any?(&role_grants?(&1, perm))
  end

  # Only `project_admin` (and org owner/admin) get these: the plans give developer just flags/experiments/offers/
  # messaging write (05 §17) and issues/feedback/artifacts/releases/alerts write (06 §10), and analyst/viewer read.
  @project_admin_only ~w(projects keys secrets compliance)

  @doc """
  The built-in role matrix (01 §4.5). Org roles: `owner`, `admin` (everything), `member` (nothing by itself, its
  project access comes from project grants), `viewer`; project roles: `project_admin`, `developer`, `analyst`,
  `viewer`. `Ket.Tenancy.member_roles/3` only returns a role at its own level.

    * `project_admin`: everything but org-level permissions (05 §17 "project_admin gets everything"; 06 §10).
    * `developer`: read + write + deploy (05 §17 write, `messaging:write` but not `send`; 06 §10 write; no plan
      grants delete), no `projects` write/admin, no `keys`/`secrets`/`compliance`, no specials.
    * `analyst`: read (06 §10 "read perms") plus `experiments:write` (05 §17).
    * `viewer`: read.
  """
  @spec role_grants?(String.t(), String.t()) :: boolean()
  def role_grants?(role, _perm) when role in ["owner", "admin"], do: true
  def role_grants?("project_admin", perm), do: not org_only?(perm)

  def role_grants?("developer", perm),
    do: plain_action(perm) in ~w(read write deploy) and not restricted?(perm)

  def role_grants?("analyst", "experiments:write"), do: true
  def role_grants?(role, perm) when role in ["analyst", "viewer"], do: read?(perm)
  def role_grants?(_role, _perm), do: false

  defp read?(perm), do: plain_action(perm) == "read" and not restricted?(perm)

  # `projects:read`: every member who sees a project reads it and its registries (01 §4.5 read access; R-11)
  defp restricted?("projects:read"), do: false

  defp restricted?(perm),
    do: org_only?(perm) or hd(String.split(perm, ":")) in @project_admin_only

  # the action of a `<resource>:<action>` permission; nil for specials (pii:read, messaging:send, ...)
  defp plain_action(perm) when perm in @specials, do: nil
  defp plain_action(perm), do: perm |> String.split(":") |> List.last()

  defp org_only?(perm),
    do: perm in @org_only or hd(String.split(perm, ":")) in @org_only_resources

  defp scoped?(:all, _perm), do: true
  defp scoped?(scopes, perm), do: Enum.any?(scopes, &covers?(&1, perm))

  @implies %{
    "delete" => ~w(delete write read),
    "write" => ~w(write read)
  }

  # A bare `*` is not a scope in 07 §4.11 (only `<resource>:*`), so it covers nothing.
  @doc """
  Whether scope `granted` covers `needed` (07 §4.11): admin ⊃ delete ⊃ write ⊃ read, deploy ⊃ write for scripts and
  flags, `<resource>:*` = admin. shortcut: admin also covers the resource's `deploy` and specials (members:manage,
  scripts:grant, ...), the plan only says "admin"; split them out when a plan wants narrower admin scopes.
  """
  @spec covers?(String.t(), String.t()) :: boolean()
  def covers?(granted, needed) do
    granted == needed or
      case {String.split(granted, ":"), String.split(needed, ":")} do
        {[r, g], [r, n]} -> n in implied(r, g)
        _ -> false
      end
  end

  defp implied(r, "deploy") when r in ["scripts", "flags"], do: ~w(deploy write read)

  defp implied(r, admin) when admin in ["admin", "*"] do
    ~w(admin delete write read deploy) ++
      for s <- @specials, [^r, a] <- [String.split(s, ":")], do: a
  end

  defp implied(_r, action), do: Map.get(@implies, action, [])

  defp env_allowed?(:all, _res), do: true
  defp env_allowed?(env_ids, %{env_id: env_id}) when is_binary(env_id), do: env_id in env_ids

  # a project-level resource is in reach of an env-restricted actor when one of its envs is in that project
  defp env_allowed?(env_ids, %{project_id: project_id}) when is_binary(project_id),
    do: Ket.Tenancy.any_env_in_project?(env_ids, project_id)

  defp env_allowed?(_env_ids, _res), do: false
end
