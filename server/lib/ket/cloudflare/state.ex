defmodule Ket.Cloudflare.State do
  @moduledoc """
  The node-local state of the Cloudflare context in one ETS table this process owns: API rate limits per token
  (`Client`), cached destinations and Logpush jobs (`fetch/3`) and delivery counters (`count/2`, `error/2`), added to
  `cloudflare_destinations` (`cfd_` ids) or `cloudflare_logpush_jobs` (`cfj_`) every `KET_CLOUDFLARE_FLUSH_S` and on
  shutdown. Changed rows are dropped from every node's cache by a broadcast.
  """
  use GenServer

  import Ecto.Query, only: [from: 2]

  require Logger

  alias Ket.Cloudflare
  alias Ket.Cloudflare.{Destination, LogpushJob}
  alias Ket.{Error, Repo}

  @table __MODULE__
  @topic "cloudflare"
  @ttl_ms 10_000
  @counters ~w(requests items bytes rejected deduped sampled limited)a

  @doc false
  def start_link(_), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  @doc false
  def table, do: @table

  @doc "Adds `counts` (`requests`, `items`, `bytes`, `rejected`, `deduped`, `sampled`, `limited`) to a row."
  @spec count(String.t(), map()) :: :ok
  def count(id, counts) do
    ops = for {k, i} <- Enum.with_index(@counters, 2), n = counts[k], n > 0, do: {i, n}
    zero = List.to_tuple([{:count, id} | List.duplicate(0, length(@counters))])
    if ops != [], do: :ets.update_counter(@table, {:count, id}, ops, zero)
    :ok
  rescue
    # the owner restarts: an interval of counters is not worth a refused delivery
    ArgumentError -> :ok
  end

  @doc "Notes a delivery the WAL acknowledged now."
  @spec delivered(String.t()) :: :ok
  def delivered(id), do: put({{:delivered, id}, DateTime.utc_now()})

  @doc "Notes why a delivery was refused (`message` never holds request data)."
  @spec error(String.t(), String.t()) :: :ok
  def error(id, message), do: put({{:error, id}, message, DateTime.utc_now()})

  @doc "Marks the first request that reached Ket for a destination or job."
  @spec verified(struct()) :: :ok
  def verified(%{verified_at: nil, id: id}) do
    q = from(r in one(id), where: is_nil(r.verified_at))
    {n, _} = Repo.update_all(q, set: [verified_at: DateTime.utc_now()])
    if n > 0, do: changed(id), else: :ok
  rescue
    # the delivery is stored; the next one marks it
    _ -> :ok
  end

  def verified(_row), do: :ok

  @doc false
  def put(row) do
    :ets.insert(@table, row)
    :ok
  rescue
    ArgumentError -> :ok
  end

  @doc false
  def lookup(key) do
    case :ets.lookup(@table, key) do
      [row] -> row
      [] -> nil
    end
  rescue
    ArgumentError -> nil
  end

  @doc """
  Row `id` for a delivery, cached on this node for 10 s: `{:ok, nil}` when `load` finds none, and the last known row
  while the app DB is away (`unavailable` when it was never loaded).
  """
  @spec fetch(String.t(), String.t(), (-> struct() | nil)) ::
          {:ok, struct() | nil} | {:error, Error.t()}
  def fetch(id, what, load) do
    now = System.monotonic_time(:millisecond)

    case lookup({:row, id}) do
      {_, row, expires} when expires > now -> {:ok, row}
      {_, row, _} -> load(id, now, what, load, {:ok, row})
      nil -> load(id, now, what, load, nil)
    end
  end

  defp load(id, now, what, load, stale) do
    row = load.()
    put({{:row, id}, row, now + @ttl_ms})
    {:ok, row}
  rescue
    _ ->
      stale ||
        {:error,
         Error.new(:unavailable, "Ket cannot read this #{what} right now. Try again.", %{
           retry_after: 5
         })}
  end

  @doc "Drops row `id` from every node's cache (after the outermost commit)."
  @spec changed(String.t()) :: :ok
  def changed(id) do
    Repo.after_commit(fn ->
      forget(id)
      Phoenix.PubSub.broadcast(Ket.PubSub, @topic, {:changed, id})
    end)

    :ok
  end

  defp forget(id) do
    :ets.delete(@table, {:row, id})
  rescue
    ArgumentError -> :ok
  end

  @doc "Adds the counters collected so far to the app DB; what cannot be written stays for the next run."
  @spec flush() :: :ok
  def flush do
    count = List.to_tuple([{:count, :"$1"} | List.duplicate(:_, length(@counters))])

    for {kind, pattern} <- [
          error: {{:error, :"$1"}, :_, :_},
          delivered: {{:delivered, :"$1"}, :_},
          count: count
        ],
        [id] <- :ets.match(@table, pattern),
        do: flush_row(:ets.take(@table, {kind, id}))

    :ok
  end

  defp flush_row([]), do: :ok

  defp flush_row([row]) do
    write(row)
  rescue
    e ->
      Logger.warning("Cloudflare delivery counters not written: #{Exception.message(e)}")
      restore(row)
  end

  defp write({{:error, id}, message, at}),
    do: Repo.update_all(one(id), set: [last_error: message, last_error_at: at])

  # nodes flush in any order: the newest delivery wins
  defp write({{:delivered, id}, at}) do
    from(d in one(id), where: is_nil(d.last_delivery_at) or d.last_delivery_at < ^at)
    |> Repo.update_all(set: [last_delivery_at: at])
  end

  defp write(row) do
    [{:count, id} | counts] = Tuple.to_list(row)
    Repo.update_all(one(id), inc: Enum.zip(@counters, counts))
  end

  defp one("cfj_" <> _ = id), do: from(j in LogpushJob, where: j.id == ^id)
  defp one(id), do: from(d in Destination, where: d.id == ^id)

  defp restore({{:count, id}, _, _, _, _, _, _, _} = row) do
    [_ | counts] = Tuple.to_list(row)
    count(id, Map.new(Enum.zip(@counters, counts)))
  end

  # a newer row written meanwhile stays
  defp restore(row), do: :ets.insert_new(@table, row)

  @impl true
  def init(_) do
    Process.flag(:trap_exit, true)

    :ets.new(@table, [
      :named_table,
      :public,
      :set,
      read_concurrency: true,
      write_concurrency: true
    ])

    Phoenix.PubSub.subscribe(Ket.PubSub, @topic)
    {:ok, tick()}
  end

  @impl true
  def handle_info(:flush, _state) do
    flush()
    {:noreply, tick()}
  end

  def handle_info({:changed, id}, state) do
    forget(id)
    {:noreply, state}
  end

  def handle_info(_msg, state), do: {:noreply, state}

  @impl true
  def terminate(_reason, _state), do: flush()

  # config :ket, Ket.Cloudflare, flush_ms: :infinity (tests call flush/0)
  defp tick do
    case Application.get_env(:ket, Cloudflare, [])[:flush_ms] ||
           Cloudflare.setting(:cloudflare_flush_s) * 1000 do
      :infinity -> nil
      ms -> Process.send_after(self(), :flush, ms)
    end
  end
end
