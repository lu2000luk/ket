defmodule Ket.Ingest.WAL do
  @moduledoc """
  The durable sink the ingest pipeline appends to (01 §6.3, 02 §6.6). The request is answered 200 only after `append/2`
  returns `:ok`, which means the events survive a crash of this node.

  The implementation is `config :ket, :ingest, wal: Module`. The group-commit file WAL replaces
  `Ket.Ingest.WAL.Unavailable` (roadmap #23); tests use `Ket.IngestWALMemory`. `append/2` takes the node's
  normalized events (`t:Ket.Ingest.event/0`); the enrichment and RowBinary steps will sit in front of it.
  """

  @callback append(env_id :: String.t(), events :: [Ket.Ingest.event()]) :: :ok | {:error, term()}

  @doc "`:high` while the WAL disk is above its gate (80 % of `KET_WAL_MAX_BYTES`, 02 §6.3): the edge sheds with 503."
  @callback pressure() :: :ok | :high

  @spec append(String.t(), [Ket.Ingest.event()]) :: :ok | {:error, term()}
  def append(env_id, events), do: impl().append(env_id, events)

  @spec pressure() :: :ok | :high
  def pressure, do: impl().pressure()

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
