defmodule Ket.AI.Conversations.Writer do
  @moduledoc """
  Batches `ai_conversations` rows (04 §9.2): the shard owner casts each changed entry here (`put/1`) and every
  `flush_ms` (1 s) the latest row per conversation is upserted in one statement. The rows are a queryable copy (the
  owner's entry persists in `shard_state`), so a failed batch is dropped with a warning and the next change of
  each conversation writes it again; at most `max_rows` (100k) rows wait, newer ones beyond that are dropped.
  """
  use GenServer

  require Logger

  import Ecto.Query, only: [from: 2]

  alias Ket.AI.Conversation
  alias Ket.Repo

  @flush_ms 1_000
  @max_rows 100_000
  @fields ~w(external_id user_id model_override effort_override params_override metadata turns messages tokens_in
             tokens_out cache_read cache_write cost_micros last_seen_at ended_at identified_by provider_id provider
             upstream_model key_id alias_id cache_hits)a

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @doc "Queues `row` (an `ai_conversations` row map); a later row of the same env and id replaces it."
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
    # keyed by env too: another env's row naming the same id must not displace this one before own/1 sees it
    k = {row.env_id, row.id}

    if map_size(s.rows) >= @max_rows and not Map.has_key?(s.rows, k),
      do: {:noreply, s},
      else: {:noreply, %{s | rows: Map.put(s.rows, k, row)}}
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
    case own(rows) do
      [] ->
        :ok

      rows ->
        Repo.insert_all(Conversation, rows,
          on_conflict: {:replace, @fields},
          conflict_target: [:id]
        )

        :ok
    end
  rescue
    _ -> :error
  end

  # a client may send any cnv_ id (ket-conversation-id): the upsert keys on id alone, so a row another env already
  # holds is never overwritten. shortcut: two nodes first-inserting one id for two envs in the same instant can still
  # race, upgrade to a conflict target of [:env_id, :id] if ids ever stop being global.
  defp own(rows) do
    held =
      Repo.all(
        from c in Conversation,
          where: c.id in ^Enum.map(rows, & &1.id),
          select: {c.id, c.env_id}
      )
      |> Map.new()

    Enum.filter(rows, &(Map.get(held, &1.id, &1.env_id) == &1.env_id))
  end
end
