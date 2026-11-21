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

  @doc "Requests currently inside `run/1`."
  def inflight, do: :atomics.get(:persistent_term.get(@key), 1)

  defp max, do: Application.get_env(:ket, :ingest, [])[:max_inflight] || @default_max
end
