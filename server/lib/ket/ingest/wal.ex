defmodule Ket.Ingest.WAL do
  @moduledoc """
  The durable sink the ingest pipeline appends to (01 §6.3, 02 §6.6). The request is answered 200 only after `append/2`
  returns `:ok`, which means the events survive a crash of this node.

  The implementation is `config :ket, :ingest, wal: Module`: `Ket.Ingest.WAL.Disk` (the group-commit file log,
  `Ket.Ingest.WAL.Log`) in prod, `Ket.Ingest.WAL.Unavailable` when unset; tests use `Ket.IngestWALMemory`.
  `append/2` takes the node's normalized events (`t:Ket.Ingest.event/0`); the enrichment and RowBinary steps will sit in front of it.
  """

  @callback append(env_id :: String.t(), events :: [Ket.Ingest.event()]) :: :ok | {:error, term()}

  @doc "`:high` while the WAL disk is above its gate (80 % of `KET_WAL_MAX_BYTES`, 02 §6.3): the edge sheds with 503."
  @callback pressure() :: :ok | :high

  @spec append(String.t(), [Ket.Ingest.event()]) :: :ok | {:error, term()}
  def append(env_id, events), do: impl().append(env_id, events)

  @spec pressure() :: :ok | :high
  def pressure, do: impl().pressure()

  @doc "The edge role's children: the disk log when it is the configured sink."
  @spec children() :: [Supervisor.child_spec() | {module(), keyword()}]
  def children do
    cfg = Application.get_env(:ket, :ingest, [])

    if impl() == __MODULE__.Disk,
      do: [
        {__MODULE__.Log,
         dir: cfg[:wal_dir], max_bytes: cfg[:wal_max_bytes], fsync: cfg[:wal_fsync]}
      ],
      else: []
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
end
