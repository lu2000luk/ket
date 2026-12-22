defmodule Ket.Ingest.WAL do
  @moduledoc """
  The durable sink the ingest pipeline appends to (01 §6.3, 02 §6.6). The request is answered 200 only after `append/2`
  returns `:ok`, which means the events survive a crash of this node.

  The implementation is `config :ket, :ingest, wal: Module`: `Ket.Ingest.WAL.Disk` (the group-commit file log,
  `Ket.Ingest.WAL.Log`) in prod, `Ket.Ingest.WAL.Unavailable` when unset; tests use `Ket.IngestWALMemory`.
  `append/2` takes the node's normalized events (`t:Ket.Ingest.event/0`); the batchers encode them to RowBinary
  (`Ket.Ingest.Rows`) when they read the log, `Ket.Ingest.Enrich` (02 §6.5) hands it `{event, columns}` pairs.
  """

  alias Ket.Ingest.{Batcher, Rows}

  @callback append(env_id :: String.t(), events :: [Ket.Ingest.event()]) :: :ok | {:error, term()}

  @doc "`:high` while the WAL disk is above its gate (80 % of `KET_WAL_MAX_BYTES`, 02 §6.3): the edge sheds with 503."
  @callback pressure() :: :ok | :high

  @doc """
  `pressure/0` with a step before it: `:half` while the bytes behind the slowest checkpoint reach 50 % of
  `KET_WAL_MAX_BYTES` (13 §20.3: request traces are dropped first, before ingest sheds at the gate).
  """
  @callback level() :: :ok | :half | :high
  @optional_callbacks level: 0

  @spec append(String.t(), [Ket.Ingest.event()]) :: :ok | {:error, term()}
  def append(env_id, events), do: impl().append(env_id, events)

  @spec pressure() :: :ok | :high
  def pressure, do: impl().pressure()

  @doc "The sink's `level/0` (a sink without one: its `pressure/0`)."
  @spec level() :: :ok | :half | :high
  def level do
    m = impl()

    if Code.ensure_loaded?(m) and function_exported?(m, :level, 0),
      do: m.level(),
      else: m.pressure()
  end

  @doc """
  The edge role's children: with the disk sink, `pipeline/3` on the configured `KET_WAL_*` options and the
  analytics `:write` pool. Started after the analytics pools and before the public listener, so it stops after the listener
  (in-flight requests finish first) and the batchers flush before the log closes (02 §6.1). `budgeted` are the
  log's budgeted consumers (`pipeline/3`), e.g. the hook WAL consumer of the scripts context (03 §10.1); `tables`
  the per-table batcher options of `pipeline/4` (the crash pipeline's `prepare`, 06 §2.4).
  """
  @spec children([{atom(), Supervisor.child_spec(), pos_integer()}], map()) ::
          [Supervisor.child_spec()]
  def children(budgeted \\ [], tables \\ %{}) do
    cfg = Application.get_env(:ket, :ingest, [])

    if impl() == __MODULE__.Disk,
      do: [
        pipeline(
          [dir: cfg[:wal_dir], max_bytes: cfg[:wal_max_bytes], fsync: cfg[:wal_fsync]],
          [],
          budgeted,
          tables
        )
      ],
      else: []
  end

  @doc """
  The log and one `Ket.Ingest.Batcher` per `Ket.Ingest.Rows.tables/0`, `:rest_for_one`: a log restart (recovery
  scan) restarts the batchers, which replay from their checkpoints while the edge already serves (boot replay,
  01 §6.3 step 6). `batcher_opts` go to every batcher (e.g. `conn:`). The log's `consumers` default to the
  batchers' checkpoint names plus the budgeted ones.

  `budgeted` is `[{checkpoint_name, child_spec, cap_bytes}]`: consumers with their own retention budget
  (`Ket.Ingest.WAL.Log` `budgeted:`), started after the batchers, so a log restart restarts them too. A consumer's
  child spec should not take the pipeline down when it crash-loops (a `:transient` supervisor around it).
  `tables` adds options to one table's batcher only (`%{crash_occurrences: [prepare: fun]}`).
  """
  @spec pipeline(keyword(), keyword(), [{atom(), Supervisor.child_spec(), pos_integer()}], map()) ::
          Supervisor.child_spec()
  # t is from the closed Rows.tables() list
  # sobelow_skip ["DOS.BinToAtom"]
  def pipeline(log_opts, batcher_opts \\ [], budgeted \\ [], tables \\ %{}) do
    batchers =
      for t <- Rows.tables(), do: {Batcher, [table: t] ++ batcher_opts ++ Map.get(tables, t, [])}

    # the batchers' default checkpoint names: a table a release dropped no longer pins truncation
    names = for(t <- Rows.tables(), do: :"ch_#{t}") ++ for({name, _, _} <- budgeted, do: name)

    log_opts =
      log_opts
      |> Keyword.put_new(:consumers, names)
      |> Keyword.put_new(:budgeted, for({name, _, cap} <- budgeted, do: {name, cap}))

    %{
      id: __MODULE__.Supervisor,
      type: :supervisor,
      start:
        {Supervisor, :start_link,
         [
           [{__MODULE__.Log, log_opts} | batchers] ++ for({_, child, _} <- budgeted, do: child),
           [strategy: :rest_for_one]
         ]}
    }
  end

  @doc """
  A budgeted consumer (`children/1`) that reads the log with one cursor per member (`Ket.Ingest.WAL.Group`): the
  OTel forwarders have one member per destination and environment (21 §5.2), other sinks bring their own `start`
  module. `opts` are the group's: `members`, `topics`, `max_lag_ms`, `max_bytes`, `server`. The log stops waiting
  for a stopped group at twice `max_bytes`; a group that crash-loops stops alone, not the pipeline.
  """
  @spec consumer(atom(), {module(), term()}, keyword()) ::
          {atom(), Supervisor.child_spec(), pos_integer()}
  def consumer(name, start, opts) do
    child = {__MODULE__.Group, [name: name, start: start] ++ opts}

    spec = %{
      id: {__MODULE__.Group, name},
      type: :supervisor,
      restart: :transient,
      start:
        {Supervisor, :start_link,
         [[child], [strategy: :one_for_one, max_restarts: 10, max_seconds: 60]]}
    }

    {name, spec, 2 * Keyword.fetch!(opts, :max_bytes)}
  end

  defp impl, do: Application.get_env(:ket, :ingest, [])[:wal] || __MODULE__.Unavailable
end

defmodule Ket.Ingest.WAL.Unavailable do
  @moduledoc "The default sink until the real WAL lands: refuses every append, so the edge answers 503 and never acks a loss."
  @behaviour Ket.Ingest.WAL

  @impl true
  def append(_env_id, _events), do: {:error, :unavailable}

  @impl true
  def pressure, do: :high
end

defmodule Ket.Ingest.WAL.Disk do
  @moduledoc "The production sink: `Ket.Ingest.WAL.Log` on `KET_WAL_DIR`, started by the edge role."
  @behaviour Ket.Ingest.WAL

  alias Ket.Ingest.WAL.Log

  @impl true
  def append(env_id, events) do
    case Log.append(env_id, events) do
      {:ok, _pos} -> :ok
      {:error, _} = error -> error
    end
  end

  @impl true
  defdelegate pressure, to: Log

  @impl true
  defdelegate level, to: Log
end
