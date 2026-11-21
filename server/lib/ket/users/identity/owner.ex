defmodule Ket.Users.Identity.Owner do
  @moduledoc false
  # The `Ket.Shard` op of one identity partition `{env_id, {:identity, p}}` (02 §8.3), run serialized at its owner.
  # Applies the 02 §8.2 rules to the ops in order. Two kinds of partition:
  #   * `p` in 0..31 (`phash2(from)`): anonymous-id ops, the hot path. The decisions go into this node's hot map at
  #     once (expiring, `Hot`) and the rows back to the caller, which inserts them outside the shard partition (so a
  #     slow ClickHouse never blocks the user state sharing it) and calls `abort/3` when the insert fails.
  #   * `:users`: every user -> user merge of the env, so two merges can never form a cycle. Rare, so the insert runs
  #     here (durable before the reply; a retried call then answers `:exists`) and the flatten after it: the rows
  #     pointing at a merged id are read after this insert, and the anonymous-id caller re-reads its targets after its
  #     own insert, so one of the two always sees the other's row (`Ket.Users.Identity`).
  # A hot-map entry saying "no override" is never trusted here (it may predate another node's decision): the caller's
  # prefetch `known` (`id => {to | nil, version}`) or ClickHouse decides; positive entries win over the prefetch.
  # `op.remerge_us` (replay, `users.merge`): an `:exists` mapping decided at or after it is reported in `merges` again,
  # so the idempotent state merge of a decision whose caller died re-runs.

  alias Ket.Users.Identity.{Hot, Store}

  @max_hops 8
  @reasons %{identify: 1, alias: 2, merge: 3, chain_flatten: 4}

  def run(state, env, ops, known, users?) do
    now = DateTime.utc_now()

    acc = %{
      env: env,
      known: known,
      new: %{},
      rows: [],
      results: [],
      merges: [],
      now: now,
      us: DateTime.to_unix(now, :microsecond)
    }

    acc = Enum.reduce(ops, acc, &decide/2)

    rows =
      if users? do
        acc = store(acc)
        if acc.rows != [], do: store(flatten(acc))
        []
      else
        put_hot(acc)
        Enum.reverse(acc.rows)
      end

    {{:ok, Enum.reverse(acc.results), Enum.reverse(acc.merges), rows}, state}
  end

  @doc false
  # the decisions behind `rows` were never stored: forget them
  def abort(state, env, rows) do
    for [_, from, _, _, _, v | _] <- rows, do: Hot.drop(env, from, v)
    {:ok, state}
  end

  @doc false
  # a `chain_flatten` row moving `row`'s id onto `to`
  def flatten_row([env, from, _, distinct, _, v | _], to, now) do
    us = DateTime.to_unix(now, :microsecond)
    [env, from, to, distinct, @reasons.chain_flatten, max(us, v + 1), 0, 0, now]
  end

  # anonymous id -> user: first mapping wins; a different user later is a conflict (shared device without reset())
  defp decide(%{kind: :anon} = op, acc) do
    {cur, version} = look(acc, op.from)
    to = canon(acc, op.to)

    cond do
      # replay of an event the id was unmerged after: the unmerge wins
      cur == nil and is_integer(op[:received_us]) and version > op.received_us ->
        result(acc, op, :skipped, op.from, op.from)

      cur == nil ->
        acc
        |> write(op.from, to, op.reason, op.from_distinct, version)
        |> merged(op, op.from, to)

      canon(acc, cur) == to ->
        acc |> result(op, :exists, op.from, to) |> remerge(op, op.from, to, version)

      true ->
        result(acc, op, :conflict, op.from, canon(acc, cur))
    end
  end

  # user -> user: merge the canonical ids, so chains and cycles collapse; everything pointing at `from` follows it
  defp decide(%{kind: :user} = op, acc) do
    from = canon(acc, op.from)
    to = canon(acc, op.to)
    {_, version} = look(acc, from)

    if from == to do
      acc |> result(op, :exists, from, to) |> remerge(op, op.from, to, version)
    else
      distinct = if from == op.from, do: op.from_distinct, else: ""

      acc
      |> write(from, to, op.reason, distinct, version)
      |> merged(op, from, to)
    end
  end

  # 02 §8.2 flattening, after the merges are stored: `x -> from` becomes `x -> canonical(from)`, so `to_user_id` is
  # never itself overridden
  defp flatten(acc) do
    froms = for {from, _, _} <- acc.merges, uniq: true, do: from

    acc.env
    |> Store.pointing_to!(froms)
    |> Enum.reduce(%{acc | rows: []}, fn {x, {t, v, d}}, acc ->
      write(acc, x, canon(acc, t), :chain_flatten, d, v)
    end)
  end

  # a failed insert raises before anything is recorded
  defp store(acc) do
    :ok = Store.insert!(Enum.reverse(acc.rows))
    put_hot(acc)
    acc
  end

  defp put_hot(acc),
    do: Enum.each(acc.new, fn {from, {to, v, _}} -> Hot.put(acc.env, from, to, v) end)

  defp write(acc, from, to, reason, distinct, version) do
    v = max(acc.us, version + 1)
    row = [acc.env, from, to, distinct, Map.fetch!(@reasons, reason), v, 0, 0, acc.now]
    %{acc | new: Map.put(acc.new, from, {to, v, distinct}), rows: [row | acc.rows]}
  end

  defp look(%{new: new}, id) when is_map_key(new, id) do
    {to, v, _} = Map.fetch!(new, id)
    {to, v}
  end

  defp look(acc, id) do
    case Hot.get(acc.env, id) do
      {to, _} = hit when to != nil -> hit
      _ -> Map.get_lazy(acc.known, id, fn -> fetch(acc, id) end)
    end
  end

  # a chain hop past the prefetch (rare: only a racing merge leaves one)
  defp fetch(acc, id) do
    {to, v, _} = Map.get(Store.latest!(acc.env, [id]), id, {nil, 0, ""})
    {to, v}
  end

  defp canon(acc, id, hops \\ 0) do
    case look(acc, id) do
      {nil, _} -> id
      {to, _} when hops < @max_hops -> canon(acc, to, hops + 1)
      {to, _} -> to
    end
  end

  defp result(acc, op, status, from, to),
    do: %{acc | results: [{op.i, status, from, to} | acc.results]}

  defp merged(acc, op, from, to),
    do: %{result(acc, op, :merged, from, to) | merges: [{from, to, op.verified} | acc.merges]}

  defp remerge(acc, op, from, to, version) do
    if is_integer(op[:remerge_us]) and version >= op.remerge_us and from != to,
      do: %{acc | merges: [{from, to, op.verified} | acc.merges]},
      else: acc
  end
end
