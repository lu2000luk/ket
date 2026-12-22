defmodule Ket.IngestWALMemory do
  @moduledoc "Test sink: keeps appended events in an ETS table; `fail(true)` makes appends fail, `fail(n)` those
  after the next `n`. Call `init/0` once (test_helper)."
  # test-only code: unchecked boundary
  use Boundary, check: [in: false, out: false]
  @behaviour Ket.Ingest.WAL

  @table :ket_ingest_wal_memory

  def init, do: :ets.new(@table, [:ordered_set, :public, :named_table])

  @impl true
  def append(env_id, events) do
    if fail?() do
      {:error, :unavailable}
    else
      :ets.insert(@table, {System.unique_integer([:monotonic]), env_id, events})
      :ok
    end
  end

  @impl true
  def pressure,
    do: if(match?([{:pressure, true}], :ets.lookup(@table, :pressure)), do: :high, else: :ok)

  @impl true
  def level do
    cond do
      pressure() == :high -> :high
      match?([{:half, true}], :ets.lookup(@table, :half)) -> :half
      true -> :ok
    end
  end

  @doc "Every append so far as `{env_id, events}`, oldest first."
  def appended, do: for({_, env, events} <- :ets.tab2list(@table), do: {env, events})

  def reset do
    :ets.delete_all_objects(@table)
    :ets.insert(@table, [{:fail, false}, {:pressure, false}, {:half, false}])
  end

  def set_pressure(bool), do: :ets.insert(@table, {:pressure, bool})
  def set_half(bool), do: :ets.insert(@table, {:half, bool})
  def fail(bool_or_n), do: :ets.insert(@table, {:fail, bool_or_n})

  defp fail? do
    case :ets.lookup(@table, :fail) do
      [{:fail, n}] when is_integer(n) and n > 0 -> not fail(n - 1)
      [{:fail, v}] -> v in [true, 0]
      [] -> false
    end
  end
end
