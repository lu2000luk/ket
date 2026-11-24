defmodule Ket.Ingest.Tables do
  @moduledoc """
  Owner of the edge ETS tables (rate buckets, batch-id cache, consent and enrichment configs, DSR suppression
  snapshots, cookieless salts, the PII finding sample throttle, group types) and their periodic sweep; clears a
  cached consent config or suppression snapshot on its change message and an enrichment config (`Ket.Ingest.EnvConfig`) on
  its env's `cfg:<env_id>` message: one small subscriber process per env loaded on this node (a PubSub message
  names no env), at most 10,000 (past that the 10 s TTL applies). Also owns the skew memo (`Ket.Ingest.Skew`) and
  the batcher health table (`Ket.Ingest.Batcher.health/1`). Edge role child.
  """
  use GenServer

  alias Ket.Compliance.{Consent, Cookieless, Suppression}
  alias Ket.Compliance.PII.Findings
  alias Ket.Ingest.{Batcher, Dedup, EnvConfig, Inflight, RateLimit, Skew}

  @sweep_ms 30_000
  @max_watched 10_000

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @impl true
  def init(_) do
    RateLimit.create()
    Dedup.create()
    Inflight.create()
    Consent.create()
    EnvConfig.create()
    Cookieless.create()
    Findings.create()
    Suppression.create()
    Ket.Groups.create()
    Skew.create()
    Batcher.create_health()
    :ok = Phoenix.PubSub.subscribe(Ket.PubSub, Consent.topic())
    :ok = Phoenix.PubSub.subscribe(Ket.PubSub, Suppression.topic())
    # the edge count that splits the rate limits (02 §6.3)
    :ok = Ket.Cluster.join(:edge)
    Process.send_after(self(), :sweep, @sweep_ms)
    {:ok, %{}}
  end

  @impl true
  def handle_info(:sweep, state) do
    RateLimit.sweep()
    Dedup.sweep()
    Cookieless.sweep()
    Findings.sweep()
    Skew.sweep()
    Process.send_after(self(), :sweep, @sweep_ms)
    {:noreply, state}
  end

  def handle_info({:consent_config, env_id}, state) do
    Consent.invalidate(env_id)
    {:noreply, state}
  end

  def handle_info({:suppression, env_id}, state) do
    Suppression.invalidate(env_id)
    {:noreply, state}
  end

  def handle_info({:watch_env, env_id}, watched) do
    if Map.has_key?(watched, env_id) or map_size(watched) >= @max_watched,
      do: {:noreply, watched},
      else: {:noreply, Map.put(watched, env_id, watcher(env_id))}
  end

  def handle_info(_msg, state), do: {:noreply, state}

  # subscribed before this returns, so a change after it always reaches the cache
  defp watcher(env_id) do
    parent = self()

    pid =
      spawn_link(fn ->
        :ok = Phoenix.PubSub.subscribe(Ket.PubSub, EnvConfig.topic(env_id))
        send(parent, {:watching, self()})
        # a change between the load and this subscription would be missed: drop that load too
        EnvConfig.invalidate(env_id)
        listen(env_id)
      end)

    receive do
      {:watching, ^pid} -> pid
    end
  end

  defp listen(env_id) do
    receive do
      {:cfg_changed, _kind, _version} -> EnvConfig.invalidate(env_id)
      # tests: every earlier message has been handled
      {:sync, from, ref} -> send(from, {ref, :ok})
      _ -> :ok
    end

    listen(env_id)
  end
end
