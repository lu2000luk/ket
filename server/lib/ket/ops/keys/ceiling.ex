defmodule Ket.Ops.Keys.Ceiling do
  @moduledoc false
  # R-19 (01 §4.5): a key never exceeds its creator at issue. The creator must hold every permission a grant gives
  # (its perm's hierarchy or its role's matrix) on every scope it names, for every name pattern it matches;
  # `members`, `instance` and `audit` grants need the org owner. `subset?/2` is the "grants can only shrink" rule of
  # `keys.update`.
  alias Ket.{Actor, Authz, Tenancy}
  alias Ket.Keys.Grants

  # every scope x name pattern is one authz check (3-4 reads): bounds the work one keys.create (or listing) does
  @max_checks 1000

  @doc "Why `creator` may not issue `grants` (normalized, string keys) in `org_id`: `[]` when it may."
  @spec violations(Actor.t(), String.t(), [map()]) :: [String.t()]
  def violations(creator, org_id, grants) do
    checks = grants |> Enum.map(&(length(scope_ids(&1)) * length(keys(&1)))) |> Enum.sum()

    if checks > @max_checks do
      ["grants name #{checks} scope and name-pattern combinations, at most #{@max_checks}"]
    else
      for {g, i} <- Enum.with_index(grants),
          v <- grant_violations(creator, org_id, g),
          do: "grants[#{i}]: #{v}"
    end
  end

  defp grant_violations(creator, org_id, g) do
    perms = perms(g)

    cond do
      perms == [] ->
        ["names no registered permission or built-in role"]

      Enum.any?(perms, &Authz.org_level?/1) and not owner?(creator, org_id) ->
        ["members, instance and audit grants need the org owner"]

      true ->
        for res <- scopes(g, org_id),
            key <- keys(g),
            missing = Authz.missing(creator, perms, Map.put(res, :key, key)),
            missing != [],
            do: "#{label(res, key)}: the creator lacks #{Enum.join(missing, ", ")}"
    end
  end

  @doc "The registered permissions a stored grant gives."
  @spec perms(map()) :: [String.t()]
  def perms(%{"perm" => p}), do: Enum.filter(Authz.permissions(), &Authz.covers?(p, &1))

  def perms(%{"role" => r}) do
    if r in Authz.roles(),
      do: Enum.filter(Authz.permissions(), &Authz.role_grants?(r, &1)),
      else: []
  end

  def perms(_), do: []

  defp scopes(%{"envs" => "*"}, org_id), do: [%{org_id: org_id}]
  defp scopes(%{"projects" => "*"}, org_id), do: [%{org_id: org_id}]
  defp scopes(%{"envs" => ids}, org_id), do: for(e <- ids, do: %{org_id: org_id, env_id: e})

  # a project grant covers every env of the project, so the creator must hold it on each one: an env-scoped creator
  # grant also covers project-level resources of its project (01 §4.5) and would otherwise pass for the whole project
  defp scopes(%{"projects" => ids}, org_id) do
    for p <- ids,
        res <- [
          %{org_id: org_id, project_id: p}
          | for(e <- Tenancy.list_environments(p), do: %{org_id: org_id, env_id: e.id})
        ],
        do: res
  end

  defp scope_ids(%{"envs" => ids}) when is_list(ids), do: ids
  defp scope_ids(%{"projects" => ids}) when is_list(ids), do: ids
  defp scope_ids(_), do: [nil]

  # a pattern is checked as a name: a creator glob that matches the pattern's text matches every name it does
  defp keys(%{"match" => m}), do: for({k, pats} <- m, p <- List.wrap(pats), do: {k, p})
  defp keys(_), do: [nil]

  defp label(res, key) do
    scope = res[:env_id] || res[:project_id] || "the org"
    if key, do: "#{scope} (#{elem(key, 0)} #{elem(key, 1)})", else: scope
  end

  @doc "Whether `actor` is (or acts for) the org owner."
  @spec owner?(Actor.t(), String.t()) :: boolean()
  def owner?(%Actor{kind: :system}, _org_id), do: true

  def owner?(%Actor{kind: kind} = a, org_id) when kind in [:member, :mcp, :agent] do
    id = if kind == :member, do: a.id, else: a.on_behalf_of
    id != nil and "owner" in Tenancy.member_roles(id, org_id, nil)
  end

  def owner?(_actor, _org_id), do: false

  @doc """
  Whether every grant of `new` is covered by one grant of `old` (`keys.update`: grants can only shrink). `old` nil
  (a key without grants: unrestricted within its kind) covers anything.
  """
  @spec subset?([map()], [map()] | nil) :: boolean()
  def subset?(_new, nil), do: true
  def subset?(new, old), do: Enum.all?(new, fn n -> Enum.any?(old, &covered?(n, &1)) end)

  defp covered?(n, o) do
    MapSet.subset?(MapSet.new(perms(n)), MapSet.new(perms(o))) and scope_within?(n, o) and
      match_within?(n["match"], o["match"])
  end

  defp scope_within?(_n, %{"projects" => "*"}), do: true
  defp scope_within?(_n, %{"envs" => "*"}), do: true

  defp scope_within?(%{"envs" => n}, %{"envs" => o}) when is_list(n) and is_list(o),
    do: n -- o == []

  defp scope_within?(%{"projects" => n}, %{"projects" => o}) when is_list(n) and is_list(o),
    do: n -- o == []

  defp scope_within?(%{"envs" => n}, %{"projects" => o}) when is_list(n) and is_list(o) do
    Enum.all?(n, fn e ->
      case Tenancy.get_environment(e) do
        %{project_id: p} -> p in o
        nil -> false
      end
    end)
  end

  defp scope_within?(_n, _o), do: false

  defp match_within?(_n, nil), do: true
  defp match_within?(nil, _o), do: false

  defp match_within?(n, o) do
    Enum.all?(n, fn {m, pats} ->
      olds = o |> Map.get(m, []) |> List.wrap() |> Enum.map(&String.split(&1, "*"))
      Enum.all?(List.wrap(pats), fn p -> Enum.any?(olds, &Grants.glob?(&1, p)) end)
    end)
  end
end
