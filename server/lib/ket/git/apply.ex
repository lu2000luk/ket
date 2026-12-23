defmodule Ket.Git.Apply do
  @moduledoc """
  The one ref-update pipeline (03 §21.4), `ref_update/4`, behind `git push` (through the `git_refs.update` Op), the
  `git_branches.*` Ops and `git_commits.create`. It runs inside the caller's transaction (the Op's).

  Per ref: name (`git check-ref-format`, branch ≤ 100 bytes), namespace (`refs/heads/*`, `refs/tags/*`; `refs/ket/*`
  is Ket's), the expected old value, the new object (present; a commit for a branch), fast-forward (forced updates
  only with `force: true` and never on a protected branch), deletes (not the default branch, not a protected one),
  `max_branches`. Env branches (`refs/heads/env/<env>`) are created and deleted with their environment and move
  fast-forward only. Then the compare-and-set write and a `git_ref_log` row. `atomic: true`: all refs or none.

  A branch a linked remote owns (`Ket.Git.Remotes.mirrored/1`) answers `ng mirrored from <url>` unless the update
  comes from its sync (`via: :remote`) or Ket (`:system`).

  In a repository whose primary is on a forge (`forge_url`, 14 §7.1) every update answers `ng primary is <url>` unless
  it carries `forge:`: `:follow` (the forge's own state: any mapped branch moves where the forge has it, forced moves
  and broken free branches included) or `:forwarded` (a Ket write the forge already accepted). `check/4` runs the
  checks alone, before such a write is sent. While a repository moves to or from a forge (`frozen_until`, 14 §7.6)
  updates without `forge:` answer `ng migrating: ...`.

  Deploy effects (03 §21.4 steps 2–6: build gate, deploys, deploy requests, `ket.canary`) belong to scripts, which
  depends on git: the caller passes `effects:` (a `Ket.Git.Effects` module, `Ket.Scripts.GitDeploy` from the Ops),
  whose `check/3` runs per ref after the checks above and whose `commit/4` runs in the same savepoint right after
  the ref moved. Without `effects` env branches are refused.
  """
  alias Ket.Error
  alias Ket.Git
  alias Ket.Git.{Object, Ref, Remotes, Store, Walk}
  alias Ket.Repo

  @default_max_branches 100

  @type update :: %{name: String.t(), old: Object.sha() | nil | :any, new: Object.sha() | nil}
  @type result :: %{
          name: String.t(),
          old: String.t() | nil,
          new: String.t() | nil,
          status: String.t(),
          reason: String.t() | nil,
          messages: [String.t()],
          deploy_request_id: String.t() | nil
        }

  @doc """
  Applies `updates` for `actor` on `project`'s repository. `old: nil` means the ref must not exist, `:any` skips the
  check. Opts: `atomic`, `force`, `via` (`:push | :api | :dashboard | :remote | :system`, default `:api`),
  `effects` (module), `options` (push options `%{message, canary}`, given to the effects), `forge` (see the moduledoc).

  `{:ok, results}` (a per-ref status, `ng` with a reason), or `{:error, %Ket.Error{code: :conflict}}` with
  `details.refs` when an atomic update failed (the caller's transaction then rolls back).
  """
  @spec ref_update(Ket.Actor.t(), map(), [update()], keyword()) ::
          {:ok, [result()]} | {:error, Error.t()}
  def ref_update(actor, project, updates, opts \\ []) do
    ctx = context(actor, project, opts)
    atomic = Keyword.get(opts, :atomic, false)

    checked =
      updates |> Enum.map(&{&1, check(&1, ctx)}) |> branch_limit(ctx) |> Enum.map(&plan(&1, ctx))

    if atomic and Enum.any?(checked, &match?({_, {:ng, _}}, &1)) do
      atomic_failure(checked)
    else
      results = Enum.map(checked, &write(&1, ctx, atomic))

      if atomic and Enum.any?(results, &(&1.status == "ng")),
        do: atomic_failure(Enum.zip(updates, Enum.map(results, &{:ng, &1.reason}))),
        else: {:ok, results}
    end
  end

  @doc "The checks of `ref_update/4` on one update, writing nothing: `:ok` or `{:ng, reason}`."
  @spec check(Ket.Actor.t(), map(), update(), keyword()) :: :ok | {:ng, String.t()}
  def check(actor, project, update, opts) do
    ctx = context(actor, project, opts)

    [{_, checked}] =
      [{update, check(update, ctx)}] |> branch_limit(ctx) |> Enum.map(&plan(&1, ctx))

    with {:ok, _before, _plan} <- checked, do: :ok
  end

  defp context(actor, project, opts) do
    repo = Store.repo(project.id)

    ctx = %{
      repo: repo,
      project: project,
      load: &Store.bodies(project.id, &1),
      current: Map.new(Store.refs(repo), &{&1.name, &1}),
      force: Keyword.get(opts, :force, false),
      by: actor.id,
      actor: actor,
      via: Keyword.get(opts, :via, :api),
      effects: Keyword.get(opts, :effects),
      options: Keyword.get(opts, :options) || %{},
      forge: Keyword.get(opts, :forge)
    }

    # branches linked remotes own move only through their syncs (03 §21.6)
    Map.put(
      ctx,
      :mirrored,
      if(ctx.via in [:remote, :system] or ctx.forge, do: %{}, else: Remotes.mirrored(repo))
    )
  end

  defp atomic_failure(checked) do
    refs =
      for {u, status} <- checked do
        reason =
          case status do
            {:ng, r} -> r
            _ -> "atomic push failed"
          end

        result(u, "ng", reason)
      end

    {:error, Error.new(:conflict, "atomic ref update failed", %{refs: refs})}
  end

  # -- checks -------------------------------------------------------------------------------------------------------

  defp check(u, ctx) do
    with :ok <- name_ok(u.name),
         :ok <- primary(ctx),
         :ok <- namespace(u.name, ctx),
         :ok <- granted(u.name, ctx),
         :ok <- mirrored(u.name, ctx),
         {:ok, before} <- expected(u, ctx),
         :ok <- target(u, before, ctx) do
      {:ok, before}
    end
  end

  defp name_ok(name), do: if(Git.valid_ref_name?(name), do: :ok, else: {:ng, "invalid ref name"})

  # 14 §7.6: a write now would be missing on the other side
  defp primary(%{repo: %{frozen_until: %DateTime{} = until} = repo, forge: nil} = ctx) do
    if DateTime.after?(until, DateTime.utc_now()),
      do: {:ng, "migrating: the repository moves to or from a forge, try again in a minute"},
      else: primary(%{ctx | repo: %{repo | frozen_until: nil}})
  end

  # 14 §7.1: the forge has the primary repository, so a ref moves only with it
  defp primary(%{repo: %{forge_url: url}, forge: nil}) when is_binary(url),
    do: {:ng, "primary is #{url}"}

  defp primary(_ctx), do: :ok

  defp namespace("refs/ket/" <> _, _ctx), do: {:ng, "refs/ket/* is managed by Ket"}

  defp namespace("refs/heads/env/" <> _, %{effects: nil}),
    do: {:ng, "env/* branches move only through the deploy pipeline"}

  defp namespace("refs/heads/" <> _, _ctx), do: :ok
  defp namespace("refs/tags/" <> _, _ctx), do: :ok
  defp namespace(_, _ctx), do: {:ng, "only refs/heads/* and refs/tags/* can be updated"}

  # R-19: a key whose grants match branch names (`match.branch`, 01 §4.5) moves only those refs
  # the follower's actor was checked for the whole repository; the forge decided what moved
  defp granted(_name, %{forge: :follow}), do: :ok

  # an env branch is checked on its environment, so an env-scoped grant moves only its own env's branch
  defp granted("refs/heads/env/" <> slug = name, ctx) do
    case Enum.find(Ket.Tenancy.list_environments(ctx.project.id), &(&1.slug == slug)) do
      %{id: env_id} ->
        if Ket.Authz.key_allowed?(
             ctx.actor,
             "scripts:write",
             Git.resource(ctx.project, env_id),
             {"branch", "env/" <> slug}
           ),
           do: :ok,
           else: {:ng, "the key's grants do not cover this ref"}

      nil ->
        granted_project(name, ctx)
    end
  end

  defp granted(name, ctx), do: granted_project(name, ctx)

  defp granted_project(name, ctx) do
    if Git.branch_allowed?(ctx.actor, ctx.project, "scripts:write", name),
      do: :ok,
      else: {:ng, "the key's grants do not cover this ref"}
  end

  defp mirrored(name, ctx) do
    case Map.get(ctx.mirrored, name) do
      nil -> :ok
      url -> {:ng, "mirrored from #{url}"}
    end
  end

  defp expected(%{old: :any} = u, ctx), do: {:ok, Map.get(ctx.current, u.name)}

  defp expected(u, ctx) do
    before = Map.get(ctx.current, u.name)

    if (before && before.sha) == u.old,
      do: {:ok, before},
      else: {:ng, "ref changed, fetch and retry"}
  end

  defp target(%{name: "refs/heads/env/" <> _, new: nil}, _before, _ctx),
    do: {:ng, "env branches are deleted with their environment"}

  defp target(%{name: "refs/heads/env/" <> _}, nil, _ctx),
    do: {:ng, "env branches are created with their environment"}

  defp target(%{new: nil} = u, before, ctx) do
    cond do
      is_nil(before) ->
        {:ng, "no such ref"}

      u.name == "refs/heads/" <> ctx.repo.default_branch ->
        {:ng, "refusing to delete the default branch"}

      ctx.forge != :follow and protected?(u.name, ctx) ->
        {:ng, "protected branch"}

      true ->
        :ok
    end
  end

  defp target(u, before, ctx) do
    case ctx.load.([u.new]) do
      %{} = m when map_size(m) == 0 ->
        {:ng, "missing necessary objects"}

      %{} = m ->
        {type, _} = Map.fetch!(m, u.new)
        branch? = String.starts_with?(u.name, "refs/heads/")

        cond do
          branch? and type != :commit ->
            {:ng, "a branch must point at a commit"}

          before && before.sha != u.new && not fast_forward?(before, u, type, ctx) ->
            non_ff(u, ctx)

          true ->
            :ok
        end
    end
  end

  defp fast_forward?(before, u, :commit, ctx), do: Walk.ancestor?(ctx.load, before.sha, u.new)
  defp fast_forward?(_before, _u, _type, _ctx), do: false

  defp non_ff(u, ctx) do
    cond do
      # the forge accepted it: Ket's copy only follows
      ctx.forge != nil -> :ok
      protected?(u.name, ctx) -> {:ng, "non-fast-forward"}
      ctx.force -> :ok
      true -> {:ng, "non-fast-forward"}
    end
  end

  defp protected?("refs/heads/env/" <> _, _ctx), do: true

  defp protected?("refs/heads/" <> branch, ctx),
    do: Git.matches?(Map.get(ctx.repo.settings, "protected", []), branch)

  defp protected?(_name, _ctx), do: false

  defp branch_limit(checked, %{forge: :follow}), do: checked

  defp branch_limit(checked, ctx) do
    max = Map.get(ctx.repo.settings, "max_branches", @default_max_branches)
    heads = Enum.count(ctx.current, fn {n, _} -> branch?(n) end)

    deletes =
      Enum.count(checked, fn {u, s} ->
        match?({:ok, %Ref{}}, s) and u.new == nil and branch?(u.name)
      end)

    {checked, _} = Enum.map_reduce(checked, heads - deletes, &count_create(&1, &2, max))
    checked
  end

  # a branch create past the limit is refused; other updates leave the count alone
  defp count_create({u, {:ok, nil}} = c, n, max) do
    cond do
      not branch?(u.name) or u.new == nil -> {c, n}
      n + 1 > max -> {{u, {:ng, "branch limit (#{max}) reached"}}, n}
      true -> {c, n + 1}
    end
  end

  defp count_create(c, n, _max), do: {c, n}

  # what `max_branches` counts: env branches follow their environments
  defp branch?("refs/heads/env/" <> _), do: false
  defp branch?(name), do: String.starts_with?(name, "refs/heads/")

  # the effects' check of a ref that passed ours (build gate, env authz): {:ok, before, plan} | {:ng, reason}
  defp plan({u, {:ok, before}}, %{effects: nil}), do: {u, {:ok, before, nil}}

  defp plan({u, {:ok, before}}, ctx) do
    case ctx.effects.check(ctx, u, before) do
      {:ok, plan} -> {u, {:ok, before, plan}}
      {:ng, reason} -> {u, {:ng, reason}}
    end
  end

  defp plan(ng, _ctx), do: ng

  # -- writes -------------------------------------------------------------------------------------------------------

  defp write({u, {:ng, reason}}, _ctx, _atomic), do: result(u, "ng", reason)

  defp write({u, {:ok, before, plan}}, ctx, atomic) do
    run = fn ->
      with :ok <- cas(ctx, u, before),
           {:ok, fx} <- effects_commit(ctx, u, before, plan),
           {:ok, _} <-
             Store.log_ref(ctx.repo, u.name, before && before.sha, u.new, ctx.by, ctx.via, fx) do
        {:ok,
         Map.merge(result(u, "ok", nil), %{
           messages: Map.get(fx, :messages, []),
           deploy_request_id: Map.get(fx, :deploy_request_id)
         })}
      end
    end

    case if(atomic, do: run.(), else: Repo.savepoint(run)) do
      {:ok, r} -> r
      {:error, reason} when is_binary(reason) -> result(u, "ng", reason)
      {:error, _} -> result(u, "ng", "ref update failed")
    end
  end

  defp effects_commit(%{effects: nil}, _u, _before, _plan), do: {:ok, %{}}
  defp effects_commit(ctx, u, before, plan), do: ctx.effects.commit(ctx, u, before, plan)

  defp cas(ctx, u, before) do
    case Store.cas(ctx.repo, u.name, before, u.new, ctx.by) do
      :ok -> :ok
      :conflict -> {:error, "ref changed, fetch and retry"}
    end
  end

  defp result(u, status, reason) do
    %{
      name: u.name,
      old: hex(Map.get(u, :old)),
      new: hex(u.new),
      status: status,
      reason: reason,
      messages: [],
      deploy_request_id: nil
    }
  end

  defp hex(sha) when is_binary(sha), do: Object.hex(sha)
  defp hex(_), do: nil
end
