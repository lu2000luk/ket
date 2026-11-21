defmodule Ket.Users.Identity.Hot do
  @moduledoc false
  # Node-local hot map `{env, from} -> {to | nil, version}` (02 §8.3), 16-byte ids. Identity owners `put/4` their
  # decisions (they overwrite); readers `put_fetched/4` what ClickHouse returned and never overwrite, so a slow read
  # cannot hide a newer decision. A missing override (`nil`) is remembered for 60 s, an override until evicted or
  # `delete/2`d (unmerge).
  # shortcut: the cap empties the whole table instead of an LRU; misses reload from ClickHouse. Make it an LRU if the
  # refill shows up in identify latency.
  use GenServer

  @table :ket_identity_hot
  @negative_ms 60_000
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
      [{_, to, v, nil}] ->
        {to, v}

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

  def put(env, id, to, v), do: insert(:insert, {{env, id}, to, v, nil})

  def put_fetched(env, id, to, v),
    do: insert(:insert_new, {{env, id}, to, v, if(to, do: nil, else: now() + @negative_ms)})

  def delete(env, ids) do
    Enum.each(ids, &:ets.delete(@table, {env, &1}))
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
