defmodule Ket.Ingest.Tables do
  @moduledoc """
  Owner of the edge ETS tables (rate buckets, batch-id cache, consent and enrichment configs, cookieless salts, group types) and their periodic
  sweep; clears a cached consent config on its change message. Edge role child.
  """
  use GenServer

  alias Ket.Compliance.{Consent, Cookieless}
  alias Ket.Ingest.{Dedup, EnvConfig, Inflight, RateLimit}

  @sweep_ms 30_000

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @impl true
  def init(_) do
    RateLimit.create()
    Dedup.create()
    Inflight.create()
    Consent.create()
    EnvConfig.create()
    Cookieless.create()
    Ket.Groups.create()
    :ok = Phoenix.PubSub.subscribe(Ket.PubSub, Consent.topic())
    # the edge count that splits the rate limits (02 §6.3)
    :ok = Ket.Cluster.join(:edge)
    Process.send_after(self(), :sweep, @sweep_ms)
    {:ok, nil}
  end

  @impl true
  def handle_info(:sweep, state) do
    RateLimit.sweep()
    Dedup.sweep()
    Cookieless.sweep()
    Process.send_after(self(), :sweep, @sweep_ms)
    {:noreply, state}
  end

  def handle_info({:consent_config, env_id}, state) do
    Consent.invalidate(env_id)
    {:noreply, state}
  end
end
