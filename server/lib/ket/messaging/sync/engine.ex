defmodule Ket.Messaging.Sync.Engine do
  @moduledoc """
  One CRM sync run (05 §14.3 steps 1-5) of an `audience_syncs` row through its destination adapter
  (`Ket.Messaging.Sync.Destination`):

    1. `connect/2`, then `ensure_schema/2` (custom fields, the list or tag; its id becomes `destination_ref`);
    2. DSR pass: rows a data subject request marked (`dsr`) are deleted remotely when Ket created the record, else
       their membership is removed (`on_exit: delete` semantics whatever the setting); the row stays as an erasure
       tombstone (`id_hash` "erased", no remote id) so the members pass never re-adds the user while the
       ClickHouse erasure is still pending, and is dropped once the user has left the cohort;
    3. members pass: the cohort's members in keyset pages of 1000 (`Ket.Cohorts.export/3`) with the match key
       (`$email` / `email`, or the app user id) and the mapped properties; members without the key, and those who opted
       out of sale or sharing (`Ket.Compliance.Suppression.opted_out/2`), are skipped and counted; each page is diffed
       against `audience_sync_members` into adds (no row) and updates (the hash of the match value and synced values
       changed) and written in the adapter's batch size;
    4. removals: the state rows whose user is no longer a member (`Ket.Cohorts.members_among/4`, keyset pages of
       1000) get `on_exit`: `unset` removes the membership, `delete` deletes records Ket created (others are unset),
       `keep` only forgets them.

  Only records the destination accepted change the state; failures are counted, the first 20 kept in `errors`,
  and retried by the next run. `preview/4` runs steps 3 and 4 without the destination: counts and samples.
  """
  import Ecto.Query, only: [from: 2]

  alias Ket.Cohorts
  alias Ket.Compliance.Suppression
  alias Ket.Messaging.Sync.{AudienceSync, Destination, Member}
  alias Ket.Repo

  @page 1000
  @max_errors 20
  @samples 10
  # `id_hash` of a DSR row whose remote record is already gone (the tombstone); pending DSR rows have ""
  @erased "erased"

  @doc """
  Runs `sync` against destination `dest` with its decrypted `secrets`. `opts`: `:dsr_only` (only step 2), `:ch`
  (ClickHouse options for `Ket.Cohorts`). `{:ok, result, destination_ref}` or `{:error, message, result}`; `result`
  is `%{run_id, added, updated, removed, dsr_removed, skipped, failed, errors}`.
  """
  @spec run(AudienceSync.t(), map(), map(), map(), keyword()) ::
          {:ok, map(), String.t() | nil} | {:error, String.t(), map()}
  def run(%AudienceSync{} = sync, dest, secrets, cohort, opts \\ []) do
    adapter = Destination.adapter(dest.kind)

    acc = %{
      run_id: Ecto.UUID.generate(),
      added: 0,
      updated: 0,
      removed: 0,
      dsr_removed: 0,
      skipped: 0,
      failed: 0,
      errors: []
    }

    with {:ok, ctx} <- adapter.connect(dest, secrets),
         ctx = Map.put(ctx, :run_id, acc.run_id),
         {:ok, ref} <- adapter.ensure_schema(ctx, sync) do
      sync = %{sync | destination_ref: ref || sync.destination_ref}
      w = %{adapter: adapter, ctx: ctx, sync: sync, cohort: cohort, ch: opts[:ch] || []}

      case passes(w, dsr_pass(w, acc, nil), opts[:dsr_only]) do
        {:ok, acc} -> {:ok, finish(acc), sync.destination_ref}
        {:error, m, acc} -> {:error, m, finish(acc)}
      end
    else
      {:error, m} -> {:error, m, finish(acc)}
    end
  end

  defp passes(_w, acc, true), do: {:ok, acc}

  defp passes(w, acc, _dsr_only) do
    with {:ok, acc} <- members_pass(w, acc, nil),
         {:ok, acc} <- removes_pass(w, acc, nil),
         {:ok, acc} <- tombstones_pass(w, acc, nil) do
      # rows erased while this run was going (a DSR job is absorbed by the running one)
      {:ok, dsr_pass(w, acc, nil)}
    end
  end

  defp finish(acc), do: Map.update!(acc, :errors, &Enum.reverse/1)

  # ---- 2. DSR ----

  defp dsr_pass(w, acc, after_id) do
    rows = state_page(w.sync.id, :pending, after_id)
    acc = exit_rows(w, rows, :dsr, acc)
    if length(rows) == @page, do: dsr_pass(w, acc, List.last(rows).user_id), else: acc
  end

  # ---- 3. members ----

  defp members_pass(w, acc, after_id) do
    case page(w.sync, w.cohort, after_id, w.ch) do
      {:ok, records, skipped, next} ->
        {adds, updates} = diff(w.sync, records)
        acc = %{acc | skipped: acc.skipped + skipped}
        acc = write(w, adds ++ updates, acc)
        if next, do: members_pass(w, acc, next), else: {:ok, acc}

      {:error, m} ->
        {:error, m, acc}
    end
  end

  @doc false
  # one page of members as records (match, props); `{:ok, records, skipped, next}`
  def page(sync, cohort, after_id, ch) do
    keys = Enum.uniq(email_keys(sync) ++ Enum.map(sync.properties, & &1["from"]))

    with {:ok, %{members: members, next: next}} <-
           Cohorts.export(
             sync.env_id,
             cohort,
             [properties: keys, limit: @page, after: after_id] ++ ch
           ),
         {:ok, apps} <- app_ids(sync, cohort, members, ch) do
      out = Suppression.opted_out(sync.env_id, Enum.map(members, & &1.user_id))

      records =
        for m <- members,
            not MapSet.member?(out, m.user_id),
            match when is_binary(match) <- [match(sync, m, apps)],
            do: record(sync, m, match)

      {:ok, records, length(members) - length(records), next}
    else
      {:error, e} -> {:error, e.message}
    end
  end

  defp record(sync, m, match) do
    props = Map.new(sync.properties, fn %{"from" => f, "to" => t} -> {t, m.properties[f]} end)

    %{
      user_id: m.user_id,
      match: match,
      props: props,
      remote_id: nil,
      ket_created: false,
      op: :add
    }
  end

  defp email_keys(%{match_on: :email}), do: ["$email", "email"]
  defp email_keys(_sync), do: []

  defp app_ids(%{match_on: :app_user_id} = sync, cohort, members, ch),
    do: Cohorts.app_user_ids(sync.env_id, cohort, Enum.map(members, & &1.user_id), ch)

  defp app_ids(_sync, _cohort, _members, _ch), do: {:ok, %{}}

  defp match(%{match_on: :email}, m, _apps) do
    [m.properties["$email"], m.properties["email"]]
    |> Enum.find(&email?/1)
    |> then(&(&1 && &1 |> String.trim() |> String.downcase()))
  end

  defp match(%{match_on: :app_user_id}, m, apps), do: apps[m.user_id]

  defp email?(v),
    do:
      is_binary(v) and byte_size(v) <= 320 and
        Regex.match?(~r/\A[^@\s]+@[^@\s]+\z/, String.trim(v))

  @doc false
  # adds (no state row) and updates (hash changed); rows a DSR erased are left alone
  def diff(sync, records) do
    state =
      Repo.all(
        from s in Member,
          where: s.sync_id == ^sync.id and s.user_id in ^Enum.map(records, & &1.user_id)
      )
      |> Map.new(&{&1.user_id, &1})

    diff_state(records, state)
  end

  @doc false
  # the pure part of `diff/2` against `state` (user id => `Member`), also the F20 bench's unit
  def diff_state(records, state) do
    records
    |> Enum.reduce({[], []}, fn r, {adds, updates} ->
      r = Map.put(r, :hash, props_hash(r.match, r.props))

      case state[r.user_id] do
        nil ->
          {[r | adds], updates}

        %Member{dsr: true} ->
          {adds, updates}

        %Member{props_hash: h} when h == r.hash ->
          {adds, updates}

        s ->
          {adds,
           [%{r | op: :update, remote_id: s.remote_id, ket_created: s.ket_created} | updates]}
      end
    end)
    |> then(fn {a, u} -> {Enum.reverse(a), Enum.reverse(u)} end)
  end

  @doc "The state hash of a record: its match value and synced values (signed 64 bits)."
  @spec props_hash(String.t(), map()) :: integer()
  def props_hash(match, props) do
    <<h::signed-64, _::binary>> =
      :crypto.hash(
        :sha256,
        Jason.encode!([match, props |> Enum.sort() |> Enum.map(&Tuple.to_list/1)])
      )

    h
  end

  @doc "The state's `id_hash`: hex of the match value's SHA-256 (first 16 bytes)."
  @spec id_hash(String.t()) :: String.t()
  def id_hash(match),
    do: :crypto.hash(:sha256, match) |> binary_part(0, 16) |> Base.encode16(case: :lower)

  defp write(_w, [], acc), do: acc

  defp write(w, records, acc) do
    records
    |> Enum.chunk_every(w.adapter.batch_size())
    |> Enum.reduce(acc, fn batch, acc ->
      sent = Enum.map(batch, &with_membership(w.sync, &1))
      res = w.adapter.upsert(w.ctx, w.sync, sent)
      {ok, acc} = split(batch, res, acc)
      {ok, acc} = list_add(w, ok, acc)
      save(w.sync, ok)

      Enum.reduce(ok, acc, &Map.update!(&2, counter(&1.op), fn n -> n + 1 end))
    end)
  end

  defp counter(:add), do: :added
  defp counter(_op), do: :updated

  defp with_membership(%{membership: %{"mode" => "property", "name" => n}}, r),
    do: %{r | props: Map.put(r.props, n, true)}

  defp with_membership(_sync, r), do: r

  # list and tag modes: a new member joins the list (or gets the tag) once its record is accepted
  defp list_add(%{sync: %{membership: %{"mode" => "property"}}}, ok, acc), do: {ok, acc}

  defp list_add(w, ok, acc) do
    {adds, others} = Enum.split_with(ok, &(&1.op == :add))

    case adds do
      [] ->
        {ok, acc}

      _ ->
        # a membership result only says joined or not: the record keeps its upserted remote id
        # (not e.g. a Salesforce CampaignMember id)
        res =
          Map.new(w.adapter.membership(w.ctx, w.sync, :add, adds), fn
            {u, {:ok, _, _}} -> {u, {:ok, nil, false}}
            other -> other
          end)

        {joined, acc} = split(adds, res, acc)
        {others ++ joined, acc}
    end
  end

  # the accepted records (remote id and created flag taken over) and the accumulator with the failures
  defp split(records, results, acc) do
    Enum.reduce(records, {[], acc}, fn r, {ok, acc} ->
      case results[r.user_id] do
        {:ok, id, created?} ->
          {[%{r | remote_id: id || r.remote_id, ket_created: r.ket_created or created?} | ok],
           acc}

        {:error, m} ->
          {ok, fail(acc, r.user_id, m)}

        nil ->
          {ok, fail(acc, r.user_id, "no result from the destination")}
      end
    end)
    |> then(fn {ok, acc} -> {Enum.reverse(ok), acc} end)
  end

  defp fail(acc, user_id, m) do
    errors =
      if length(acc.errors) < @max_errors,
        do: [%{"user_id" => user_id, "error" => m} | acc.errors],
        else: acc.errors

    %{acc | failed: acc.failed + 1, errors: errors}
  end

  defp save(_sync, []), do: :ok

  defp save(sync, records) do
    now = DateTime.utc_now()

    rows =
      for r <- records,
          do: %{
            sync_id: sync.id,
            user_id: r.user_id,
            env_id: sync.env_id,
            id_hash: id_hash(r.match),
            props_hash: r.hash,
            remote_id: r.remote_id,
            ket_created: r.ket_created,
            dsr: false,
            updated_at: now
          }

    Repo.insert_all(Member, rows,
      on_conflict: {:replace, [:id_hash, :props_hash, :remote_id, :ket_created, :updated_at]},
      conflict_target: [:sync_id, :user_id]
    )

    :ok
  end

  # ---- 4. removals ----

  defp removes_pass(w, acc, after_id) do
    rows = state_page(w.sync.id, :live, after_id)

    case Cohorts.members_among(w.sync.env_id, w.cohort, Enum.map(rows, & &1.user_id), w.ch) do
      {:ok, live} ->
        out = Suppression.opted_out(w.sync.env_id, Enum.map(rows, & &1.user_id))
        {opted_out, rest} = Enum.split_with(rows, &MapSet.member?(out, &1.user_id))
        gone = Enum.reject(rest, &MapSet.member?(live, &1.user_id))
        acc = exit_rows(w, gone, w.sync.on_exit, acc)

        # `keep` would leave an opted-out person in the audience (14 §14.1): their membership always goes
        acc = exit_rows(w, opted_out, opt_out_exit(w.sync.on_exit), acc)

        if length(rows) == @page,
          do: removes_pass(w, acc, List.last(rows).user_id),
          else: {:ok, acc}

      {:error, e} ->
        {:error, e.message, acc}
    end
  end

  defp opt_out_exit(:keep), do: :unset
  defp opt_out_exit(how), do: how

  # erasure tombstones of users no longer in the cohort are dropped
  defp tombstones_pass(w, acc, after_id) do
    rows = state_page(w.sync.id, :erased, after_id)

    case Cohorts.members_among(w.sync.env_id, w.cohort, Enum.map(rows, & &1.user_id), w.ch) do
      {:ok, live} ->
        ids = for s <- rows, not MapSet.member?(live, s.user_id), do: s.user_id
        Repo.delete_all(from s in Member, where: s.sync_id == ^w.sync.id and s.user_id in ^ids)

        if length(rows) == @page,
          do: tombstones_pass(w, acc, List.last(rows).user_id),
          else: {:ok, acc}

      {:error, e} ->
        {:error, e.message, acc}
    end
  end

  defp state_page(sync_id, kind, after_id) do
    q =
      from s in Member,
        where: s.sync_id == ^sync_id,
        order_by: s.user_id,
        limit: @page

    q =
      case kind do
        :live -> from(s in q, where: not s.dsr)
        :pending -> from(s in q, where: s.dsr and s.id_hash != @erased)
        :erased -> from(s in q, where: s.dsr and s.id_hash == @erased)
      end

    q = if after_id, do: from(s in q, where: s.user_id > ^after_id), else: q
    Repo.all(q)
  end

  defp exit_rows(_w, [], _how, acc), do: acc

  defp exit_rows(w, rows, how, acc) do
    records =
      for s <- rows,
          do: %{
            user_id: s.user_id,
            match: nil,
            props: %{},
            remote_id: s.remote_id,
            ket_created: s.ket_created,
            op: :unset,
            dsr: how == :dsr
          }

    {deletes, unsets} =
      case how do
        :keep -> {[], []}
        :unset -> {[], records}
        _delete_or_dsr -> Enum.split_with(records, & &1.ket_created)
      end

    {gone, acc} =
      if how == :keep do
        {records, acc}
      else
        {a, acc} = batched(w, deletes, &w.adapter.remove(w.ctx, w.sync, &1), acc)
        {b, acc} = batched(w, unsets, &w.adapter.membership(w.ctx, w.sync, :remove, &1), acc)
        {a ++ b, acc}
      end

    ids = Enum.map(gone, & &1.user_id)
    forget(w.sync.id, ids, how)
    key = if how == :dsr, do: :dsr_removed, else: :removed
    Map.update!(acc, key, &(&1 + length(gone)))
  end

  # a DSR row becomes the erasure tombstone; others are deleted
  defp forget(sync_id, ids, :dsr) do
    Repo.update_all(from(s in Member, where: s.sync_id == ^sync_id and s.user_id in ^ids),
      set: [id_hash: @erased, remote_id: nil, ket_created: false]
    )
  end

  defp forget(sync_id, ids, _how),
    do: Repo.delete_all(from s in Member, where: s.sync_id == ^sync_id and s.user_id in ^ids)

  defp batched(_w, [], _fun, acc), do: {[], acc}

  defp batched(w, records, fun, acc) do
    records
    |> Enum.map(&%{&1 | op: if(&1.ket_created, do: :delete, else: :unset)})
    |> Enum.chunk_every(w.adapter.batch_size())
    |> Enum.reduce({[], acc}, fn batch, {ok, acc} ->
      {done, acc} = split(batch, fun.(batch), acc)
      {ok ++ done, acc}
    end)
  end

  # ---- preview ----

  @doc """
  The diff a run would write, without calling the destination: `%{adds, updates, removes, skipped, dsr_pending,
  samples}` with up to #{@samples} sample records (`action`, `user_id`, `match`, `props`).
  """
  @spec preview(AudienceSync.t(), map(), keyword()) :: {:ok, map()} | {:error, String.t()}
  def preview(%AudienceSync{} = sync, cohort, opts \\ []) do
    ch = opts[:ch] || []
    acc = %{adds: 0, updates: 0, removes: 0, skipped: 0, samples: []}

    with {:ok, acc} <- preview_members(sync, cohort, ch, acc, nil),
         {:ok, acc} <- preview_removes(sync, cohort, ch, acc, nil) do
      dsr =
        Repo.aggregate(
          from(s in Member, where: s.sync_id == ^sync.id and s.dsr and s.id_hash != @erased),
          :count
        )

      {:ok, acc |> Map.put(:dsr_pending, dsr) |> Map.update!(:samples, &Enum.reverse/1)}
    end
  end

  defp preview_members(sync, cohort, ch, acc, after_id) do
    with {:ok, records, skipped, next} <- page(sync, cohort, after_id, ch) do
      {adds, updates} = diff(sync, records)

      acc = %{
        acc
        | adds: acc.adds + length(adds),
          updates: acc.updates + length(updates),
          skipped: acc.skipped + skipped
      }

      acc = sample(acc, adds, "add") |> sample(updates, "update")
      if next, do: preview_members(sync, cohort, ch, acc, next), else: {:ok, acc}
    end
  end

  defp preview_removes(sync, cohort, ch, acc, after_id) do
    rows = state_page(sync.id, :live, after_id)

    case Cohorts.members_among(sync.env_id, cohort, Enum.map(rows, & &1.user_id), ch) do
      {:ok, live} ->
        out = Suppression.opted_out(sync.env_id, Enum.map(rows, & &1.user_id))

        gone =
          for s <- rows,
              not MapSet.member?(live, s.user_id) or MapSet.member?(out, s.user_id),
              do: %{user_id: s.user_id, match: nil, props: %{}}

        acc = sample(%{acc | removes: acc.removes + length(gone)}, gone, to_string(sync.on_exit))

        if length(rows) == @page,
          do: preview_removes(sync, cohort, ch, acc, List.last(rows).user_id),
          else: {:ok, acc}

      {:error, e} ->
        {:error, e.message}
    end
  end

  defp sample(acc, records, action) do
    room = @samples - length(acc.samples)

    new =
      records
      |> Enum.take(max(room, 0))
      |> Enum.map(&%{action: action, user_id: &1.user_id, match: &1.match, props: &1.props})

    %{acc | samples: Enum.reverse(new) ++ acc.samples}
  end
end
