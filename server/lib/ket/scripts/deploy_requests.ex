defmodule Ket.Scripts.DeployRequests do
  @moduledoc """
  Deploy requests (`dpr_`, 03 §21.4, 01 §4.5): what a push, a dashboard deploy or a branch routing change waits on
  when its environment requires approval, its capability diff needs `scripts:grant` the author lacks, or the author
  lacks `scripts:deploy` there. At most one is pending per `(env, branch)`: a newer one supersedes it.

  `approve/4` needs a second member in an interactive session (a member actor without a key; not the requester)
  with `scripts:deploy` on the env (the Op's permission) and `scripts:grant` when `cap_diff` is non-empty. It applies
  the stored changes as a fresh diff against the live set: a change whose script moved since the request (its live
  version is neither the request's base nor its target) fails the request with the conflicting scripts. Applied
  changes move `refs/ket/deployed/<env>` (`Ket.Scripts.GitDeploy.record/4`). `reject/4` (also the requester, who
  withdraws it) changes nothing live; the env branch keeps the commit.

  A request of source `forge_pr` (14 §7.5) is the change of a pull request that is not merged yet. Approving it only
  records who did (`record_approval/3`); once the pull request is merged and the env branch's own request holds nothing
  else, `land/5` applies that one with this approval.
  """
  import Ecto.Query

  alias Ket.{Actor, Authz, Error, Repo, Tenancy}
  alias Ket.Repo.Page
  alias Ket.Scripts.{Deployments, DeployRequest, GitDeploy}

  @doc "Writes a pending request (`attrs`: branch, commit_sha, changes, cap_diff, source, message, reason), superseding the pending one."
  def create(%Actor{} = actor, env, repo, attrs) do
    id = Ket.ID.generate("dpr")
    supersede(env.id, attrs.branch, id, actor.id)

    Repo.insert(
      Ecto.Changeset.change(
        %DeployRequest{
          id: id,
          env_id: env.id,
          repo_id: repo.id,
          status: :pending,
          created_by: actor.id
        },
        attrs
      )
    )
  end

  @doc "Marks the pending request of `(env_id, branch)` superseded (by `by_id`, a newer request, or nil: deployed)."
  def supersede(env_id, branch, by_id, actor_id) do
    reason = if by_id, do: "superseded by #{by_id}", else: "superseded: the branch is deployed"

    from(d in DeployRequest,
      where: d.env_id == ^env_id and d.branch == ^branch and d.status == :pending
    )
    |> Repo.update_all(
      set: [
        status: :superseded,
        reason: reason,
        decided_by: actor_id,
        updated_at: DateTime.utc_now()
      ]
    )

    :ok
  end

  @doc "The id of the pending request of `(env_id, branch)`, or nil."
  def pending_id(env_id, branch),
    do:
      Repo.one(
        from(d in DeployRequest,
          where: d.env_id == ^env_id and d.branch == ^branch and d.status == :pending,
          select: d.id
        )
      )

  @doc "The dashboard link of a request (`KET_PUBLIC_URL` + `/<org>/<project>/<env>/deploy-requests/<id>`)."
  def url(%DeployRequest{} = d) do
    env = Tenancy.get_environment(d.env_id)
    prj = env && Tenancy.get_project(env.project_id)
    org = prj && Tenancy.get_org(prj.org_id)
    base = Keyword.get(Application.get_env(:ket, :boot, []), :public_url) || ""

    if org,
      do: "#{base}/#{org.slug}/#{prj.slug}/#{env.slug}/deploy-requests/#{d.id}",
      else: d.id
  end

  @doc "A request of the project by id (only in envs `env_ids`, or any with `:all`)."
  def get(project_id, id) do
    with {:ok, _} <- decode(id),
         %DeployRequest{} = d <- Repo.get(DeployRequest, id),
         %{project_id: ^project_id} <- Tenancy.get_environment(d.env_id) do
      {:ok, d}
    else
      _ -> {:error, Error.new(:not_found, "deploy request not found")}
    end
  end

  defp decode(id) when is_binary(id), do: Ket.ID.decode(id, "dpr")
  defp decode(_), do: :error

  @doc "Requests of `env_ids`, newest first; filters `status`, `branch`."
  def list(env_ids, opts) do
    from(d in DeployRequest, where: d.env_id in ^env_ids)
    |> then(&if(opts[:status], do: where(&1, [d], d.status == ^opts[:status]), else: &1))
    |> then(&if(opts[:branch], do: where(&1, [d], d.branch == ^opts[:branch]), else: &1))
    |> Page.query([desc: :inserted_at, desc: :id], opts[:limit], opts[:after])
  end

  @doc """
  Approves pending request `id` in target env `t` (see the moduledoc): `{:ok, request}` (applied or failed; one of
  source `forge_pr` stays pending until its pull request is merged).
  """
  def approve(%Actor{} = actor, t, id, reason) do
    with {:ok, d} <- pending(t, id),
         :ok <- interactive(actor),
         :ok <- second_member(actor, d),
         :ok <- grant(actor, t, d) do
      if d.source == :forge_pr,
        do: record_approval(d, actor.id, :ket),
        else: apply_unless_moved(actor, t, d, reason)
    end
  end

  defp apply_unless_moved(actor, t, d, reason) do
    case conflicts(t, d) do
      [] ->
        apply_request(actor, t, d, reason)

      slugs ->
        decide(
          d,
          :failed,
          actor,
          "conflicting scripts (deployed since the request): " <> Enum.join(slugs, ", ")
        )
    end
  end

  @doc "Records who approved pending request `d` and where (`:ket`, `:forge`), or that nobody does any more (nil)."
  @spec record_approval(DeployRequest.t(), String.t() | nil, atom() | nil) ::
          {:ok, DeployRequest.t()} | {:error, Error.t()}
  def record_approval(d, by, via) do
    now = DateTime.utc_now()

    from(x in DeployRequest, where: x.id == ^d.id and x.status == :pending)
    |> Repo.update_all(
      set: [approved_by: by, approved_via: via, approved_at: by && now, updated_at: now]
    )

    pending_or_error(d)
  end

  defp pending_or_error(d) do
    case Repo.get!(DeployRequest, d.id) do
      %{status: :pending} = d -> {:ok, d}
      %{status: now} -> {:error, Error.new(:conflict, "the deploy request is #{now}")}
    end
  end

  @doc """
  Applies pending request `b` of an env branch with the approval `approver` gave to the pull requests' requests `as`
  (14 §7.5; the caller checked `Ket.Scripts.GitDeploy.covered?/2` and the approver's permissions): those become
  `applied`, `b` is superseded by the first. `{:error, _}` when a script was deployed meanwhile: `b` stays pending.
  """
  @spec land(map(), DeployRequest.t(), [DeployRequest.t()], Actor.t(), String.t()) ::
          :ok | {:error, Error.t()}
  def land(t, b, [a | _] = as, approver, reason) do
    opts = [message: a.message, created_by: a.created_by, approved_by: approver.id]

    with [] <- conflicts(t, b),
         :ok <- decide_all(as, :applied, approver, reason),
         {:ok, _} <- GitDeploy.apply_changes(approver, t, b.changes, opts) do
      supersede(t.env_id, b.branch, a.id, approver.id)

      GitDeploy.record(
        approver.id,
        t.env_id,
        "approve #{a.id}: " <> GitDeploy.describe(b.changes),
        via: :remote,
        deploy_request_id: b.id
      )
    else
      [_ | _] = slugs ->
        {:error,
         Error.new(:conflict, "scripts deployed since the request: " <> Enum.join(slugs, ", "))}

      error ->
        error
    end
  end

  @doc "Decides every pending request of `ds` (`decide/4`); the first that is decided already stops it."
  @spec decide_all([DeployRequest.t()], atom(), Actor.t(), String.t()) ::
          :ok | {:error, Error.t()}
  def decide_all(ds, status, actor, reason) do
    Enum.reduce_while(ds, :ok, fn d, :ok ->
      case decide(d, status, actor, reason) do
        {:ok, _} -> {:cont, :ok}
        error -> {:halt, error}
      end
    end)
  end

  @doc "Whether every change of `d` is what runs in `env_id` now."
  @spec live?(String.t(), DeployRequest.t()) :: boolean()
  def live?(env_id, d) do
    Enum.all?(d.changes, fn c ->
      live = live_version(env_id, c["script"], c["track"], c["branch"] || "")
      if c["op"] == "end", do: live == nil, else: live == c["version"]
    end)
  end

  @doc "Rejects pending request `id` in target env `t`: nothing live changes."
  def reject(%Actor{} = actor, t, id, reason) do
    with {:ok, d} <- pending(t, id),
         :ok <- interactive(actor) do
      decide(
        d,
        :rejected,
        actor,
        reason || if(actor.id == d.created_by, do: "withdrawn", else: "rejected")
      )
    end
  end

  defp pending(t, id) do
    case get(t.project_id, id) do
      {:ok, %DeployRequest{env_id: env_id, status: :pending} = d} when env_id == t.env_id ->
        {:ok, d}

      {:ok, %DeployRequest{env_id: env_id} = d} when env_id == t.env_id ->
        {:error, Error.new(:conflict, "the deploy request is #{d.status}")}

      _ ->
        {:error, Error.new(:not_found, "deploy request not found")}
    end
  end

  # 03 §18: a member's own session, never a key or an agent token
  defp interactive(%Actor{kind: :member, key_id: nil}), do: :ok

  defp interactive(_),
    do:
      {:error,
       Error.new(:forbidden, "deploy requests are decided by a member in a dashboard session")}

  defp second_member(%Actor{id: id}, %DeployRequest{created_by: id}),
    do:
      {:error,
       Error.new(:forbidden, "a second member must approve: you wrote this deploy request")}

  defp second_member(_actor, _d), do: :ok

  defp grant(_actor, _t, %DeployRequest{cap_diff: diff}) when diff == %{}, do: :ok

  defp grant(actor, t, d) do
    if Authz.can?(actor, "scripts:grant", t),
      do: :ok,
      else:
        {:error,
         Error.new(:forbidden, "the request adds capabilities: approving needs scripts:grant", %{
           capabilities: d.cap_diff,
           permission: "scripts:grant"
         })}
  end

  # a script whose live version moved away from both the request's base and its target
  defp conflicts(t, d) do
    for c <- d.changes,
        live <- [live_version(t.env_id, c["script"], c["track"], c["branch"] || "")],
        conflict?(c, live),
        uniq: true,
        do: c["slug"]
  end

  # already where the request wants it: no conflict
  defp conflict?(%{"op" => "deploy", "version" => v}, v), do: false
  defp conflict?(%{"op" => "end"}, nil), do: false
  defp conflict?(c, live), do: live != c["base"]

  defp live_version(env_id, script_id, track, branch) do
    track = if track == "canary", do: :canary, else: :stable

    case Deployments.live(env_id, script_id, track, branch) do
      nil -> nil
      d -> d.script_version_id
    end
  end

  defp apply_request(actor, t, d, reason) do
    opts = [
      message: d.message || "deploy request #{d.id}",
      created_by: d.created_by,
      approved_by: actor.id
    ]

    # claimed first: a concurrent decision of the same request waits on the row, then finds it decided
    with {:ok, d} <- decide(d, :applied, actor, reason),
         {:ok, _} <- GitDeploy.apply_changes(actor, t, d.changes, opts) do
      :ok =
        GitDeploy.record(actor.id, t.env_id, "approve #{d.id}: " <> GitDeploy.describe(d.changes),
          deploy_request_id: d.id
        )

      {:ok, d}
    end
  end

  @doc false
  # only a still-pending request is decided: approve, reject and a push's supersede race on the row
  def decide(d, status, actor, reason) do
    from(x in DeployRequest, where: x.id == ^d.id and x.status == :pending)
    |> Repo.update_all(
      set: [
        status: status,
        decided_by: actor.id,
        reason: reason || d.reason,
        updated_at: DateTime.utc_now()
      ]
    )
    |> case do
      {1, _} ->
        {:ok, Repo.get!(DeployRequest, d.id)}

      {0, _} ->
        %{status: now} = Repo.get!(DeployRequest, d.id)
        {:error, Error.new(:conflict, "the deploy request is #{now}")}
    end
  end
end
