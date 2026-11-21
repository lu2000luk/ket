defmodule Ket.Ingest.Tables do
  @moduledoc "Owner of the edge ETS tables (rate buckets, batch-id cache) and their periodic sweep. Edge role child."
  use GenServer

  alias Ket.Ingest.{Dedup, Inflight, RateLimit}

  @sweep_ms 30_000

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @impl true
  def init(_) do
    RateLimit.create()
    Dedup.create()
    Inflight.create()
    # the edge count that splits the rate limits (02 §6.3)
    :ok = Ket.Cluster.join(:edge)
    Process.send_after(self(), :sweep, @sweep_ms)
    {:ok, nil}
  end

  @impl true
  def handle_info(:sweep, state) do
    RateLimit.sweep()
    Dedup.sweep()
    Process.send_after(self(), :sweep, @sweep_ms)
    {:noreply, state}
  end
end
