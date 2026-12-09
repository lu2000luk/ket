defmodule Ket.Cluster.Drain do
  @moduledoc """
  Graceful shutdown for rolling upgrades (08 §6, #126). On SIGTERM a node:

  1. starts draining (`begin/0`): readiness answers 503 (`/_health/ready` check `draining`), so the load balancer
     or Kubernetes stops sending it traffic, and the edge answers new ingest requests `503 unavailable` with
     `retry-after: 1` and `connection: close` (SDKs retry, landing on another node);
  2. waits `KET_DRAIN_DELAY_MS` (default 5000; compose: set it to 0) for endpoints to update and requests already
     accepted to finish;
  3. stops the release (`:init.stop/0`): role subtrees stop in reverse start order, the public listener first
     (in-flight requests finish), then the batchers flush to the analytics database (≤ 10 s) and the WAL log
     commits what is pending. What a batcher could not insert stays in the WAL, which the next node on the same
     volume (the StatefulSet's PVC) replays from its checkpoints: an event answered 200 is never lost.

  The handler replaces OTP's default `erl_signal_handler` for `:sigterm` (`install/0`, called once at boot on
  release nodes); other signals keep their default. `KET_DRAIN_DELAY_MS` must stay below the orchestrator's grace
  period (Helm: `terminationGracePeriodSeconds` 60).
  """
  @behaviour :gen_event

  require Logger

  @key {__MODULE__, :draining}

  @doc "Whether this node is draining."
  @spec draining?() :: boolean()
  def draining?, do: :persistent_term.get(@key, false)

  @doc "Starts draining (idempotent)."
  @spec begin() :: :ok
  def begin do
    unless draining?() do
      Logger.warning("draining: readiness is down and new ingest is refused; shutting down next")
      :persistent_term.put(@key, true)
    end

    :ok
  end

  @doc false
  # tests: back to serving
  def reset, do: :persistent_term.erase(@key) && :ok

  @doc """
  Puts the SIGTERM handler in place of OTP's default one. `stop` (default `&:init.stop/0`) runs after the delay.
  """
  @spec install(non_neg_integer(), (-> any())) :: :ok | {:error, term()}
  def install(delay_ms, stop \\ &:init.stop/0) do
    case :gen_event.swap_handler(
           :erl_signal_server,
           {:erl_signal_handler, []},
           {__MODULE__, %{delay_ms: delay_ms, stop: stop}}
         ) do
      :ok -> :ok
      {:error, _} = e -> e
    end
  end

  @impl :gen_event
  def init({%{} = st, _swapped}), do: {:ok, st}
  def init(%{} = st), do: {:ok, st}

  @impl :gen_event
  def handle_event(:sigterm, %{delay_ms: delay, stop: stop} = st) do
    begin()
    # off the signal server: the delay must not block other signals
    spawn(fn ->
      Process.sleep(delay)
      stop.()
    end)

    {:ok, st}
  end

  # every other signal: what OTP's erl_signal_handler does
  def handle_event(:sigusr1, st) do
    :erlang.halt(~c"Received SIGUSR1")
    {:ok, st}
  end

  def handle_event(:sigquit, st) do
    :erlang.halt()
    {:ok, st}
  end

  def handle_event(_signal, st), do: {:ok, st}

  @impl :gen_event
  def handle_call(_request, st), do: {:ok, :ok, st}

  @impl :gen_event
  def handle_info(_msg, st), do: {:ok, st}
end
