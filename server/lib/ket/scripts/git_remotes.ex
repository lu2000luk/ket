defmodule Ket.Scripts.GitRemotes do
  @moduledoc """
  Linked-remote syncs (03 §21.6, §21.8): pull mirroring of a GitHub / GitLab / Gitea repository into the project's
  repository, then the 03 §21.4 pipeline. Lives in scripts because it needs `Ket.Scripts.GitDeploy` (git cannot
  depend on scripts); the rows, client and import are `Ket.Git.Remotes`, `Ket.Git.Client`, `Ket.Git.Mirror`.

  `sync/2`, triggered by the link's webhook (`Ket.Scripts.Jobs.SyncRemote`, unique per link), the poll
  (`Ket.Scripts.Jobs.PollRemotes`, every `poll_seconds`) or `git_remotes.sync`:

  1. The link creator's permissions are re-checked (a member with `scripts:write` on the project); otherwise the
     link is paused (`enabled: false`, `state.paused_reason`).
  2. `ls-refs` on the remote; each branch maps through `branch_map` (first match). Branches whose remote sha is the
     one last imported are skipped.
  3. One `fetch` with `deepen 1` of the changed tips; each commit's subtree at `path_prefix` becomes a Ket commit on
     the mapped branch (`Ket.Git.Mirror`; a remote change outside the subtree adds no commit).
  4. The new commits' script directories are built (`GitDeploy.prebuild/3`), then each branch moves in its own
     transaction through `Ket.Git.Apply.ref_update/4` (`via: :remote`, effects `GitDeploy`) as the creator, with
     the deploy reason `sync <url>@<sha12>`. On an env branch `auto_deploy` decides: `stable` deploys, `canary`
     deploys as a `canary_percent` canary with the auto-steps, `off` always writes a deploy request; a protected env,
     a creator without `scripts:deploy` there, or a capability escalation without `scripts:grant` also writes one.
     Audit: `git_remotes.sync` as `system` on behalf of the creator.
  5. A free branch mapped by a template whose remote branch is gone is deleted while its head is the imported
     commit; literal and env branches, and branches that only stopped mapping, are forgotten. A template result on a
     branch the link does not own (another link's, or an existing branch it never imported) is `skipped`.
  6. `state` records per remote branch the imported sha and commit or the error; `failures` counts consecutive
     failed syncs. The third emits `git_remote.failing` (webhook event of the link's env, telemetry
     `[:ket, :git, :remote, :failing]`), the next clean sync `git_remote.recovered`. Deploys are never touched by a
     failure.
  """
  require Logger

  alias Ket.{Actor, Error, Git, Repo, Secrets, Tenancy}
  alias Ket.Git.{Apply, Client, Mirror, Object, Remote, Remotes}
  alias Ket.Git.Store, as: GitStore
  alias Ket.Scripts.GitDeploy

  @alert_after 3

  @type summary :: %{
          remote_id: String.t(),
          status: String.t(),
          error: String.t() | nil,
          branches: [map()]
        }

  @doc "Syncs link `id` (or a loaded link); `trigger` is `webhook`, `poll` or `manual`, kept in `state.last_trigger`."
  @spec sync(String.t() | Remote.t(), String.t()) :: {:ok, summary()} | {:error, Error.t()}
  def sync(remote, trigger \\ "manual")
  def sync(%Remote{id: id}, trigger), do: sync(id, trigger)

  # one sync per link across the cluster; a second answers busy (the job snoozes) instead of racing on refs/state
  def sync(id, trigger) do
    fun = fn ->
      case Remotes.fetch(id) do
        nil -> {:error, Error.new(:not_found, "git remote not found")}
        r -> run(r, trigger)
      end
    end

    case :global.trans({{__MODULE__, id}, self()}, fun, [node() | Node.list()], 0) do
      :aborted -> {:ok, %{remote_id: id, status: "busy", error: nil, branches: []}}
      res -> res
    end
  end

  defp run(%Remote{enabled: false} = r, _trigger),
    do: {:ok, summary(r, "paused", [], (r.state || %{})["paused_reason"])}

  defp run(r, trigger) do
    project = Tenancy.get_project(r.project_id)

    case project && creator(r.created_by, project) do
      {:ok, actor} ->
        mirror(r, project, actor, trigger)

      {:error, why} ->
        {:ok, r} = Remotes.pause(r, why)
        Logger.warning("git remote #{r.id} paused: #{why}")
        {:ok, summary(r, "paused", [], why)}

      nil ->
        {:error, Error.new(:not_found, "project not found")}
    end
  end

  @doc """
  The actor a link (or a forge-primary source, 14 §7.2) created by `created_by` acts as, its permissions counted anew
  on every sync (03 §21.6): the member, or the key (a sat's rotation family) it was created with, with its grants as
  they are now (R-19). `{:error, why}` when they can no longer write scripts of `project`.
  """
  @spec creator(String.t() | nil, map()) :: {:ok, Actor.t()} | {:error, String.t()}
  def creator("mem_" <> _ = id, project) do
    actor = %Actor{kind: :member, id: id, org_id: project.org_id}

    cond do
      is_nil(Tenancy.get_member(id)) -> {:error, "the link creator is no longer a member"}
      not Git.can_write?(actor, project) -> {:error, "the link creator lost scripts:write"}
      true -> {:ok, actor}
    end
  end

  def creator("key_" <> _ = id, project) do
    case Ket.Keys.family_actor(project.org_id, id) do
      {:ok, actor} ->
        if Git.can_write?(actor, project),
          do: {:ok, actor},
          else: {:error, "the link's key lost scripts:write"}

      :error ->
        {:error, "the link's key is revoked or expired"}
    end
  end

  def creator("system", project),
    do: {:ok, %Actor{kind: :system, id: "system", org_id: project.org_id}}

  def creator(_created_by, _project),
    do: {:error, "the link was not created by a member: enable it again as a member"}

  # tmp is a random private temp dir
  # sobelow_skip ["Traversal.FileModule"]
  defp mirror(r, project, actor, trigger) do
    repo = GitDeploy.repo(project.id)
    tmp = Path.join(System.tmp_dir!(), "ket-remote-#{System.unique_integer([:positive])}")

    try do
      with {:ok, auth} <- auth(r),
           {:ok, heads} <- Client.ls_refs(r.url, auth),
           {changed, skipped, gone} = plan(r, repo, heads),
           {:ok, objects} <- fetch(r, auth, changed, tmp) do
        imported = Enum.map(changed, &import_one(&1, r, project, repo, objects))
        _built = GitDeploy.prebuild(actor, project, for(%{commit: c} <- imported, c, do: c))

        results =
          Enum.map(imported, &update_one(&1, r, project, actor)) ++
            Enum.map(skipped, &skipped/1) ++
            Enum.map(gone, &delete_one(&1, r, project, repo, actor))

        finish(r, trigger, results, nil)
      else
        {:error, msg} -> finish(r, trigger, [], msg)
      end
    after
      File.rm_rf(tmp)
    end
  end

  defp auth(%Remote{auth_secret: nil}), do: {:ok, nil}

  defp auth(r) do
    case Secrets.value(r.project_id, r.env_id, r.auth_secret) do
      {:ok, token} -> {:ok, {r.username || Remotes.preset_user(r.kind), token}}
      {:error, _} -> {:error, "secret #{r.auth_secret} has no value in the link's environment"}
    end
  end

  # {changed, skipped, gone}: mapped branches to import; template results on a branch this link does not own (another
  # link's, or an existing branch it never imported); and branches imported before that no longer map. Remote names
  # that are not UTF-8 are ignored (state is JSON).
  defp plan(r, repo, heads) do
    known = Map.get(r.state || %{}, "branches", %{})
    ours = MapSet.new(for {_, %{"local" => l}} <- known, do: l)
    others = Remotes.mirrored(repo, r.id)
    on_remote = MapSet.new(for {_, "refs/heads/" <> name} <- heads, do: name)

    mapped =
      for(
        {sha, "refs/heads/" <> name} <- heads,
        String.valid?(name),
        local = Remotes.map_branch(r.branch_map, name),
        do: %{remote: name, sha: sha, local: local}
      )
      # two remote branches on one local branch: the first by name wins
      |> Enum.sort_by(& &1.remote)
      |> Enum.uniq_by(& &1.local)

    {mapped, skipped} = Enum.split_with(mapped, &owns?(r, &1.local, ours, others, repo))
    changed = Enum.reject(mapped, &current?(Map.get(known, &1.remote), &1, repo))
    names = MapSet.new(mapped, & &1.remote)

    gone =
      for {name, %{"local" => local} = b} <- known,
          not MapSet.member?(names, name),
          do: %{
            remote: name,
            local: local,
            commit: b["commit"],
            # still on the remote but no longer mapped here: forget it, never delete
            mapped?: MapSet.member?(on_remote, name)
          }

    {changed, skipped, gone}
  end

  defp owns?(r, local, ours, others, repo) do
    literal?(r, local) or MapSet.member?(ours, local) or
      (not Map.has_key?(others, "refs/heads/" <> local) and
         GitStore.ref(repo, "refs/heads/" <> local) == nil)
  end

  defp literal?(r, local), do: Enum.any?(r.branch_map, &(&1["local"] == local))

  defp skipped(m) do
    reason = "#{m.local} is not mirrored by this link"
    result(Map.merge(m, %{commit: nil, status: "skipped", reason: reason}), %{})
  end

  defp current?(%{"sha" => hex, "local" => local, "error" => nil}, m, repo),
    do:
      hex == Object.hex(m.sha) and local == m.local and
        GitStore.ref(repo, "refs/heads/" <> local) != nil

  defp current?(_known, _m, _repo), do: false

  defp fetch(_r, _auth, [], _tmp), do: {:ok, %{}}

  # tmp is a random private temp dir
  # sobelow_skip ["Traversal.FileModule"]
  defp fetch(r, auth, changed, tmp) do
    File.mkdir_p!(tmp)
    Client.fetch(r.url, auth, Enum.map(changed, & &1.sha), tmp_dir: tmp)
  end

  defp import_one(m, r, project, repo, objects) do
    ref = "refs/heads/" <> m.local
    head = GitStore.ref(repo, ref)
    opts = %{prefix: r.path_prefix || "", parent: head && head.sha, url: r.url}
    m = Map.merge(m, %{ref: ref, head: head, commit: nil, status: nil, reason: nil})

    case Mirror.import(project.id, objects, m.sha, opts) do
      {:ok, c} -> %{m | commit: c}
      :unchanged -> %{m | status: "unchanged"}
      {:error, msg} -> %{m | status: "ng", reason: msg}
    end
  end

  defp update_one(%{commit: nil} = m, _r, _project, _actor), do: result(m, %{})

  defp update_one(m, r, project, actor) do
    update = %{name: m.ref, old: m.head && m.head.sha, new: m.commit}

    tx = Repo.transact_write(fn -> move(r, project, actor, m, update) end)

    case tx do
      {:ok, %{status: "ok"} = res} -> result(%{m | status: "ok"}, res)
      {:ok, res} -> result(%{m | status: "ng", reason: res.reason}, res)
      {:error, %Error{message: msg}} -> result(%{m | status: "ng", reason: msg}, %{})
    end
  end

  defp move(r, project, actor, m, update) do
    opts = [via: :remote, effects: GitDeploy, options: options(r, m)]

    with {:ok, [res]} <- Apply.ref_update(actor, project, [update], opts) do
      if res.status == "ok", do: audit(r, project, actor, m, res)
      {:ok, res}
    end
  end

  defp options(r, m) do
    %{
      message: "sync #{r.url}@#{binary_part(Object.hex(m.sha), 0, 12)}",
      auto_deploy: Atom.to_string(r.auto_deploy),
      canary: if(r.auto_deploy == :canary, do: r.canary_percent)
    }
  end

  # a template-mapped free branch follows the remote while its head is still the commit the link imported; literal
  # and env branches, branches with other commits on top, and branches that only stopped mapping stay
  defp delete_one(g, r, project, repo, actor) do
    ref = "refs/heads/" <> g.local
    head = GitStore.ref(repo, ref)
    base = %{remote: g.remote, local: g.local, sha: nil, commit: nil, reason: nil}

    if g.mapped? or literal?(r, g.local) or String.starts_with?(g.local, "env/") or head == nil or
         Object.hex(head.sha) != g.commit,
       do: result(Map.put(base, :status, "forgotten"), %{}),
       else: deleted(delete_ref(project, actor, ref, head), base)
  end

  defp delete_ref(project, actor, ref, head) do
    Repo.transact_write(fn ->
      Apply.ref_update(actor, project, [%{name: ref, old: head.sha, new: nil}],
        via: :remote,
        effects: GitDeploy
      )
    end)
  end

  defp deleted({:ok, [%{status: "ok"}]}, base), do: result(Map.put(base, :status, "deleted"), %{})

  defp deleted({:ok, [res]}, base),
    do: result(Map.merge(base, %{status: "ng", reason: res.reason}), res)

  defp deleted({:error, %Error{message: msg}}, base),
    do: result(Map.merge(base, %{status: "ng", reason: msg}), %{})

  defp result(m, res) do
    %{
      remote: m.remote,
      local: m.local,
      remote_sha: m.sha && Object.hex(m.sha),
      commit: m.commit && Object.hex(m.commit),
      status: m.status,
      reason: m.reason && String.replace_invalid(m.reason),
      messages: Map.get(res, :messages, []),
      deploy_request_id: Map.get(res, :deploy_request_id)
    }
  end

  defp audit(r, project, actor, m, res) do
    {:ok, _} =
      Ket.Audit.record(%{
        org_id: project.org_id,
        project_id: project.id,
        actor_kind: "system",
        actor_id: "system",
        on_behalf_of: actor.id,
        op: "git_remotes.sync",
        resource_type: "git_remotes",
        resource_id: r.id,
        changes: %{
          ref: [res.old, res.new],
          remote_sha: [nil, Object.hex(m.sha)],
          deploy_request_id: [nil, res.deploy_request_id]
        }
      })
  end

  # -- state and alerts ---------------------------------------------------------------------------------------------

  defp finish(r, trigger, results, error) do
    error = (error || first_error(results)) |> then(&(&1 && String.replace_invalid(&1)))
    before = (r.state || %{})["failures"] || 0
    failures = if error, do: before + 1, else: 0
    now = DateTime.to_iso8601(DateTime.utc_now())

    case Remotes.put_state(r.id, &next_state(&1, results, error, failures, trigger, now)) do
      {:ok, updated} ->
        alert(updated, before, failures, error)
        {:ok, summary(updated, if(error, do: "error", else: "ok"), results, error)}

      :gone ->
        {:error, Error.new(:not_found, "git remote not found")}
    end
  end

  defp first_error(results) do
    Enum.find_value(results, fn
      %{status: "ng", remote: b, reason: why} -> "#{b}: #{why}"
      _ -> nil
    end)
  end

  defp next_state(st, results, error, failures, trigger, now) do
    branches =
      Enum.reduce(results, Map.get(st, "branches", %{}), fn res, acc ->
        old = Map.get(acc, res.remote, %{})

        case res.status do
          s when s in ["ok", "unchanged"] ->
            Map.put(acc, res.remote, %{
              "sha" => res.remote_sha,
              "local" => res.local,
              "commit" => res.commit || old["commit"],
              "error" => nil,
              "synced_at" => now
            })

          "ng" ->
            Map.put(
              acc,
              res.remote,
              Map.merge(old, %{"local" => res.local, "error" => res.reason})
            )

          "skipped" ->
            acc

          _gone ->
            Map.delete(acc, res.remote)
        end
      end)

    Map.merge(st, %{
      "branches" => branches,
      "error" => error,
      "failures" => failures,
      "last_trigger" => trigger,
      "last_error_at" => if(error, do: now, else: st["last_error_at"])
    })
  end

  defp alert(r, before, failures, error) do
    cond do
      before < @alert_after and failures >= @alert_after ->
        notify(r, "git_remote.failing", failures, error)

      before >= @alert_after and failures == 0 ->
        notify(r, "git_remote.recovered", 0, nil)

      true ->
        :ok
    end
  end

  defp notify(r, type, failures, error) do
    {status, event} = if error, do: {"failing", :failing}, else: {"ok", :recovered}
    :telemetry.execute([:ket, :git, :remote, event], %{failures: failures}, %{remote_id: r.id})

    if error, do: Logger.warning("git remote #{r.id} failing (#{failures} syncs): #{error}")
    object = %{remote_id: r.id, url: r.url, status: status, failures: failures, error: error}

    # shortcut: without a running Oban (a sync from an Op in a test) the webhook event is skipped
    try do
      Ket.Webhooks.enqueue(type, r.env_id, %Actor{kind: :system, id: "system"}, object)
    rescue
      _ -> :ok
    end
  end

  defp summary(r, status, results, error),
    do: %{remote_id: r.id, status: status, error: error, branches: results}
end
