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
  | others (`pk`, `vk`, `:service_account`, `:script`) | nothing yet |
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

  def can?(%Actor{} = actor, permission, %{org_id: org_id} = resource) do
    valid?(permission) and actor.org_id == org_id and scoped?(actor.scopes, permission) and
      env_allowed?(actor.env_ids, resource) and kind_grants?(actor, permission, resource)
  end

  defp kind_grants?(%Actor{kind: :member, id: id}, perm, res), do: member_grants?(id, perm, res)

  defp kind_grants?(%Actor{kind: kind, on_behalf_of: id}, perm, res) when kind in [:mcp, :agent],
    do: member_grants?(id, perm, res)

  # org-level Ops need a member token (01 §4.3)
  defp kind_grants?(%Actor{kind: :api_key, key_kind: :sk}, perm, res),
    do: res[:project_id] != nil and not org_only?(perm)

  # shortcut: service accounts have no stored role and scripts no capability list yet; add them with those steps
  defp kind_grants?(_actor, _perm, _res), do: false

  # shortcut: two DB reads per check; an ETS role cache (07 §4.10) when Ops get hot
  defp member_grants?(nil, _perm, _res), do: false

  defp member_grants?(member_id, perm, res) do
    member_id
    |> Ket.Tenancy.member_roles(res.org_id, res[:project_id])
    |> Enum.any?(&role_grants?(&1, perm))
  end

  @doc """
  The built-in role matrix (01 §4.5, rows from 05 §17 and 06 §10). Org roles: `owner`, `admin`, `member`,
  `viewer`; project roles: `project_admin`, `developer`, `analyst`, `viewer`. Org `member` grants nothing by itself:
  its project access comes from project grants.
  """
  @spec role_grants?(String.t(), String.t()) :: boolean()
  def role_grants?(role, _perm) when role in ["owner", "admin"], do: true
  def role_grants?("project_admin", perm), do: not org_only?(perm)

  def role_grants?("developer", perm),
    do: plain_action(perm) in ~w(read write delete deploy) and not org_only?(perm)

  def role_grants?("analyst", "experiments:write"), do: true
  def role_grants?(role, perm) when role in ["analyst", "viewer"], do: read?(perm)
  def role_grants?(_role, _perm), do: false

  defp read?(perm), do: plain_action(perm) == "read" and not org_only?(perm)

  # the action of a `<resource>:<action>` permission; nil for specials (pii:read, messaging:send, ...)
  defp plain_action(perm) when perm in @specials, do: nil
  defp plain_action(perm), do: perm |> String.split(":") |> List.last()

  defp org_only?(perm),
    do: perm in @org_only or hd(String.split(perm, ":")) in @org_only_resources

  defp scoped?(:all, _perm), do: true
  defp scoped?(scopes, perm), do: Enum.any?(scopes, &covers?(&1, perm))

  @implies %{
    "*" => ~w(admin delete write read),
    "admin" => ~w(admin delete write read),
    "delete" => ~w(delete write read),
    "write" => ~w(write read)
  }

  @doc "Whether scope `granted` covers `needed` (07 §4.11): admin ⊃ delete ⊃ write ⊃ read, deploy ⊃ write for scripts and flags, `<resource>:*` = admin."
  @spec covers?(String.t(), String.t()) :: boolean()
  def covers?(granted, needed) do
    granted == needed or
      case {String.split(granted, ":"), String.split(needed, ":")} do
        {[r, g], [r, n]} -> n in implied(r, g)
        _ -> false
      end
  end

  defp implied(r, "deploy") when r in ["scripts", "flags"], do: ~w(deploy write read)
  defp implied(_r, action), do: Map.get(@implies, action, [])

  defp env_allowed?(:all, _res), do: true
  defp env_allowed?(env_ids, %{env_id: env_id}) when is_binary(env_id), do: env_id in env_ids

  # a project-level resource is in reach of an env-restricted actor when one of its envs is in that project
  defp env_allowed?(env_ids, %{project_id: project_id}) when is_binary(project_id),
    do: Enum.any?(env_ids, &match?(%{project_id: ^project_id}, Ket.Tenancy.get_environment(&1)))

  defp env_allowed?(_env_ids, _res), do: false
end
