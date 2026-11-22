defmodule Ket.AI.Conversations.Writer do
  @moduledoc """
  Batches `ai_conversations` rows (04 §9.2): the shard owner casts each changed entry here (`put/1`) and every
  `flush_ms` (1 s) the latest row per conversation is upserted in one statement. The rows are a queryable copy (the
  owner's entry persists in `shard_state`), so a failed batch is dropped with a warning and the next change of
  each conversation writes it again; at most `max_rows` (100k) rows wait, newer ones beyond that are dropped.
  """
  use GenServer

  require Logger

  alias Ket.AI.Conversation
  alias Ket.Repo

  @flush_ms 1_000
  @max_rows 100_000
  @fields ~w(external_id user_id model_override effort_override params_override metadata turns messages tokens_in
             tokens_out cache_read cache_write cost_micros last_seen_at ended_at)a

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @doc "Queues `row` (an `ai_conversations` row map); a later row of the same id replaces it."
  @spec put(map()) :: :ok
  def put(row), do: GenServer.cast(__MODULE__, {:put, row})

  @doc "Writes every queued row now; returns once committed (tests, shutdown)."
  @spec flush() :: :ok
  def flush, do: GenServer.call(__MODULE__, :flush, 30_000)

  @impl true
  def init(opts) do
    Process.flag(:trap_exit, true)
    ms = Keyword.get(opts, :flush_ms, @flush_ms)
    Process.send_after(self(), :tick, ms)
    {:ok, %{rows: %{}, ms: ms}}
  end

  @impl true
  def handle_cast({:put, row}, s) do
    if map_size(s.rows) >= @max_rows and not Map.has_key?(s.rows, row.id),
      do: {:noreply, s},
      else: {:noreply, %{s | rows: Map.put(s.rows, row.id, row)}}
  end

  @impl true
  def handle_call(:flush, _from, s), do: {:reply, :ok, write(s)}

  @impl true
  def handle_info(:tick, s) do
    Process.send_after(self(), :tick, s.ms)
    {:noreply, write(s)}
  end

  def handle_info(_, s), do: {:noreply, s}

  @impl true
  def terminate(_reason, s), do: write(s)

  defp write(%{rows: rows} = s) when map_size(rows) == 0, do: s

  defp write(s) do
    # under the bind-parameter limits of both dialects; a refused chunk (e.g. a row of a deleted env) is retried
    # row by row so the others still land
    dropped =
      s.rows
      |> Map.values()
      |> Enum.chunk_every(500)
      |> Enum.map(fn chunk ->
        case insert(chunk) do
          :ok -> 0
          :error -> Enum.count(chunk, &(insert([&1]) == :error))
        end
      end)
      |> Enum.sum()

    if dropped > 0, do: Logger.warning("ket ai: #{dropped} ai_conversations rows not written")
    %{s | rows: %{}}
  end

  defp insert(rows) do
    Repo.insert_all(Conversation, rows, on_conflict: {:replace, @fields}, conflict_target: [:id])
    :ok
  rescue
    _ -> :error
  end
end
