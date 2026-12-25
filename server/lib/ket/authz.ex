defmodule Ket.Authz do
  @moduledoc """
  The single permission check (01 §4.5): `can?(actor, permission, resource)`, `resource` a map with `org_id` and
  optional `project_id`/`env_id`, and optional `key: {matcher, name | :any}` (the R-19 name an Op's `resource_key`
  names, e.g. `{"flag", "checkout-v2"}`). `Ket.Ops` calls it for every Op; contexts never re-check.

  An actor passes when all hold: the permission is registered, the resource is in the actor's org, the actor's
  `scopes` cover the permission (07 §4.11 hierarchy), its `env_ids` restriction contains the resource, its key
  `grants` (R-19) cover it, and its kind grants the permission:

  | Actor | Grants |
  |---|---|
  | `:system` | everything |
  | `:member` | union of its org role and its project grant (`role_grants?/2`); a `pat` also ∩ its grants |
  | `:mcp`, `:agent` | the same, for the member in `on_behalf_of` (∩ the token's scopes) |
  | `:api_key` (`sk` only) | every non org-level permission of its environment and project (01 §4.3), ∩ its grants if set |
  | `:service_account` (`sat`) | its grants only (a legacy row without grants: nothing) |
  | `:script` | what its explicit `scopes` list (the deployment's granted capabilities) covers; never `:all`, never project-admin-only or org-level permissions, no specials but `messaging:send` (03 §9.4, R-28) |
  | `:share` | `insights:read` in its environment only (the token of a public link, `shares.view`, 08 §2.14) |
  | `:krm` | `monitors:read` and `monitors:write` in its environment only (a `ket_krm_` token on the agent API, 26 §9.2; `Ket.Ops` limits it to the agent Ops) |
  | `:peer` (a `ket_shr_` key, 21 §8.2) | what `Ket.Ops.PeerGate` put in its `scopes` for this one call, in the share's projects and environments; never org-level or admin permissions, no specials but `pii:read` and `messaging:send` |
  | others (`pk`, `vk`) | nothing |

  Grants (`Ket.Keys.Grants`): a grant covers a check when its `perm` covers the permission (or its `role`'s matrix
  grants it), its scope holds the resource (`envs`: that env, or a project-level resource of one of their projects;
  `projects`: the resource's project; `"*"`: the org), and its `match` (if any) matches the resource's `key`. A grant
  with `match` never covers a check without a `key` (fail closed); `{matcher, :any}` (list Ops, git transports) is
  covered by any grant with that matcher, and the caller narrows the items with `filter_keys/6`.
  """
  use Boundary, deps: [Ket.Actor, Ket.Keys, Ket.Tenancy], exports: []

  alias Ket.Actor
  alias Ket.Keys.Grants

  # 01 §4.5 resources plus `projects` and `keys` (07 §3.10), `issues`, `releases` and `dsr` (06 §7),
  # `integrations` (12 §2.4); later plans register theirs with their Ops
  @resources ~w(analytics insights cohorts sql events users computed crashes feedback surveys flags experiments scripts
    config secrets connectors jobs ai pipelines messaging offers audiences alerts compliance audit members instance
    agent mcp projects keys artifacts issues releases dsr integrations backups ui ad_spend annotations monitors shares
    legal)
  @actions ~w(read write delete deploy admin)
  # `mcp:connect`: a `pat`/`sat` may open an MCP session (07 §4.10, R-19); `dashboards:share`: public links and
  # embeds (08 §2.14)
  @specials ~w(pii:read data:export members:manage secrets:reveal scripts:grant ai:debug messaging:send
    audiences:sync instance:admin mcp:connect dashboards:share)
  # specials a script's capabilities can grant (03 §9.4)
  @script_specials ~w(messaging:send)
  # granted only by org owner/admin (06 §10: audit:read and compliance:admin are org-level; 22 §24: `project_admin`
  # reads and writes legal documents, sending, publishing, settings and deletes are the owner's and admins')
  # 21 §13: shares give another instance access to the org's data, so they are org-only too
  @org_only_resources ~w(members instance audit shares)
  # specials a Ket share can carry (21 §8.1: `pii: raw`)
  @peer_specials ~w(pii:read messaging:send)
  @org_only ~w(compliance:admin legal:admin legal:delete)
  @roles ~w(owner admin member viewer project_admin developer analyst)
  @permissions for(r <- @resources, a <- @actions, do: "#{r}:#{a}") ++ @specials

  @doc "True when `permission` is a registered `<resource>:<action>` or special permission."
  @spec valid?(String.t()) :: boolean()
  def valid?(permission) when permission in @specials, do: true

  def valid?(permission) do
    case String.split(permission, ":") do
      [r, a] -> r in @resources and a in @actions
      _ -> false
    end
  end

  @doc "Every registered permission."
  @spec permissions() :: [String.t()]
  def permissions, do: @permissions

  @doc "The built-in role names (org and project roles; custom roles do not exist yet)."
  @spec roles() :: [String.t()]
  def roles, do: @roles

  @doc "Whether an Op with `perm` can be shared with another Ket instance (21 §8.1): no org-level or admin one."
  @spec shareable?(String.t()) :: boolean()
  def shareable?(perm),
    do:
      not restricted?(perm) and not String.ends_with?(perm, ":admin") and
        (perm not in @specials or perm in @peer_specials)

  @doc "Whether the permission's resource is org-level (`members`, `instance`, `audit`, `shares`, `compliance:admin`, `legal:admin`,
  `legal:delete`)."
  @spec org_level?(String.t()) :: boolean()
  def org_level?(perm), do: org_only?(perm)

  @spec can?(Actor.t(), String.t(), map()) :: boolean()
  def can?(%Actor{kind: :system}, permission, _resource), do: valid?(permission)

  def can?(%Actor{} = actor, permission, resource),
    do: missing(actor, [permission], resource) == []

  def can?(_actor, _permission, _resource), do: false

  @doc """
  The permissions among `perms` that `actor` lacks on `resource` (`can?/3` for many at once: one scope resolution
  and one role read for all; the creator ceiling of `keys.create` uses it).
  """
  @spec missing(Actor.t(), [String.t()], map()) :: [String.t()]
  def missing(%Actor{kind: :system}, perms, _resource), do: Enum.reject(perms, &valid?/1)

  # 26 §9.2: a KRM token never gains member permissions; it reaches its own environment's agent API only. The
  # target was resolved from stored records (`Ket.Ops.resolve/2`), so its org and env are not the caller's word.
  def missing(%Actor{kind: :krm, org_id: org, env_ids: [env]}, perms, %{org_id: org, env_id: env})
      when is_binary(org) and is_binary(env),
      do: Enum.reject(perms, &(&1 in ~w(monitors:read monitors:write)))

  def missing(%Actor{kind: :krm}, perms, _resource), do: perms

  def missing(%Actor{} = actor, perms, %{org_id: org_id} = resource) when is_binary(org_id) do
    perms = Enum.uniq(perms)

    # org/project/env come from the stored records, never from the caller's word; deleted or mismatched: no
    with true <- actor.org_id == org_id,
         [_ | _] = valid <- Enum.filter(perms, &valid?/1),
         {:ok, res} <- Ket.Tenancy.resolve_scope(resource),
         res = Map.put(res, :key, Map.get(resource, :key)),
         # the checks without a DB read first
         [_ | _] = pure <-
           Enum.filter(
             valid,
             &(scoped?(actor.scopes, &1) and grants_allow?(actor.grants, &1, res))
           ),
         true <- env_allowed?(actor.env_ids, res) do
      perms -- kind_granted(actor, pure, res)
    else
      _ -> perms
    end
  end

  def missing(_actor, perms, _resource), do: perms

  @doc """
  The R-19 grant check alone, without a DB read: whether `actor`'s key grants cover `perm` on the already resolved
  `res` (`org_id`, `project_id`, `env_id`) for `key` (`{matcher, name}`). True for actors without key grants. For
  per-item checks after `can?/3` passed with `{matcher, :any}` (git refs, list results).
  """
  @spec key_allowed?(Actor.t(), String.t(), map(), {String.t(), String.t() | nil}) :: boolean()
  def key_allowed?(%Actor{grants: :all}, _perm, _res, _key), do: true

  def key_allowed?(%Actor{grants: grants}, perm, res, key),
    do: grants_allow?(grants, perm, Map.put(res, :key, key))

  @doc """
  `items` whose name (`name_of`) the actor's key grants cover for `perm` on the resolved `res` under `matcher`
  (01 §4.5 `filter_keys`: list Ops declare `resource_key: {matcher, :list}` and narrow their result with it).
  """
  @spec filter_keys(Actor.t(), String.t(), map(), String.t(), [t], (t -> String.t())) :: [t]
        when t: term()
  def filter_keys(actor, perm, res, matcher, items, name_of \\ & &1)
  def filter_keys(%Actor{grants: :all}, _perm, _res, _matcher, items, _name_of), do: items

  def filter_keys(actor, perm, res, matcher, items, name_of),
    do: Enum.filter(items, &key_allowed?(actor, perm, res, {matcher, name_of.(&1)}))

  @doc """
  Whether some key grant of `actor` covers `perm` in any scope (`mcp:connect` for a `pat`/`sat` session on `/mcp`,
  07 §4.10). Actors without key grants: true, except a `sat` (no grants, no authority).
  """
  @spec any_grant?(Actor.t(), String.t()) :: boolean()
  def any_grant?(%Actor{kind: :service_account, grants: :all}, _perm), do: false
  def any_grant?(%Actor{grants: :all}, _perm), do: true

  def any_grant?(%Actor{grants: grants}, perm) when is_map(grants) do
    grants
    |> candidates(perm)
    |> Enum.any?(fn {who, _scope, _match} -> who_covers?(who, perm) end)
  end

  def any_grant?(_actor, _perm), do: false

  # -- grants (R-19) ------------------------------------------------------------------------------------------------

  defp grants_allow?(:all, _perm, _res), do: true

  defp grants_allow?(grants, perm, res) when is_map(grants),
    do: grants |> candidates(perm) |> Enum.any?(&grant_covers?(&1, perm, res))

  defp grants_allow?(_grants, _perm, _res), do: false

  # the compiled index: grants of the permission's resource plus the role grants
  defp candidates(grants, perm) do
    [r | _] = String.split(perm, ":")
    Map.get(grants, r, []) ++ Map.get(grants, :roles, [])
  end

  defp grant_covers?({who, scope, match}, perm, res),
    do: who_covers?(who, perm) and scope_covers?(scope, res) and match_covers?(match, res[:key])

  defp who_covers?({:perm, granted}, perm), do: covers?(granted, perm)
  defp who_covers?({:role, role}, perm), do: role_grants?(role, perm)

  defp scope_covers?(:all, _res), do: true
  defp scope_covers?({:projects, set}, res), do: MapSet.member?(set, res.project_id)

  defp scope_covers?({:envs, envs, projects}, res) do
    if res.env_id,
      do: MapSet.member?(envs, res.env_id),
      else: MapSet.member?(projects, res.project_id)
  end

  defp match_covers?(nil, _key), do: true
  defp match_covers?(_match, nil), do: false
  defp match_covers?(match, {matcher, :any}), do: Map.has_key?(match, matcher)

  defp match_covers?(match, {matcher, name}) when is_binary(name),
    do: match |> Map.get(matcher, []) |> Enum.any?(&Grants.glob?(&1, name))

  defp match_covers?(_match, _key), do: false

  # -- kinds --------------------------------------------------------------------------------------------------------

  # members (and the members behind mcp/agent tokens): their roles are read once for every permission
  defp kind_granted(%Actor{kind: :member, id: id}, perms, res), do: member_granted(id, perms, res)

  defp kind_granted(%Actor{kind: kind, on_behalf_of: id}, perms, res) when kind in [:mcp, :agent],
    do: member_granted(id, perms, res)

  defp kind_granted(actor, perms, res), do: Enum.filter(perms, &kind_grants?(actor, &1, res))

  # org-level Ops need a member token (01 §4.3); an sk never mints keys, or a leaked one would outlive its revocation
  defp kind_grants?(%Actor{kind: :api_key, key_kind: :sk}, perm, res),
    do: res.project_id != nil and not org_only?(perm) and not String.starts_with?(perm, "keys:")

  # a sat is its grants only (01 §4.5), and grants_allow?/3 already checked them
  defp kind_grants?(%Actor{kind: :service_account, grants: grants}, _perm, _res),
    do: is_map(grants)

  # the scope check (explicit capability list) and env_ids (the invocation's environment) already ran; specials
  # (scripts:grant, data:export, ...) never go to a script, or `scripts:admin` would let one widen its own grants;
  # except `messaging:send`, which only the `journeys`/`messaging` capabilities grant (R-28, 03 §9.4); `legal` is a
  # capability of its own (22 §24), never beyond write
  defp kind_grants?(%Actor{kind: :script, scopes: scopes}, perm, res),
    do:
      is_list(scopes) and res.project_id != nil and
        (not restricted?(perm) or perm in ~w(legal:read legal:write)) and
        (perm not in @specials or perm in @script_specials)

  # a public share link (08 §2.14, `KetWeb.OpsRouter`): only the read `shares.view` needs, in its environment
  defp kind_grants?(%Actor{kind: :share}, "insights:read", res), do: res.env_id != nil

  # 21 §8.2: the gate set `scopes` to this call's permissions, `env_ids` are the share's; here its projects
  defp kind_grants?(%Actor{kind: :peer, scopes: scopes, share: %{projects: projects}}, perm, res),
    do:
      is_list(scopes) and res.project_id != nil and
        (projects == nil or res.project_id in projects) and shareable?(perm)

  defp kind_grants?(_actor, _perm, _res), do: false

  # shortcut: two DB reads per check; an ETS role cache (07 §4.10) when Ops get hot
  defp member_granted(nil, _perms, _res), do: []

  defp member_granted(member_id, perms, res) do
    roles = Ket.Tenancy.member_roles(member_id, res.org_id, res.project_id)
    Enum.filter(perms, fn p -> Enum.any?(roles, &role_grants?(&1, p)) end)
  end

  # Only `project_admin` (and org owner/admin) get these: the plans give developer just flags/experiments/offers/
  # messaging write (05 §17) and issues/feedback/artifacts/releases/alerts write (06 §10), and analyst/viewer read.
  @project_admin_only ~w(projects keys secrets compliance dsr backups legal)

  @doc """
  The built-in role matrix (01 §4.5). Org roles: `owner`, `admin` (everything), `member` (nothing by itself, its
  project access comes from project grants), `viewer`; project roles: `project_admin`, `developer`, `analyst`,
  `viewer`. `Ket.Tenancy.member_roles/3` only returns a role at its own level.

    * `project_admin`: everything but org-level permissions (05 §17 "project_admin gets everything"; 06 §10).
    * `developer`: read + write + deploy (05 §17 write, `messaging:write` but not `send`; 06 §10 write; no plan
      grants delete), no `projects` write/admin, no `keys`/`secrets`/`compliance`/`dsr`/`legal` (06 §7: `dsr:read|write`
      is `project_admin`'s), no specials.
    * `analyst`: read (06 §10 "read perms") plus `experiments:write` (05 §17).
    * `viewer`: read.
    * every role: `mcp:connect` (07 §4.11: docs, meta and resource tools; each other tool is its own check).
  """
  @spec role_grants?(String.t(), String.t()) :: boolean()
  def role_grants?(role, _perm) when role in ["owner", "admin"], do: true

  # 07 §4.11: every member may connect an MCP client; it reaches docs and meta tools, the rest is checked per Op
  def role_grants?(role, "mcp:connect") when role in @roles, do: true
  def role_grants?("project_admin", perm), do: not org_only?(perm)

  # 19 §14: UI Kit bindings and UI deploys are project_admin's (developers read and write UI items)
  def role_grants?("developer", "ui:deploy"), do: false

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

  defp implied(r, "deploy") when r in ["scripts", "flags", "ui"], do: ~w(deploy write read)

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
