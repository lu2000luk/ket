defmodule Ket.AI.Conns do
  @moduledoc """
  Idle upstream HTTP/1.1 connections per `{scheme, host, port}` (04 §3.1, spike S-AI-2): the relay
  (`Ket.AI.Relay`) runs on `Mint.HTTP1` in passive mode, so it keeps its own stash instead of a Finch pool. An idle
  connection is owned by this process and sits in ETS `:ket_ai_conns` (ordered by check-in time); `checkout/1`
  hands the most recently used one to the caller with `Mint.HTTP.controlling_process/2`, `checkin/2` takes it
  back. At most `@max_idle` per host; a connection idle longer than `@idle_ms` (below typical provider cutoffs of
  60 s) is closed instead of reused, and a sweep closes them every `@sweep_ms`.

  A reused connection the provider closed meanwhile fails before any response byte; the relay then retries once on a
  fresh one. Without this process (the `ai` role not running) every request connects fresh.
  """
  use GenServer

  @table :ket_ai_conns
  @max_idle 256
  @idle_ms 55_000
  @sweep_ms 30_000

  @type key :: {:http | :https, String.t(), :inet.port_number()}

  def start_link(_), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  @doc "An idle connection to `key`, now owned by the caller, or `:none`."
  @spec checkout(key()) :: {:ok, Mint.HTTP1.t()} | :none
  def checkout(key) do
    case GenServer.whereis(__MODULE__) do
      nil -> :none
      pid -> GenServer.call(pid, {:checkout, key, self()})
    end
  catch
    :exit, _ -> :none
  end

  @doc "Gives a connection with no request in flight back to the stash (or closes it)."
  @spec checkin(key(), Mint.HTTP1.t()) :: :ok
  def checkin(key, conn) do
    with pid when is_pid(pid) <- GenServer.whereis(__MODULE__),
         true <- Mint.HTTP.open?(conn),
         {:ok, conn} <- Mint.HTTP.controlling_process(conn, pid) do
      GenServer.cast(pid, {:checkin, key, conn})
    else
      _ -> close(conn)
    end
  end

  @doc "Idle connections per host (for tests and the admin view)."
  @spec idle(key()) :: non_neg_integer()
  def idle(key), do: :ets.select_count(@table, [{{{key, :_, :_}, :_}, [], [true]}])

  @impl true
  def init(nil) do
    :ets.new(@table, [:named_table, :protected, :ordered_set])
    Process.send_after(self(), :sweep, @sweep_ms)
    {:ok, nil}
  end

  @impl true
  def handle_call({:checkout, key, pid}, _from, s), do: {:reply, take(key, pid), s}

  @impl true
  def handle_cast({:checkin, key, conn}, s) do
    if idle(key) >= @max_idle,
      do: close(conn),
      else:
        :ets.insert(
          @table,
          {{key, now(), System.unique_integer([:monotonic])}, conn}
        )

    {:noreply, s}
  end

  @impl true
  def handle_info(:sweep, s) do
    cutoff = now() - @idle_ms

    for {{_, at, _} = k, conn} <- :ets.tab2list(@table), at < cutoff do
      :ets.delete(@table, k)
      close(conn)
    end

    Process.send_after(self(), :sweep, @sweep_ms)
    {:noreply, s}
  end

  def handle_info(_, s), do: {:noreply, s}

  defp take(key, pid) do
    case :ets.select_reverse(@table, [{{{key, :_, :_}, :_}, [], [:"$_"]}], 1) do
      {[{{_, at, _} = k, conn}], _} ->
        :ets.delete(@table, k)
        handover(key, pid, conn, now() - at > @idle_ms)

      _ ->
        :none
    end
  end

  defp handover(key, pid, conn, true = _stale) do
    close(conn)
    take(key, pid)
  end

  defp handover(key, pid, conn, false) do
    case Mint.HTTP.controlling_process(conn, pid) do
      {:ok, conn} ->
        {:ok, conn}

      _ ->
        close(conn)
        take(key, pid)
    end
  end

  defp close(conn) do
    Mint.HTTP.close(conn)
    :ok
  end

  defp now, do: System.monotonic_time(:millisecond)
end
