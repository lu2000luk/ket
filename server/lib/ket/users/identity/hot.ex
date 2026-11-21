defmodule Ket.Users.Identity.Hot do
  @moduledoc false
  # Node-local hot map `{env, from} -> {to | nil, version}` (02 §8.3), 16-byte ids. Every entry expires: an owner's
  # decision (`put/4`, overwrites) after 60 s, so one whose ClickHouse insert never happened is forgotten before the
  # reconcile replay redoes it; what a reader fetched (`put_fetched/4`, never overwrites, so a slow read cannot hide a
  # newer decision) after 10 min, or 60 s for a missing override (`nil`). `delete/2` (unmerge) leaves a 60 s `nil`
  # marker, so a read that fetched the pre-unmerge row cannot cache it again. Identity owners never trust a `nil`
  # entry (it may predate another node's decision).
  # shortcut: the cap empties the whole table instead of an LRU; misses reload from ClickHouse. Make it an LRU if the
  # refill shows up in identify latency.
  use GenServer

  @table :ket_identity_hot
  @negative_ms 60_000
  @decided_ms 60_000
  @fetched_ms 600_000
  @max 1_000_000

  def start_link(_), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  @impl true
  def init(_) do
    :ets.new(@table, [
      :set,
      :public,
      :named_table,
      read_concurrency: true,
      write_concurrency: true
    ])

    {:ok, nil}
  end

  @spec get(binary(), binary()) :: {binary() | nil, non_neg_integer()} | :miss
  def get(env, id) do
    case :ets.lookup(@table, {env, id}) do
      [{_, to, v, exp} = row] ->
        if exp > now() do
          {to, v}
        else
          # an expired entry would block `put_fetched/4` (insert_new); a newer decision is a different object
          :ets.delete_object(@table, row)
          :miss
        end

      [] ->
        :miss
    end
  rescue
    ArgumentError -> :miss
  end

  def put(env, id, to, v), do: insert(:insert, {{env, id}, to, v, now() + @decided_ms})

  def put_fetched(env, id, to, v),
    do:
      insert(
        :insert_new,
        {{env, id}, to, v, now() + if(to, do: @fetched_ms, else: @negative_ms)}
      )

  def delete(env, ids),
    do: Enum.each(ids, &insert(:insert, {{env, &1}, nil, 0, now() + @negative_ms}))

  @doc false
  # forgets the decision `id -> _` of version `v` (its insert failed)
  def drop(env, id, v) do
    :ets.select_delete(@table, [{{{env, id}, :_, v, :_}, [], [true]}])
    :ok
  rescue
    ArgumentError -> :ok
  end

  defp insert(fun, row) do
    if :ets.info(@table, :size) >= max(), do: :ets.delete_all_objects(@table)
    apply(:ets, fun, [@table, row])
  rescue
    ArgumentError -> false
  end

  defp max, do: Application.get_env(:ket, Ket.Users, [])[:hot_max] || @max
  defp now, do: System.monotonic_time(:millisecond)
end
