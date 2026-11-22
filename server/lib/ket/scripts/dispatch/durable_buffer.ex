defmodule Ket.Scripts.Dispatch.DurableBuffer do
  @moduledoc """
  Batches the `Ket.Scripts.Jobs.Invoke` jobs of durable `.background` hooks fired at a call site (AI, crash,
  feedback, users, sessions; 03 §10.1): `add/1` never blocks the call site, and every 50 ms the buffer is inserted
  with `Ket.Scripts.Jobs.Invoke.spill/3` (queue `scripts`, 500 per `Oban.insert_all`). Started on every node
  (`Ket.Application`), since any node may fire a hook; a node without it inserts in the caller.

  Bounded: past 10 000 buffered invocations (the Oban insert rate fell behind, R6) new ones are shed with
  `[:ket, :scripts, :hook, :dropped]` (`reason: :buffer_full`). The count is an atomic the caller checks before it
  casts, so the cap also holds while an insert stalls and casts would pile up in the mailbox. Pending invocations
  are inserted on shutdown.
  """
  use GenServer

  alias Ket.Scripts.Jobs.Invoke

  @flush_ms 50
  @max 10_000

  def start_link(opts \\ []) do
    # set before the name is registered: `add/1` finds the counter whenever it finds the process
    :persistent_term.put(__MODULE__, :atomics.new(1, signed: true))
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @doc "Queues durable invocation args for the next insert."
  @spec add([map()]) :: :ok
  def add([]), do: :ok

  def add(args) do
    case Process.whereis(__MODULE__) do
      nil ->
        Invoke.spill(args, :scripts)
        :ok

      pid ->
        pending = :persistent_term.get(__MODULE__)
        n = length(args)
        over = max(:atomics.add_get(pending, 1, n) - @max, 0)
        {keep, shed} = Enum.split(args, n - min(over, n))
        if shed != [], do: :atomics.sub(pending, 1, length(shed))
        shed(shed)
        if keep != [], do: GenServer.cast(pid, {:add, keep})
        :ok
    end
  end

  defp shed(args) do
    for {env, n} <- Enum.frequencies_by(args, & &1["env"]),
        do:
          :telemetry.execute([:ket, :scripts, :hook, :dropped], %{count: n}, %{
            env: env,
            reason: :buffer_full
          })
  end

  @doc "Inserts what is buffered now (tests, drain)."
  @spec flush() :: :ok
  def flush, do: GenServer.call(__MODULE__, :flush)

  @impl true
  def init(_opts) do
    Process.flag(:trap_exit, true)
    {:ok, %{buf: [], n: 0, timer: nil}}
  end

  @impl true
  def handle_cast({:add, args}, st) do
    timer = st.timer || Process.send_after(self(), :flush, @flush_ms)
    {:noreply, %{st | buf: Enum.reverse(args, st.buf), n: st.n + length(args), timer: timer}}
  end

  @impl true
  def handle_call(:flush, _from, st), do: {:reply, :ok, insert(st)}

  @impl true
  def handle_info(:flush, st), do: {:noreply, insert(%{st | timer: nil})}

  @impl true
  def terminate(_reason, st), do: insert(st)

  defp insert(%{buf: []} = st), do: st

  defp insert(st) do
    if st.timer, do: Process.cancel_timer(st.timer)
    Invoke.spill(Enum.reverse(st.buf), :scripts)
    :atomics.sub(:persistent_term.get(__MODULE__), 1, st.n)
    %{st | buf: [], n: 0, timer: nil}
  end
end
