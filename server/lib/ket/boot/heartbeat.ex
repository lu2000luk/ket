defmodule Ket.Boot.Heartbeat do
  @moduledoc """
  This node's row in `ket_node_heartbeats` (`node`, `seen_at` ms), upserted every 10 s and deleted on a clean stop.
  `ket migrate` refuses an app DB with a beat in the last 30 s (`Ket.Boot.in_use/2`, 11 §10.3). A failed beat (the
  table not migrated yet, the DB down) is retried on the next tick.
  """
  use GenServer

  @interval :timer.seconds(10)

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @doc "This node's heartbeat name: the Erlang node, the host and the OS pid (unnamed nodes share `nonode@nohost`)."
  @spec name() :: String.t()
  def name do
    {:ok, host} = :inet.gethostname()
    "#{node()}/#{host}/#{System.pid()}"
  end

  @doc "Writes one beat for `name` at `now_ms`; `:ok` or `{:error, reason}`."
  @spec beat(String.t(), integer) :: :ok | {:error, term}
  def beat(name, now_ms \\ System.system_time(:millisecond)) do
    Ket.Repo.insert_all("ket_node_heartbeats", [%{node: name, seen_at: now_ms}],
      on_conflict: {:replace, [:seen_at]},
      conflict_target: [:node]
    )

    :ok
  rescue
    e -> {:error, e}
  end

  @impl true
  def init(_opts) do
    Process.flag(:trap_exit, true)
    {:ok, name(), {:continue, :beat}}
  end

  @impl true
  def handle_continue(:beat, name), do: tick(name)

  @impl true
  def handle_info(:beat, name), do: tick(name)
  def handle_info(_msg, name), do: {:noreply, name}

  defp tick(name) do
    beat(name)
    Process.send_after(self(), :beat, @interval)
    {:noreply, name}
  end

  @impl true
  # the SQL is one of two literals, the name a bound param
  # sobelow_skip ["SQL.Query"]
  def terminate(_reason, name) do
    sql =
      if Ket.Repo.dialect() == :postgres,
        do: "DELETE FROM ket_node_heartbeats WHERE node = $1",
        else: "DELETE FROM ket_node_heartbeats WHERE node = ?"

    Ket.Repo.query(sql, [name])
  rescue
    _ -> :ok
  end
end
