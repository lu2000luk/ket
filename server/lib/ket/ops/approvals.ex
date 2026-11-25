defmodule Ket.Ops.Approvals do
  @moduledoc """
  Generic approval requests on protected environments (01 §4.5, 05 §18; `apr_`, table `approval_requests`).

  An Op declared `approval: true` (`Ket.Op`) is gated where its target environment's `settings.require_approval`
  (set by `environments.protection_update`) lists the Op's permission, e.g. `flags:write`. `gate/5` runs in
  `Ket.Ops.run/4` after the input cast and before the transaction: for any caller but `system` (the scheduled
  changes and rollout steps that were themselves gated when created) it checks the target and the caller's
  permission, stores the call (op name, the caller's params, `approval_base/2` of the Op as `base`, the input's
  `comment`, `subject` = its flag `key`) as a `pending` request, audits `approval_requests.request`, fires the
  `approval.requested` webhook and answers `approval_required` with the request in `details.approval_request`.
  An identical pending request of the same caller is returned instead of a second one (a script retrying).
  Dry runs and inputs the Op calls `approval_exempt?/1` pass the gate.

  `approve/4` (Op `approval_requests.approve`): a member in a dashboard session (no key, no agent; never the
  requester) with the request's permission on the environment runs the stored call through `Ket.Ops.run/4` as
  themselves on behalf of the requester (`opts[:approval_request]`, so the gate lets it through and its audit
  entry names the request). The request becomes `applied` with the Op's output in `result`, or `failed` with the
  error (a change that no longer applies, or a `base` that moved: the flag changed since the request, unless the
  approver passes `force`). `reject/4`: another member rejects it, or its requester withdraws it. A pending
  request expires after #{14} days (`expired` when someone tries to decide it). Every decision fires
  `approval.decided`.
  """
  import Ecto.Query, only: [from: 2, where: 3]

  alias Ket.{Actor, Error, Repo, Tenancy}
  alias Ket.Ops.Approvals.Request
  alias Ket.Repo.Page

  @ttl_s 14 * 86_400

  # --- the gate -----------------------------------------------------------------------------------------------

  @doc false
  # called by Ket.Ops.run/4 for every Op (see the moduledoc)
  def gate(%{approval: true} = op, %Actor{kind: kind} = actor, params, input, opts)
      when kind != :system do
    if opts[:approval_request] || exempt?(op, input),
      do: :ok,
      else: gate_target(op, actor, params, input)
  end

  def gate(_op, _actor, _params, _input, _opts), do: :ok

  defp exempt?(op, input) do
    Map.get(input, :dry_run) == true or
      (callback?(op, :approval_exempt?, 1) and op.module.approval_exempt?(input))
  end

  defp gate_target(op, actor, params, input) do
    # an unknown target or a missing permission fails on the normal path, with the normal error
    perm = permission(op, input)

    with {:ok, %{env: %{} = env} = t} <- Ket.Ops.resolve(op.scope, input),
         true <- perm in protected(env),
         :ok <- Ket.Ops.authorize(actor, op, t, input),
         true <- perm == op.permission or Ket.Authz.can?(actor, perm, t) do
      request(op, actor, params, input, t, perm)
    else
      _ -> :ok
    end
  end

  defp callback?(op, fun, arity),
    do: Code.ensure_loaded?(op.module) and function_exported?(op.module, fun, arity)

  defp permission(op, input) do
    if callback?(op, :approval_permission, 1),
      do: op.module.approval_permission(input),
      else: op.permission
  end

  defp protected(env), do: List.wrap((env.settings || %{})["require_approval"])

  defp request(op, actor, params, input, t, perm) do
    params = json(params)
    now = DateTime.utc_now()

    fun = fn ->
      case existing(t.env_id, op.name, params, actor) do
        %Request{} = r -> {:ok, r}
        nil -> create(op, actor, params, input, t, now, perm)
      end
    end

    case if(Repo.in_transaction?(), do: fun.(), else: Repo.transact_write(fun)) do
      {:ok, r} ->
        {:error,
         Error.new(
           :approval_required,
           "environment #{t.env.slug} requires approval for #{perm}: request #{r.id} waits for a second member",
           %{approval_request: render(r)}
         )}

      {:error, _} = error ->
        error
    end
  end

  defp create(op, actor, params, input, t, now, perm) do
    with {:ok, r} <- insert(op, actor, params, input, t, now, perm),
         :ok <- audit(r, actor, t, "approval_requests.request", %{op: [nil, op.name]}) do
      webhook("approval.requested", r, actor, %{
        requested_by: r.requested_by,
        comment: r.comment,
        expires_at: r.expires_at
      })

      {:ok, r}
    end
  end

  defp existing(env_id, op, params, actor) do
    from(r in Request,
      where:
        r.env_id == ^env_id and r.status == :pending and r.op == ^op and
          r.requested_by == ^actor_id(actor),
      order_by: [desc: r.inserted_at]
    )
    |> Repo.all()
    |> Enum.find(&(&1.params == params))
  end

  defp insert(op, actor, params, input, t, now, perm) do
    base =
      if callback?(op, :approval_base, 2),
        do: op.module.approval_base(input, t)

    %Request{
      org_id: t.org_id,
      project_id: t.project_id,
      env_id: t.env_id,
      op: op.name,
      permission: perm,
      params: params,
      subject: subject(input),
      base: base && json(base),
      status: :pending,
      comment: comment(input),
      requested_by: actor_id(actor),
      requested_kind: Atom.to_string(actor.kind),
      expires_at: DateTime.add(now, @ttl_s)
    }
    |> Ecto.Changeset.change()
    |> Repo.insert()
    |> result()
  end

  defp subject(input), do: if(is_binary(Map.get(input, :key)), do: input.key)

  defp comment(input) do
    case Map.get(input, :comment) do
      c when is_binary(c) -> String.slice(c, 0, 500)
      _ -> nil
    end
  end

  # --- reads --------------------------------------------------------------------------------------------------

  @doc "A request of the environment by `apr_` id."
  @spec get(String.t(), String.t()) :: {:ok, Request.t()} | {:error, Error.t()}
  def get(env_id, id) do
    with {:ok, _} <- decode(id),
         %Request{env_id: ^env_id} = r <- Repo.get(Request, id) do
      {:ok, r}
    else
      _ -> {:error, Error.new(:not_found, "approval request not found")}
    end
  end

  defp decode(id) when is_binary(id), do: Ket.ID.decode(id, "apr")
  defp decode(_), do: :error

  @doc "One page of the environment's requests, newest first; opts `status`, `op`, `subject`, `limit`, `after`."
  @spec page(String.t(), keyword()) :: {:ok, Page.page()} | {:error, Error.t()}
  def page(env_id, opts) do
    from(r in Request, where: r.env_id == ^env_id)
    |> filter(:status, opts[:status])
    |> filter(:op, opts[:op])
    |> filter(:subject, opts[:subject])
    |> Page.query([desc: :inserted_at, desc: :id], opts[:limit], opts[:after])
  end

  defp filter(q, _field, nil), do: q
  defp filter(q, :status, v), do: where(q, [r], r.status == ^v)
  defp filter(q, :op, v), do: where(q, [r], r.op == ^v)
  defp filter(q, :subject, v), do: where(q, [r], r.subject == ^v)

  # --- decisions ----------------------------------------------------------------------------------------------

  @doc """
  Approves pending request `id` of target `t` (`Ket.Ops` target): runs its stored call (see the moduledoc). Opts:
  `force` (skip the base check), `reason`, `now`, `ip`, `user_agent`. Returns the decided request (`applied`,
  `failed` or `expired`).
  """
  @spec approve(Actor.t(), map(), String.t(), keyword()) ::
          {:ok, Request.t()} | {:error, Error.t()}
  def approve(%Actor{} = actor, t, id, opts \\ []) do
    now = opts[:now] || DateTime.utc_now()

    with {:ok, r} <- pending(t.env_id, id),
         :ok <- interactive(actor),
         :ok <- second_member(actor, r),
         {:ok, op} <- registered(r.op),
         :ok <- permitted(actor, r, t) do
      cond do
        DateTime.compare(r.expires_at, now) != :gt ->
          decide(r, :expired, actor, t, now, reason: "expired before a decision")

        opts[:force] != true and moved?(op, r, t) ->
          decide(r, :failed, actor, t, now,
            reason: "the change's target changed since the request; ask again or force",
            error: %{"code" => "conflict", "message" => "changed since the request"}
          )

        true ->
          run(op, actor, r, t, now, opts)
      end
    end
  end

  @doc "Rejects pending request `id` (its requester withdraws it). Opts `reason`, `now`."
  @spec reject(Actor.t(), map(), String.t(), keyword()) ::
          {:ok, Request.t()} | {:error, Error.t()}
  def reject(%Actor{} = actor, t, id, opts \\ []) do
    now = opts[:now] || DateTime.utc_now()
    own? = fn r -> r.requested_by == actor_id(actor) end

    with {:ok, r} <- pending(t.env_id, id),
         :ok <- interactive(actor),
         :ok <- if(own?.(r), do: :ok, else: permitted(actor, r, t)) do
      reason = opts[:reason] || if(own?.(r), do: "withdrawn", else: "rejected")
      decide(r, :rejected, actor, t, now, reason: reason)
    end
  end

  defp run(op, actor, r, t, now, opts) do
    as = %{actor | on_behalf_of: r.requested_by}
    call = [approval_request: r.id, ip: opts[:ip], user_agent: opts[:user_agent]]

    case Ket.Ops.run(op.name, as, r.params, call) do
      {:ok, out} ->
        decide(r, :applied, actor, t, now, reason: opts[:reason], result: out)

      {:error, %Error{} = e} ->
        decide(r, :failed, actor, t, now,
          reason: opts[:reason] || e.message,
          error: %{"code" => Atom.to_string(e.code), "message" => e.message}
        )
    end
  end

  # the call's base (e.g. the flag state version) now; a request without one never conflicts
  defp moved?(_op, %Request{base: nil}, _t), do: false

  defp moved?(op, r, t) do
    case Ket.Ops.cast_input(op, r.params) do
      {:ok, input} -> json(op.module.approval_base(input, t)) != r.base
      _ -> true
    end
  end

  defp decide(r, status, actor, t, now, fields) do
    changes = %{
      status: status,
      decided_by: actor_id(actor),
      decided_at: now,
      reason: fields[:reason],
      result: safe_json(fields[:result]),
      error: fields[:error]
    }

    with {:ok, r} <- r |> Ecto.Changeset.change(changes) |> Repo.update() |> result(),
         :ok <-
           audit(r, actor, t, "approval_requests.decide", %{
             status: [:pending, status],
             op: [nil, r.op]
           }) do
      webhook("approval.decided", r, actor, %{
        status: status,
        decided_by: r.decided_by,
        reason: r.reason
      })

      {:ok, r}
    end
  end

  defp pending(env_id, id) do
    case get(env_id, id) do
      {:ok, %Request{status: :pending} = r} -> take(r)
      {:ok, r} -> {:error, Error.new(:conflict, "the approval request is #{r.status}")}
      error -> error
    end
  end

  # a no-op compare-and-set that row-locks the request for the decision's transaction: a second approver (or a
  # racing reject) waits, then finds it decided
  defp take(r) do
    from(x in Request, where: x.id == ^r.id and x.status == :pending)
    |> Repo.update_all(set: [status: :pending])
    |> case do
      {1, _} -> {:ok, r}
      {0, _} -> {:error, Error.new(:conflict, "the approval request was decided meanwhile")}
    end
  end

  # like deploy requests (03 §18): a member's own session, never a key, a script or an agent token
  defp interactive(%Actor{kind: :member, key_id: nil}), do: :ok

  defp interactive(_),
    do:
      {:error,
       Error.new(:forbidden, "approval requests are decided by a member in a dashboard session")}

  defp second_member(actor, r) do
    if r.requested_by == actor_id(actor),
      do:
        {:error, Error.new(:forbidden, "a second member must approve: you requested this change")},
      else: :ok
  end

  defp registered(name) do
    case Ket.Ops.fetch(name) do
      {:ok, op} -> {:ok, op}
      :error -> {:error, Error.new(:not_found, "op #{name} no longer exists")}
    end
  end

  defp permitted(actor, r, t) do
    if Ket.Authz.can?(actor, r.permission, t),
      do: :ok,
      else:
        {:error,
         Error.new(:forbidden, "deciding this request needs #{r.permission}", %{
           permission: r.permission
         })}
  end

  # --- output -------------------------------------------------------------------------------------------------

  @doc "The API shape of a request (`approval_requests.*` Ops, `details.approval_request`)."
  @spec render(Request.t()) :: map()
  def render(%Request{} = r),
    do: %{
      id: r.id,
      env_id: r.env_id,
      op: r.op,
      permission: r.permission,
      subject: r.subject,
      params: r.params,
      status: r.status,
      comment: r.comment,
      requested_by: r.requested_by,
      requested_kind: r.requested_kind,
      decided_by: r.decided_by,
      decided_at: r.decided_at,
      reason: r.reason,
      result: r.result,
      error: r.error,
      url: url(r),
      expires_at: r.expires_at,
      created_at: r.inserted_at,
      updated_at: r.updated_at
    }

  # the dashboard page of a request (`KET_PUBLIC_URL` + `/<org>/<project>/environments/<env>/approvals/<id>`)
  defp url(r) do
    env = Tenancy.get_environment(r.env_id)
    prj = env && Tenancy.get_project(env.project_id)
    org = prj && Tenancy.get_org(prj.org_id)
    base = Keyword.get(Application.get_env(:ket, :boot, []), :public_url) || ""

    if org,
      do: "#{base}/#{org.slug}/#{prj.slug}/environments/#{env.slug}/approvals/#{r.id}",
      else: r.id
  end

  # --- helpers ------------------------------------------------------------------------------------------------

  defp audit(r, actor, t, op, changes) do
    %{
      org_id: t.org_id,
      project_id: t.project_id,
      env_id: t.env_id,
      actor_kind: Atom.to_string(actor.kind),
      actor_id: actor_id(actor),
      on_behalf_of: actor.on_behalf_of,
      op: op,
      resource_type: "approval_requests",
      resource_id: r.id,
      changes: Map.put(changes, :subject, [nil, r.subject]),
      request_id: actor.request_id
    }
    |> Ket.Audit.record()
    |> case do
      {:ok, _} -> :ok
      {:error, _} -> {:error, Error.new(:internal, "audit insert failed")}
    end
  end

  defp webhook(type, r, actor, extra) do
    Ket.Webhooks.enqueue(
      type,
      r.env_id,
      actor,
      Map.merge(%{approval_request_id: r.id, op: r.op, subject: r.subject}, extra)
    )
  end

  defp json(term), do: term |> Jason.encode!() |> Jason.decode!()

  # an Op's output as stored JSON; nil when it does not encode
  defp safe_json(nil), do: nil

  defp safe_json(term) do
    case Jason.encode(term) do
      {:ok, s} -> Jason.decode!(s)
      _ -> nil
    end
  end

  defp actor_id(%Actor{id: id, kind: kind}), do: id || Atom.to_string(kind)

  defp result({:ok, _} = ok), do: ok
  defp result({:error, %Ecto.Changeset{} = cs}), do: {:error, Error.from_changeset(cs)}
end
