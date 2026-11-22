defmodule Ket.Flags.Schedules do
  @moduledoc """
  Scheduled flag changes (05 §5.3): a `patch` of one flag's state in one environment (the `flags.update` state
  fields plus `enabled`, string keys) applied at `run_at`.

  The patch is validated at creation (applied in a rolled-back transaction, `Ket.Flags.Store.preview/2`) and again
  when it applies. `tick/1` (`Ket.Flags.Jobs.RolloutTick`, every minute) applies every pending change whose
  `run_at` has passed (at most #{500} per tick) through `Ket.Flags.Store.patch/4` as actor `system` on behalf of
  the change's creator: one new state version, revisioned (the revision carries no comment; the audit entry
  `flags.scheduled_change_applied` names the change), `config_version` bumped. Changes due in the same minute apply
  in `inserted_at` order. The status moves `pending → applied` by compare-and-set in the applying transaction, so
  a change applies once even when two ticks overlap. A change that no longer applies (the flag was archived, a rule
  it names is gone, a variant was removed) is `failed` with the error, audited
  (`flags.scheduled_change_failed`) and announced (webhook `flag.scheduled_change_failed`). Because the rows are in
  the app DB and the tick applies everything overdue, a change whose minute passed while no node ran applies on
  the first tick after the restart.

  `update/5` reschedules or edits a pending change (validated again), `cancel/4` cancels one.
  """

  import Ecto.Query, only: [from: 2, where: 3]

  alias Ket.{Actor, Error, Repo, Tenancy}
  alias Ket.Flags.{Check, Flag, ScheduledChange, Store}

  @per_tick 500
  @max_ahead_s 366 * 86_400
  @max_comment 500
  @patch_keys Enum.map(Check.state_fields(), &Atom.to_string/1)

  # --- reads --------------------------------------------------------------------------------------------------

  @doc "A change of the environment by `fsc_` id, with `key` filled."
  @spec get(String.t(), String.t()) :: {:ok, ScheduledChange.t()} | {:error, Error.t()}
  def get(env_id, id) do
    with {:ok, _} <- decode(id),
         %ScheduledChange{} = c <- Repo.one(from(c in changes(env_id), where: c.id == ^id)) do
      {:ok, c}
    else
      _ -> {:error, Error.new(:not_found, "scheduled change not found")}
    end
  end

  defp decode(id) when is_binary(id), do: Ket.ID.decode(id, "fsc")
  defp decode(_), do: :error

  @doc "One page of the env's changes by `run_at` (then id); opts `key`, `status`, `limit`, `after`."
  @spec page(String.t(), keyword()) :: {:ok, Repo.Page.page()} | {:error, Error.t()}
  def page(env_id, opts) do
    q = changes(env_id)
    q = if opts[:key], do: where(q, [c, f], f.key == ^opts[:key]), else: q
    q = if opts[:status], do: where(q, [c], c.status == ^opts[:status]), else: q
    Repo.Page.query(q, [asc: :run_at, asc: :id], opts[:limit], opts[:after])
  end

  defp changes(env_id),
    do:
      from(c in ScheduledChange,
        join: f in Flag,
        on: f.id == c.flag_id,
        where: c.env_id == ^env_id,
        select_merge: %{key: f.key}
      )

  # --- writes -------------------------------------------------------------------------------------------------

  @doc """
  Schedules `attrs.patch` (state fields and/or `enabled`) for flag `key` at `attrs.run_at` (a `DateTime` after
  `now`, at most a year ahead); `attrs.comment` is optional. The patch must apply to the flag's current state.
  """
  @spec create(String.t(), String.t(), map(), Actor.t(), DateTime.t()) ::
          {:ok, ScheduledChange.t()} | {:error, Error.t()}
  def create(env_id, key, attrs, actor, now \\ DateTime.utc_now()) do
    tx(fn ->
      with {:ok, env} <- env(env_id),
           {:ok, flag} <- Store.get_definition(env.project_id, key),
           {:ok, run_at} <- run_at(attrs[:run_at], now),
           {:ok, patch} <- check_patch(attrs[:patch]),
           {:ok, comment} <- comment(attrs[:comment]),
           :ok <- applies(env.id, key, patch, actor) do
        %ScheduledChange{
          flag_id: flag.id,
          env_id: env.id,
          status: :pending,
          created_by: actor_id(actor)
        }
        |> Ecto.Changeset.change(run_at: run_at, patch: patch, comment: comment)
        |> Repo.insert()
        |> result()
        |> with_key(key)
      end
    end)
  end

  @doc "Changes `run_at`, `patch` and/or `comment` of a pending change (checked as at create)."
  @spec update(String.t(), String.t(), map(), Actor.t(), DateTime.t()) ::
          {:ok, ScheduledChange.t()} | {:error, Error.t()}
  def update(env_id, id, attrs, actor, now \\ DateTime.utc_now()) do
    tx(fn ->
      with {:ok, c} <- get(env_id, id),
           :ok <- pending(c, "update"),
           :ok <- take(c),
           {:ok, run_at} <- given(attrs[:run_at], c.run_at, &run_at(&1, now)),
           {:ok, patch} <- given(attrs[:patch], c.patch, &check_patch/1),
           {:ok, comment} <- comment(Map.get(attrs, :comment, c.comment)),
           :ok <- applies(env_id, c.key, patch, actor) do
        c
        |> Ecto.Changeset.change(run_at: run_at, patch: patch, comment: comment)
        |> Repo.update()
        |> result()
        |> with_key(c.key)
      end
    end)
  end

  # a field the update leaves out keeps its value
  defp given(nil, current, _check), do: {:ok, current}
  defp given(value, _current, check), do: check.(value)

  @doc "Cancels a pending change."
  @spec cancel(String.t(), String.t(), Actor.t(), String.t() | nil) ::
          {:ok, ScheduledChange.t()} | {:error, Error.t()}
  def cancel(env_id, id, actor, comment \\ nil) do
    tx(fn ->
      with {:ok, c} <- get(env_id, id),
           :ok <- pending(c, "cancel"),
           :ok <- take(c),
           {:ok, comment} <- comment(comment || c.comment) do
        c
        |> Ecto.Changeset.change(
          status: :cancelled,
          cancelled_by: actor_id(actor),
          comment: comment
        )
        |> Repo.update()
        |> result()
        |> with_key(c.key)
      end
    end)
  end

  # --- the tick -----------------------------------------------------------------------------------------------

  @doc """
  Applies every pending change due at `now` (at most #{@per_tick}; same minute: `inserted_at` order). Returns
  `{applied, failed}`.
  """
  @spec tick(DateTime.t()) :: {non_neg_integer(), non_neg_integer()}
  def tick(now \\ DateTime.utc_now()) do
    now = usec(now)

    from(c in ScheduledChange,
      join: f in Flag,
      on: f.id == c.flag_id,
      where: c.status == :pending and c.run_at <= ^now,
      order_by: [c.run_at, c.inserted_at, c.id],
      limit: @per_tick,
      select_merge: %{key: f.key}
    )
    |> Repo.all()
    |> Enum.sort_by(&{minute(&1.run_at), DateTime.to_unix(&1.inserted_at, :microsecond), &1.id})
    |> Enum.reduce({0, 0}, fn c, {ok, failed} ->
      case apply_one(c, now) do
        :applied -> {ok + 1, failed}
        :failed -> {ok, failed + 1}
        :skipped -> {ok, failed}
      end
    end)
  end

  defp minute(%DateTime{} = t), do: div(DateTime.to_unix(t), 60)

  defp apply_one(c, now) do
    actor = %Actor{
      kind: :system,
      id: "system",
      org_id: org_id(c.env_id),
      on_behalf_of: c.created_by
    }

    case Repo.transact_write(fn -> apply_change(c, actor, now) end) do
      {:ok, _} ->
        :applied

      {:error, %Error{details: %{cas: true}}} ->
        :skipped

      {:error, %Error{} = e} ->
        {:ok, _} = Repo.transact_write(fn -> fail(c, e, actor, now) end)
        :failed
    end
  end

  defp apply_change(c, actor, now) do
    with :ok <- claim(c, now),
         {:ok, old} <- Store.get(c.env_id, c.key),
         {:ok, new} <- Store.patch(c.env_id, c.key, atoms(c.patch), actor),
         {1, _} <- set_version(c, new.version),
         :ok <-
           audit(c, actor, "flags.scheduled_change_applied", %{
             "key" => [nil, c.key],
             "version" => [old.version, new.version],
             "patch" => [nil, c.patch],
             "run_at" => [nil, c.run_at]
           }) do
      telemetry(c, :applied)
      {:ok, new}
    end
  end

  # pending → applied once: a concurrent tick that lost the race skips the change
  defp claim(c, now) do
    from(x in ScheduledChange, where: x.id == ^c.id and x.status == :pending)
    |> Repo.update_all(set: [status: :applied, applied_at: now, updated_at: now])
    |> case do
      {1, _} -> :ok
      {0, _} -> {:error, Error.new(:conflict, "the change was taken meanwhile", %{cas: true})}
    end
  end

  # update/cancel: a no-op compare-and-set that row-locks the pending change against the tick's claim/2
  defp take(c) do
    from(x in ScheduledChange, where: x.id == ^c.id and x.status == :pending)
    |> Repo.update_all(set: [status: :pending])
    |> case do
      {1, _} -> :ok
      {0, _} -> {:error, Error.new(:conflict, "the change was taken meanwhile")}
    end
  end

  defp set_version(c, version),
    do:
      Repo.update_all(from(x in ScheduledChange, where: x.id == ^c.id),
        set: [applied_version: version]
      )

  defp fail(c, e, actor, now) do
    from(x in ScheduledChange, where: x.id == ^c.id and x.status == :pending)
    |> Repo.update_all(set: [status: :failed, error: e.message, updated_at: now])
    |> case do
      {1, _} ->
        :ok =
          audit(c, actor, "flags.scheduled_change_failed", %{
            "key" => [nil, c.key],
            "error" => [nil, e.message],
            "run_at" => [nil, c.run_at]
          })

        Ket.Webhooks.enqueue("flag.scheduled_change_failed", c.env_id, actor, %{
          scheduled_change_id: c.id,
          flag_key: c.key,
          run_at: c.run_at,
          patch: c.patch,
          error: e.message
        })

        telemetry(c, :failed)
        {:ok, :failed}

      {0, _} ->
        {:ok, :gone}
    end
  end

  # --- checks -------------------------------------------------------------------------------------------------

  defp run_at(%DateTime{} = t, now) do
    cond do
      DateTime.compare(t, now) != :gt -> Check.err("run_at", "must be in the future")
      DateTime.diff(t, now) > @max_ahead_s -> Check.err("run_at", "at most a year ahead")
      true -> {:ok, usec(t)}
    end
  end

  defp run_at(s, now) when is_binary(s) do
    case DateTime.from_iso8601(s) do
      {:ok, t, _} -> run_at(t, now)
      _ -> Check.err("run_at", "must be an ISO 8601 date-time")
    end
  end

  defp run_at(_, _now), do: Check.err("run_at", "is required")

  defp check_patch(patch) when is_map(patch) and map_size(patch) > 0 do
    patch = patch |> Jason.encode!() |> Jason.decode!()

    case Map.keys(patch) -- @patch_keys do
      [] -> {:ok, patch}
      _ -> Check.err("patch", "allowed fields: #{Enum.join(@patch_keys, ", ")}")
    end
  end

  defp check_patch(_), do: Check.err("patch", "must name at least one state field")

  defp comment(nil), do: {:ok, nil}

  defp comment(c) when is_binary(c) and byte_size(c) <= @max_comment, do: {:ok, c}
  defp comment(_), do: Check.err("comment", "at most #{@max_comment} bytes")

  # a script schedules only what flags.set_state would let it change now (the flag's allow_script_control)
  defp applies(env_id, key, patch, %Actor{kind: :script} = actor) do
    case Store.get(env_id, key) do
      {:ok, %{allow_script_control: false}} ->
        {:error,
         Error.new(
           :forbidden,
           "flag #{key} does not allow script control in this environment (allow_script_control)",
           %{reason: "script_control_disabled"}
         )}

      {:ok, _} ->
        preview(env_id, key, patch, actor)

      error ->
        error
    end
  end

  defp applies(env_id, key, patch, actor), do: preview(env_id, key, patch, actor)

  # the patch must apply to the current state (a rolled-back write)
  defp preview(env_id, key, patch, actor) do
    case Store.preview(fn -> Store.patch(env_id, key, atoms(patch), actor) end, fn -> nil end) do
      {:ok, _, _} -> :ok
      error -> error
    end
  end

  defp atoms(patch),
    do: for({k, v} <- patch, k in @patch_keys, into: %{}, do: {String.to_existing_atom(k), v})

  defp pending(%{status: :pending}, _what), do: :ok

  defp pending(c, what),
    do: {:error, Error.new(:conflict, "cannot #{what} a #{c.status} scheduled change")}

  # --- helpers ------------------------------------------------------------------------------------------------

  defp audit(c, actor, op, changes) do
    env = Tenancy.get_environment(c.env_id)

    %{
      org_id: actor.org_id,
      project_id: env.project_id,
      env_id: c.env_id,
      actor_kind: "system",
      actor_id: actor.id,
      on_behalf_of: actor.on_behalf_of,
      op: op,
      resource_type: "flags",
      resource_id: c.id,
      changes: changes
    }
    |> Ket.Audit.record()
    |> case do
      {:ok, _} -> :ok
      {:error, _} -> {:error, Error.new(:internal, "audit insert failed")}
    end
  end

  defp telemetry(c, outcome),
    do:
      :telemetry.execute([:ket, :flags, :scheduled_change], %{count: 1}, %{
        env_id: c.env_id,
        scheduled_change_id: c.id,
        outcome: outcome
      })

  defp with_key({:ok, c}, key), do: {:ok, %{c | key: key}}
  defp with_key(error, _key), do: error

  defp org_id(env_id) do
    with %{project_id: pid} <- Tenancy.get_environment(env_id),
         %{org_id: org} <- Tenancy.get_project(pid),
         do: org
  end

  defp env(env_id) do
    case Tenancy.get_environment(env_id) do
      nil -> {:error, Error.new(:not_found, "environment not found")}
      env -> {:ok, env}
    end
  end

  defp usec(%DateTime{microsecond: {us, _}} = t), do: %{t | microsecond: {us, 6}}

  defp actor_id(%Actor{id: id, kind: kind}), do: id || Atom.to_string(kind)

  defp tx(fun), do: if(Repo.in_transaction?(), do: fun.(), else: Repo.transact_write(fun))

  defp result({:ok, _} = ok), do: ok
  defp result({:error, %Ecto.Changeset{} = cs}), do: {:error, Error.from_changeset(cs)}
end
