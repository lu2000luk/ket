defmodule Ket.Ops.Proposals do
  @moduledoc """
  Action proposals (07 §4.7, A5): one table for confirmations of model calls (MCP now, the agent with #110). A
  model's call of a confirmation-gated Op (`Ket.Ops` answers `confirmation_required` with `details.confirm`) is
  stored here `pending` for 10 minutes; a human confirms it and the same call then runs once.

  * `approve_form/2`: an MCP client's form elicitation was accepted (the client's own UI, by its user).
  * `decide/5`: a member in a dashboard session approves or rejects it on `/approve/<id>` (URL elicitation and the
    `confirmation_required` fallback). Policy `url` / `form`: only the member the call acts for (the elicitation
    phishing rule); `second_member` (protected production): only a different member. The decider must hold the
    gated Op's permission on its target. A model never decides: no key, no agent, no MCP token.
  * `claim/2`: the approved proposal is taken (`approved → applied`, atomic: single use) by a call whose argument
    digest matches; `finish/2` stores the Op's output or error (`failed`).

  An approved proposal must be used within 10 minutes of its approval. A pending one past `expires_at` reads as
  `expired`.
  """
  import Ecto.Query

  alias Ket.{Actor, Error, Repo, Tenancy}
  alias Ket.Ops.Catalog
  alias Ket.Ops.Proposals.Proposal
  alias Ket.Repo.Page

  @ttl 600
  @by_name Map.new(Proposal.statuses(), &{Atom.to_string(&1), &1})

  @doc "SHA-256 of the canonical JSON of `args` (keys sorted at every level), the digest a proposal binds."
  @spec digest(term()) :: binary()
  def digest(args), do: :crypto.hash(:sha256, canonical(args))

  @doc false
  def canonical(term), do: term |> sort() |> Jason.encode!()

  defp sort(%{__struct__: _} = s), do: s

  defp sort(%{} = m),
    do:
      m
      |> Enum.map(fn {k, v} -> {to_string(k), sort(v)} end)
      |> Enum.sort()
      |> Jason.OrderedObject.new()

  defp sort(l) when is_list(l), do: Enum.map(l, &sort/1)
  defp sort(v), do: v

  @doc "The member a model actor acts for (the proposal's `requested_for`), nil for a service account or app key."
  @spec member_of(Actor.t()) :: String.t() | nil
  def member_of(%Actor{kind: :member, id: id}), do: id
  def member_of(%Actor{on_behalf_of: id}), do: id

  @doc """
  Stores a pending proposal: `attrs` `tool` (the called Op's name), `op` (the gated `%Ket.Op{}`), `args` (the
  call's arguments), `target` (the gated Op's `Ket.Ops` target, or nil), `policy`, `dry_run` (map), `source`; for
  the agent (#111) also `run_id`, `call_id`, `undo_of` (the proposal an undo reverts) and `ttl` (seconds, default
  600: an agent card waits as long as its run).
  """
  @spec create(Actor.t(), map()) :: {:ok, Proposal.t()} | {:error, Error.t()}
  def create(%Actor{} = actor, attrs) do
    t = attrs[:target] || %{org_id: actor.org_id, project_id: nil, env_id: nil}
    now = DateTime.utc_now()

    %Proposal{
      org_id: t.org_id,
      project_id: t.project_id,
      env_id: t.env_id,
      source: attrs[:source] || :mcp,
      run_id: attrs[:run_id],
      call_id: attrs[:call_id],
      undo_of: attrs[:undo_of],
      actor_key_id: actor.key_id,
      requested_for: member_of(actor),
      tool: attrs.tool,
      op: attrs.op.name,
      input: Catalog.json(attrs.args),
      input_digest: digest(attrs.args),
      dry_run: attrs[:dry_run] || %{},
      risk: attrs.op.risk,
      policy: attrs.policy,
      status: :pending,
      expires_at: DateTime.add(now, attrs[:ttl] || @ttl)
    }
    |> Ecto.Changeset.change()
    |> Repo.insert()
    |> case do
      {:ok, p} -> {:ok, p}
      {:error, _} -> {:error, Error.new(:internal, "could not store the proposal")}
    end
  end

  @doc "A proposal by id (any org; callers check the actor), or `not_found`."
  @spec fetch(term()) :: {:ok, Proposal.t()} | {:error, Error.t()}
  def fetch(id) do
    with {:ok, _} <- Ket.ID.decode(id, "prp"),
         %Proposal{} = p <- Repo.get(Proposal, id) do
      {:ok, p}
    else
      _ -> {:error, Error.new(:not_found, "no such proposal")}
    end
  end

  @doc "Proposal `id` of org `org_id`, or `not_found`."
  @spec get(String.t(), String.t()) :: {:ok, Proposal.t()} | {:error, Error.t()}
  def get(org_id, id) do
    case fetch(id) do
      {:ok, %Proposal{org_id: ^org_id} = p} -> {:ok, p}
      _ -> {:error, Error.new(:not_found, "no such proposal")}
    end
  end

  @doc "Org `org_id`'s proposals, newest first, paged; opts `status`, `requested_for`, `limit`, `after`."
  @spec page(String.t(), keyword()) ::
          {:ok, {[Proposal.t()], String.t() | nil}} | {:error, Error.t()}
  def page(org_id, opts) do
    q = from(p in Proposal, where: p.org_id == ^org_id)

    q =
      if opts[:requested_for],
        do: where(q, [p], p.requested_for == ^opts[:requested_for]),
        else: q

    q = if opts[:actor_key_id], do: where(q, [p], p.actor_key_id == ^opts[:actor_key_id]), else: q

    q =
      case opts[:status] do
        nil ->
          q

        "expired" ->
          where(
            q,
            [p],
            p.status == :expired or (p.status == :pending and p.expires_at <= ^DateTime.utc_now())
          )

        s ->
          where(q, [p], p.status == ^Map.fetch!(@by_name, s))
      end

    Page.query(q, [desc: :inserted_at, desc: :id], opts[:limit], opts[:after])
  end

  @doc "The status a reader sees: a pending proposal past `expires_at` is `expired`."
  @spec status(Proposal.t(), DateTime.t()) :: atom()
  def status(proposal, now \\ DateTime.utc_now())

  def status(%Proposal{status: :pending, expires_at: at}, now) do
    if DateTime.compare(at, now) == :gt, do: :pending, else: :expired
  end

  def status(%Proposal{status: s}, _now), do: s

  @doc """
  The dashboard page where a member decides proposal `p`: `<public URL>/approve/<prp_id>?org=<org_id>` (no
  credential in it: the page needs a member session).
  """
  @spec approve_url(String.t(), Proposal.t()) :: String.t()
  def approve_url(base, %Proposal{id: id, org_id: org}), do: "#{base}/approve/#{id}?org=#{org}"

  @doc "A proposal as the `proposals.*` Ops answer it."
  @spec render(Proposal.t(), String.t()) :: map()
  def render(%Proposal{} = p, base \\ public_base()) do
    %{
      id: p.id,
      org_id: p.org_id,
      project_id: p.project_id,
      env_id: p.env_id,
      source: to_string(p.source),
      tool: p.tool,
      op: p.op,
      input: p.input,
      dry_run: p.dry_run,
      risk: to_string(p.risk),
      policy: to_string(p.policy),
      status: to_string(status(p)),
      requested_for: p.requested_for,
      actor_key_id: p.actor_key_id,
      decided_by: p.decided_by,
      decided_via: p.decided_via,
      decision_note: p.decision_note,
      decided_at: p.decided_at,
      result: p.result,
      approve_url: approve_url(base, p),
      expires_at: p.expires_at,
      created_at: p.inserted_at,
      updated_at: p.updated_at
    }
  end

  @doc false
  def public_base do
    case Application.get_env(:ket, :boot, [])[:public_url] do
      url when is_binary(url) -> String.trim_trailing(url, "/")
      _ -> ""
    end
  end

  # --- decisions ----------------------------------------------------------------------------------------------

  @doc "An accepted MCP form elicitation: `pending → approved` (via `mcp_form`) for member `member_id`."
  @spec approve_form(Proposal.t(), String.t() | nil, String.t() | nil) ::
          {:ok, Proposal.t()} | {:error, Error.t()}
  def approve_form(%Proposal{} = p, member_id, note \\ nil),
    do: transition(p, :pending, :approved, member_id, "mcp_form", note)

  @doc "A declined or cancelled elicitation: `pending → rejected`."
  @spec reject_form(Proposal.t(), String.t() | nil) :: {:ok, Proposal.t()} | {:error, Error.t()}
  def reject_form(%Proposal{} = p, member_id),
    do: transition(p, :pending, :rejected, member_id, "mcp_form", nil)

  @doc """
  A dashboard decision (`proposals.approve` / `proposals.reject`) by `actor` on proposal `id` of `org_id`; see the
  moduledoc for who may decide. The requester may always reject (withdraw) their own proposal.
  """
  @spec decide(Actor.t(), String.t(), String.t(), :approve | :reject, String.t() | nil) ::
          {:ok, Proposal.t()} | {:error, Error.t()}
  def decide(%Actor{} = actor, org_id, id, action, note) do
    with :ok <- human(actor),
         {:ok, p} <- get(org_id, id),
         :ok <- pending(p),
         :ok <- may_decide(actor, p, action) do
      to = if action == :approve, do: :approved, else: :rejected
      transition(p, :pending, to, actor.id, "dashboard", note)
    end
  end

  defp human(%Actor{kind: :member, key_id: nil}), do: :ok

  defp human(_actor),
    do: {:error, Error.new(:forbidden, "only a member in a dashboard session decides proposals")}

  defp pending(p) do
    case status(p) do
      :pending -> :ok
      :expired -> {:error, Error.new(:gone, "the proposal expired: ask for the change again")}
      s -> {:error, Error.new(:conflict, "the proposal is already #{s}")}
    end
  end

  defp may_decide(actor, %Proposal{requested_for: requester} = p, :reject) do
    if actor.id == requester, do: :ok, else: permitted(actor, p)
  end

  defp may_decide(
         actor,
         %Proposal{policy: :second_member, requested_for: requester} = p,
         :approve
       ) do
    if actor.id == requester,
      do: {:error, Error.new(:forbidden, "a second member must approve this change")},
      else: permitted(actor, p)
  end

  defp may_decide(actor, %Proposal{requested_for: requester} = p, :approve) do
    if requester in [nil, actor.id],
      do: permitted(actor, p),
      else:
        {:error, Error.new(:forbidden, "only the member who asked for it approves this change")}
  end

  defp permitted(actor, p) do
    {:ok, op} = Ket.Ops.fetch(p.op)
    env = p.env_id && Tenancy.get_environment(p.env_id)
    target = %{org_id: p.org_id, project_id: p.project_id, env_id: p.env_id, env: env}

    if Ket.Authz.can?(%{actor | org_id: p.org_id}, op.permission, target),
      do: :ok,
      else:
        {:error,
         Error.new(:forbidden, "missing permission #{op.permission}", %{permission: op.permission})}
  end

  defp transition(p, from, to, member_id, via, note) do
    now = DateTime.utc_now()

    set = [
      status: to,
      decided_by: member_id,
      decided_via: via,
      decided_at: now,
      decision_note: note && String.slice(note, 0, 500),
      updated_at: now
    ]

    # the approved call has its own 10 minutes
    set =
      if to == :approved, do: Keyword.put(set, :expires_at, DateTime.add(now, @ttl)), else: set

    case Repo.update_all(
           from(x in Proposal,
             where: x.id == ^p.id and x.status == ^from and x.expires_at > ^now
           ),
           set: set
         ) do
      {1, _} -> {:ok, Repo.get(Proposal, p.id)}
      _ -> {:error, Error.new(:conflict, "the proposal is no longer #{from}")}
    end
  end

  @doc """
  Takes approved proposal `p` for one run of the call whose arguments digest to `digest` by `actor` (the same
  member, or the same key for a service account): `approved → applied`, once. `{:error, _}` when it is not
  approved, expired, someone else's or for other arguments.
  """
  @spec claim(Proposal.t(), Actor.t(), binary()) :: {:ok, Proposal.t()} | {:error, Error.t()}
  def claim(%Proposal{} = p, %Actor{} = actor, digest) do
    now = DateTime.utc_now()

    cond do
      not owner?(p, actor) ->
        {:error, Error.new(:forbidden, "the proposal belongs to another caller")}

      not Plug.Crypto.secure_compare(p.input_digest, digest) ->
        {:error, Error.new(:invalid_input, "the arguments differ from the approved proposal")}

      true ->
        case Repo.update_all(
               from(x in Proposal,
                 where: x.id == ^p.id and x.status == :approved and x.expires_at > ^now
               ),
               set: [status: :applied, updated_at: now]
             ) do
          {1, _} -> {:ok, %{p | status: :applied}}
          _ -> {:error, unusable(p)}
        end
    end
  end

  defp owner?(%Proposal{requested_for: nil, actor_key_id: key}, actor), do: key == actor.key_id
  defp owner?(%Proposal{requested_for: m}, actor), do: m == member_of(actor)

  defp unusable(p) do
    case status(Repo.get(Proposal, p.id) || p) do
      :pending -> Error.new(:confirmation_required, "the proposal is not approved yet")
      :approved -> Error.new(:gone, "the approval expired: ask for the change again")
      :rejected -> Error.new(:forbidden, "the proposal was rejected")
      s -> Error.new(:conflict, "the proposal is #{s}")
    end
  end

  @doc "Records the outcome of a claimed proposal's run: the output (`applied`) or the error (`failed`)."
  @spec finish(Proposal.t(), {:ok, term()} | {:error, Error.t()}) :: :ok
  def finish(%Proposal{id: id}, result) do
    {status, stored} =
      case result do
        {:ok, out} ->
          {:applied, %{"output" => Catalog.json(out)}}

        {:error, %Error{} = e} ->
          {:failed, %{"error" => %{"code" => to_string(e.code), "message" => e.message}}}
      end

    Repo.update_all(from(x in Proposal, where: x.id == ^id),
      set: [status: status, result: stored, updated_at: DateTime.utc_now()]
    )

    :ok
  end

  # --- agent cards (#111) -------------------------------------------------------------------------------------

  @doc "Stores the inverse call of applied proposal `id` (its `op` and `input`), what an undo runs."
  @spec set_undo(String.t(), map()) :: :ok
  def set_undo(id, %{} = undo) do
    Repo.update_all(from(x in Proposal, where: x.id == ^id),
      set: [undo: undo, updated_at: DateTime.utc_now()]
    )

    :ok
  end

  @doc "Applied proposal `id` was reverted by its undo: `applied → undone` (once)."
  @spec mark_undone(String.t()) :: :ok | {:error, Error.t()}
  def mark_undone(id) do
    case Repo.update_all(from(x in Proposal, where: x.id == ^id and x.status == :applied),
           set: [status: :undone, updated_at: DateTime.utc_now()]
         ) do
      {1, _} -> :ok
      _ -> {:error, Error.new(:conflict, "the change is no longer applied")}
    end
  end

  @doc "Pending proposals `ids` the member answered otherwise (a new message, a cancel): `pending → rejected`."
  @spec withdraw([String.t()], String.t()) :: :ok
  def withdraw([], _note), do: :ok

  def withdraw(ids, note) do
    now = DateTime.utc_now()

    Repo.update_all(from(x in Proposal, where: x.id in ^ids and x.status == :pending),
      set: [
        status: :rejected,
        decided_via: "agent",
        decision_note: note,
        decided_at: now,
        updated_at: now
      ]
    )

    :ok
  end
end
