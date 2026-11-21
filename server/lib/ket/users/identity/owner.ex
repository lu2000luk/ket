defmodule Ket.Users.Identity.Owner do
  @moduledoc false
  # The `Ket.Shard` op of one identity partition `{env_id, {:identity, p}}` (02 §8.3), run serialized at its owner.
  # Applies the 02 §8.2 rules to the ops in order, writes the new rows in one ClickHouse insert and only then records
  # them in the hot map; a failed insert raises, so the shard replies an error and nothing is recorded.
  # `known` is the caller's prefetch (`id => {to | nil, version}`); this node's hot map wins over it because it holds
  # the decisions of this owner that may be newer than the prefetch.
  # shortcut: the insert runs inside the shard partition (durable when the op replies); move it to the #23 batcher
  # (`Ket.Ingest.append(:user_id_overrides, rows)`) when that lands, the hot map then covers the batcher delay.

  alias Ket.Users.Identity.{Hot, Store}

  @max_hops 8
  @reasons %{identify: 1, alias: 2, merge: 3, chain_flatten: 4}

  def run(state, env, ops, known) do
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
    :ok = Store.insert!(Enum.reverse(acc.rows))
    Enum.each(acc.new, fn {from, {to, v, _}} -> Hot.put(env, from, to, v) end)
    {{:ok, Enum.reverse(acc.results), Enum.reverse(acc.merges)}, state}
  end

  # anonymous id -> user: first mapping wins; a different user later is a conflict (shared device without reset())
  defp decide(%{kind: :anon} = op, acc) do
    {cur, version} = look(acc, op.from)
    to = canon(acc, op.to)

    cond do
      cur == nil ->
        acc
        |> write(op.from, to, op.reason, op.from_distinct, version)
        |> merged(op, op.from, to)

      canon(acc, cur) == to ->
        result(acc, op, :exists, op.from, to)

      true ->
        result(acc, op, :conflict, op.from, canon(acc, cur))
    end
  end

  # user -> user: merge the canonical ids, so chains and cycles collapse; everything pointing at `from` follows it
  defp decide(%{kind: :user} = op, acc) do
    from = canon(acc, op.from)
    to = canon(acc, op.to)

    if from == to do
      result(acc, op, :exists, from, to)
    else
      {_, version} = look(acc, from)
      distinct = if from == op.from, do: op.from_distinct, else: ""

      acc
      |> write(from, to, op.reason, distinct, version)
      |> flatten(from, to)
      |> merged(op, from, to)
    end
  end

  # 02 §8.2 flattening: `x -> from` becomes `x -> to`, so `to_user_id` is never itself overridden
  defp flatten(acc, from, to) do
    acc.env
    |> Store.pointing_to!([from])
    |> Map.merge(acc.new)
    |> Enum.reduce(acc, fn
      {x, {^from, v, d}}, acc -> write(acc, x, to, :chain_flatten, d, v)
      _, acc -> acc
    end)
  end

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
    with :miss <- Hot.get(acc.env, id),
         do: Map.get_lazy(acc.known, id, fn -> fetch(acc, id) end)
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
    do: %{result(acc, op, :merged, from, to) | merges: [{from, to} | acc.merges]}
end
