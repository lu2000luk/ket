defmodule Ket.Analytics.Freeze do
  @moduledoc """
  The analytics write freeze (11 §10.5): `ket analytics freeze`, the Ops `analytics.freeze` / `analytics.unfreeze`,
  so `ket migrate` can copy a live install whose analytics writes are held.

  The freeze is a row in the app DB table `analytics_freezes` (it survives restarts) broadcast over `Ket.PubSub`;
  every node keeps it in `:persistent_term` (`frozen?/0` is one lookup) and applies it locally:

    * the ingest batchers stop reading and flushing (`Ket.Ingest.Batcher`); the WAL keeps accepting, as during an
      analytics outage (01 §6.3), and the 503 gate at 80 % of `KET_WAL_MAX_BYTES` still applies;
    * the Oban queues that write analytics pause on this node (`queues/0`: `cohorts`, `compliance`, `exports`,
      `ch_maint`, `rollups`);
    * every other write through `Ket.Analytics` (`insert/3`, `insert_select/3`, `delete/3`, `update/4`, ...) is
      refused with `%Ket.Analytics.Error{kind: :frozen}`, which writers treat like an unavailable database. The
      script and AI observe writers keep at most 10 000 rows per table while frozen and drop the rest
      (`[:ket, :analytics, :frozen, :dropped]`, metric `ket_analytics_frozen_dropped_total`).

  `freeze/1` returns once this node's ingest batchers finished the insert they had in flight (`quiesce/0`); other
  nodes quiesce when the broadcast reaches them.

  The stored row survives the restart: after `ket migrate` the operator switches `KET_ANALYTICS_DB`, restarts (the
  node comes up frozen on the new backend) and runs `ket analytics unfreeze`: the WAL drains into the new backend.
  """
  use GenServer

  import Ecto.Query, only: [from: 2]

  require Logger

  @topic "ket:analytics_freeze"
  @key {__MODULE__, :state}
  @scope "analytics"
  @queues ~w(cohorts compliance exports ch_maint rollups)a
  @frozen_buffer 10_000

  @type state :: %{by: String.t(), since: DateTime.t()}

  @doc "The Oban queues a freeze pauses."
  @spec queues() :: [atom]
  def queues, do: @queues

  @doc "Rows a direct writer keeps per table while frozen; the rest are dropped."
  @spec frozen_buffer() :: pos_integer
  def frozen_buffer, do: @frozen_buffer

  @doc "True while this node holds analytics writes."
  @spec frozen?() :: boolean
  def frozen?, do: :persistent_term.get(@key, nil) != nil

  @doc "`%{frozen, by, since, queues}` of this node."
  @spec status() :: %{
          frozen: boolean,
          by: String.t() | nil,
          since: DateTime.t() | nil,
          queues: [atom]
        }
  def status do
    case :persistent_term.get(@key, nil) do
      nil -> %{frozen: false, by: nil, since: nil, queues: @queues}
      %{by: by, since: since} -> %{frozen: true, by: by, since: since, queues: @queues}
    end
  end

  @doc """
  Freezes analytics writes on every node; `by` names who asked (`cli`, a member id). Stored first, so a node that
  starts later is frozen too. Freezing a frozen install keeps the first `since`.
  """
  @spec freeze(String.t()) :: :ok | {:error, term}
  def freeze(by) when is_binary(by) do
    case :persistent_term.get(@key, nil) do
      %{} ->
        quiesce()

      nil ->
        state = %{by: by, since: DateTime.utc_now() |> DateTime.truncate(:millisecond)}

        with :ok <- store(state) do
          apply_state(state)
          broadcast({:analytics_freeze, state, node()})
          Logger.warning("analytics writes frozen by #{by}")
          quiesce()
        end
    end
  end

  @doc """
  Waits until this node's ingest batchers (the `Ket.Cluster` group `:ket_analytics_writers`) have no insert in
  flight: `:ok`, or `{:error, :busy}` when one is still running after its drain time.
  """
  @spec quiesce() :: :ok | {:error, :busy}
  def quiesce do
    results = for pid <- writers(), node(pid) == node(), do: quiesce(pid)
    if Enum.all?(results, &(&1 == :ok)), do: :ok, else: {:error, :busy}
  end

  defp quiesce(pid) do
    GenServer.call(pid, :quiesce, 15_000)
  catch
    # a batcher that stopped meanwhile holds nothing
    :exit, _ -> if Process.alive?(pid), do: :busy, else: :ok
  end

  defp writers do
    Ket.Cluster.group(:ket_analytics_writers)
  rescue
    ArgumentError -> []
  end

  @doc "Lifts the freeze on every node; the batchers drain what the WAL holds."
  @spec unfreeze(String.t()) :: :ok | {:error, term}
  def unfreeze(by) when is_binary(by) do
    with :ok <- unstore() do
      apply_state(nil)
      broadcast({:analytics_freeze, nil, node()})
      Logger.warning("analytics writes unfrozen by #{by}")
      :ok
    end
  end

  @doc "The freeze stored in the app DB behind `repo` (`ket migrate`'s precondition, 11 §10.3)."
  @spec stored(module) :: {:ok, state | nil} | {:error, term}
  def stored(repo \\ Ket.Repo.impl()) do
    query =
      from(f in "analytics_freezes",
        where: f.scope == @scope,
        select: %{by: f.frozen_by, at: f.frozen_at_ms}
      )

    case repo.one(query) do
      nil -> {:ok, nil}
      %{by: by, at: at} -> {:ok, %{by: by, since: DateTime.from_unix!(at, :millisecond)}}
    end
  rescue
    e -> {:error, Exception.message(e)}
  end

  defp store(%{by: by, since: since}) do
    Ket.Repo.insert_all(
      "analytics_freezes",
      [%{scope: @scope, frozen_by: by, frozen_at_ms: DateTime.to_unix(since, :millisecond)}],
      on_conflict: {:replace, [:frozen_by, :frozen_at_ms]},
      conflict_target: [:scope]
    )

    :ok
  rescue
    e -> {:error, Exception.message(e)}
  end

  defp unstore do
    Ket.Repo.delete_all(from(f in "analytics_freezes", where: f.scope == @scope))
    :ok
  rescue
    e -> {:error, Exception.message(e)}
  end

  defp broadcast(msg) do
    Phoenix.PubSub.broadcast_from(Ket.PubSub, self(), @topic, msg)
  rescue
    # no PubSub (a CLI process): the other nodes load the row when they start
    ArgumentError -> :ok
  end

  # this node: the flag, then the queues
  defp apply_state(nil) do
    if :persistent_term.get(@key, nil) != nil, do: :persistent_term.erase(@key)
    each_queue(&Oban.resume_queue/2)
  end

  defp apply_state(state) do
    :persistent_term.put(@key, state)
    each_queue(&Oban.pause_queue/2)
  end

  # a node without Oban (no app DB) or without the queue (not a jobs node) has nothing to pause
  defp each_queue(fun) do
    for q <- @queues do
      try do
        fun.(Oban, queue: q, local_only: true)
      rescue
        _ -> :ok
      catch
        :exit, _ -> :ok
      end
    end

    :ok
  end

  @doc "Telemetry for rows a direct writer dropped while frozen."
  @spec dropped(non_neg_integer, String.t()) :: :ok
  def dropped(0, _table), do: :ok

  def dropped(n, table),
    do: :telemetry.execute([:ket, :analytics, :frozen, :dropped], %{rows: n}, %{table: table})

  # ---- server: one per node, follows the broadcasts and loads the stored freeze at start ----

  @doc false
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @impl true
  def init(opts) do
    Phoenix.PubSub.subscribe(Ket.PubSub, @topic)
    {:ok, opts, {:continue, :load}}
  end

  @impl true
  def handle_continue(:load, opts) do
    if Keyword.get(opts, :load, true) do
      case stored() do
        {:ok, nil} -> :ok
        {:ok, state} -> apply_state(state)
        # the app DB is away or not migrated yet: unfrozen until a broadcast says otherwise
        {:error, _} -> :ok
      end
    end

    {:noreply, opts}
  end

  @impl true
  # the freezing node quiesced in `freeze/1`; another node waits for its own writers, off this server
  def handle_info({:analytics_freeze, state, origin}, opts) do
    apply_state(state)
    if state && origin != node(), do: Task.start(&quiesce/0)
    {:noreply, opts}
  end

  def handle_info(_msg, opts), do: {:noreply, opts}
end
