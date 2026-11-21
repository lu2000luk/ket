defmodule Ket.Ingest.Inflight do
  @moduledoc """
  The in-flight request bound (02 §6.3, `KET_INGEST_MAX_INFLIGHT`): an `:atomics` counter around the edge handler.
  `run/1` takes a slot or answers `:full`, and gives it back on every exit (return, raise, throw, exit).

  shortcut: a handler process killed outright (not an exit signal it can unwind from) leaks its slot; the
  counter is rebuilt on a node restart. Add a monitor sweep if that ever shows in `inflight/0`.
  """

  @key {__MODULE__, :counter}
  @default_max 4096

  @doc false
  def create, do: :persistent_term.put(@key, :atomics.new(1, signed: true))

  @spec run((-> result)) :: result | :full when result: var
  def run(fun) do
    case :persistent_term.get(@key, nil) do
      # not started (an edge-less node): no bound to enforce
      nil ->
        fun.()

      ref ->
        if :atomics.add_get(ref, 1, 1) > max() do
          :atomics.sub(ref, 1, 1)
          :full
        else
          try do
            fun.()
          after
            :atomics.sub(ref, 1, 1)
          end
        end
    end
  end

  @doc """
  Runs `fun` in the caller inside `run/1`, killing the caller if `fun` takes longer than `ms`: a blocked socket read
  cannot be interrupted any other way (Bandit's `read_timeout` is per receive, so a dripped chunked body never times
  out). The watchdog gives the caller's slot back before the kill, so the slot is not leaked.
  """
  @spec deadline(pos_integer(), (-> result)) :: result when result: var
  def deadline(ms, fun) do
    caller = self()
    ref = :persistent_term.get(@key, nil)
    # whoever flips 0 -> 1 first owns the ending: the caller (finished) or the watchdog (kill)
    flag = :atomics.new(1, signed: false)

    dog = spawn(fn -> watch(caller, ref, flag, ms) end)

    try do
      fun.()
    after
      # lost the race: the watchdog already released the slot and is killing us, `run/1` must not release it again
      if :atomics.compare_exchange(flag, 1, 0, 1) == :ok,
        do: Process.exit(dog, :kill),
        else: Process.sleep(:infinity)
    end
  end

  @doc "The whole-body read deadline (ms) of the edge readers that hold a slot (`:ingest` `body_deadline_ms`, 20 s)."
  @spec body_deadline() :: pos_integer()
  def body_deadline, do: Application.get_env(:ket, :ingest, [])[:body_deadline_ms] || 20_000

  defp watch(caller, ref, flag, ms) do
    mon = Process.monitor(caller)

    receive do
      {:DOWN, ^mon, _, _, _} -> :ok
    after
      ms -> if :atomics.compare_exchange(flag, 1, 0, 1) == :ok, do: kill(caller, ref)
    end
  end

  defp kill(caller, ref) do
    if ref, do: :atomics.sub(ref, 1, 1)
    Process.exit(caller, :kill)
  end

  @doc "Requests currently inside `run/1`."
  def inflight, do: :atomics.get(:persistent_term.get(@key), 1)

  defp max, do: Application.get_env(:ket, :ingest, [])[:max_inflight] || @default_max
end
