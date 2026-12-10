defmodule Ket.Live.Server do
  @moduledoc false
  # One per node (`Ket.Live`): mirrors the live groups of the `:pg` scope into the ETS index the ingest path reads,
  # buffers the partials this node folds and sends them to the subscribers every tick.
  use GenServer

  alias Ket.Live
  alias Ket.Live.Agg

  @subs :ket_live_subs
  @stats :ket_live_stats

  def start_link(_), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  @impl true
  def init(_) do
    :ets.new(@subs, [:named_table, :protected, :set, read_concurrency: true])
    :ets.new(@stats, [:named_table, :public, :set, write_concurrency: true])
    {ref, groups} = :pg.monitor_scope(Live.scope())
    st = %{ref: ref, groups: MapSet.new(), buf: %{}, timer: nil}
    {:ok, Enum.reduce(groups, st, fn {g, _pids}, st -> add(st, g) end)}
  end

  @impl true
  def handle_cast({:fold, group, deltas}, st) do
    st = %{st | buf: Map.update(st.buf, group, deltas, &Agg.merge_deltas(&1, deltas))}
    {:noreply, if(st.timer, do: st, else: %{st | timer: tick()})}
  end

  @impl true
  def handle_info({ref, :join, group, _pids}, %{ref: ref} = st), do: {:noreply, add(st, group)}

  def handle_info({ref, :leave, group, _pids}, %{ref: ref} = st) do
    if :pg.get_members(Live.scope(), group) == [],
      do: {:noreply, remove(st, group)},
      else: {:noreply, st}
  end

  def handle_info(:tick, st) do
    for {group, deltas} <- st.buf,
        pid <- :pg.get_members(Live.scope(), group),
        do: send(pid, {:ket_live, group, deltas})

    {:noreply, %{st | buf: %{}, timer: nil}}
  end

  def handle_info(_msg, st), do: {:noreply, st}

  defp tick, do: Process.send_after(self(), :tick, Live.config(:tick_ms))

  defp add(st, {:ket_live, env, source, metric, spec} = group) do
    if MapSet.member?(st.groups, group) do
      st
    else
      key = {env, source, metric}
      :ets.insert(@subs, {key, [{group, spec} | lookup(key)]})
      count(env, 1)
      %{st | groups: MapSet.put(st.groups, group)}
    end
  end

  defp add(st, _other_group), do: st

  defp remove(st, {:ket_live, env, source, metric, _spec} = group) do
    if MapSet.member?(st.groups, group) do
      key = {env, source, metric}

      case Enum.reject(lookup(key), &(elem(&1, 0) == group)) do
        [] -> :ets.delete(@subs, key)
        rest -> :ets.insert(@subs, {key, rest})
      end

      count(env, -1)
      %{st | groups: MapSet.delete(st.groups, group), buf: Map.delete(st.buf, group)}
    else
      st
    end
  end

  defp remove(st, _other_group), do: st

  defp lookup(key) do
    case :ets.lookup(@subs, key) do
      [{_, subs}] -> subs
      [] -> []
    end
  end

  defp count(env, d) do
    case :ets.update_counter(@subs, {:env, env}, d, {{:env, env}, 0}) do
      n when n <= 0 -> :ets.delete(@subs, {:env, env})
      _ -> :ok
    end
  end
end
