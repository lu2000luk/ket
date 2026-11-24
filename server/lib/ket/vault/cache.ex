defmodule Ket.Vault.Cache do
  @moduledoc """
  Unwrapped data keys of the KMS backend (01 §13): `sha256(wrapped) => dek` for 10 min, at most 10,000 (least
  recently used dropped first), in this process's state only; also short-lived KMS access tokens
  (`token/2`). Not running: every unwrap calls the KMS.
  """
  use GenServer

  @ttl_ms 600_000
  @max 10_000
  @failed_ttl_ms 30_000

  def start_link(_), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  @doc "The cached data key of `wrapped`, or `:miss`."
  def fetch(wrapped), do: call({:fetch, key(wrapped)}, :miss)

  @doc "Caches `dek` for `wrapped`."
  def put(wrapped, dek), do: cast({:put, key(wrapped), dek, @ttl_ms})

  @doc "A cached token under `name`, else `fun.()` (`{:ok, token, ttl_ms}`) cached for its ttl (an error for 30 s)."
  def token(name, fun) do
    case call({:fetch, {:token, name}}, :miss) do
      {:ok, {:failed, error}} ->
        error

      {:ok, t} ->
        {:ok, t}

      :miss ->
        case fun.() do
          {:ok, t, ttl_ms} ->
            cast({:put, {:token, name}, t, ttl_ms})
            {:ok, t}

          # negative cache: a broken credential chain is not re-walked (10 s timeouts each) on every call
          error ->
            cast({:put, {:token, name}, {:failed, error}, @failed_ttl_ms})
            error
        end
    end
  end

  @doc "Empties the cache (tests, key removal)."
  def clear, do: call(:clear, :ok)

  defp key(wrapped), do: :crypto.hash(:sha256, wrapped)

  defp call(msg, default) do
    if GenServer.whereis(__MODULE__), do: GenServer.call(__MODULE__, msg), else: default
  catch
    :exit, _ -> default
  end

  defp cast(msg) do
    if pid = GenServer.whereis(__MODULE__), do: GenServer.cast(pid, msg)
    :ok
  end

  @impl true
  def init(_), do: {:ok, %{}}

  @impl true
  def handle_call({:fetch, k}, _from, st) do
    now = System.monotonic_time(:millisecond)

    case st do
      %{^k => {v, exp, _}} when exp > now -> {:reply, {:ok, v}, Map.put(st, k, {v, exp, now})}
      _ -> {:reply, :miss, Map.delete(st, k)}
    end
  end

  def handle_call(:clear, _from, _st), do: {:reply, :ok, %{}}

  @impl true
  def handle_cast({:put, k, v, ttl}, st) do
    now = System.monotonic_time(:millisecond)
    {:noreply, st |> Map.put(k, {v, now + ttl, now}) |> bound()}
  end

  # over the cap: drop the least recently used tenth
  defp bound(st) when map_size(st) <= @max, do: st

  defp bound(st) do
    drop = st |> Enum.sort_by(fn {_, {_, _, used}} -> used end) |> Enum.take(div(@max, 10))
    Map.drop(st, Enum.map(drop, &elem(&1, 0)))
  end

  # key material never shows up in crash reports or :sys.get_state dumps
  @impl true
  def format_status(status), do: Map.update(status, :state, nil, fn _ -> :redacted end)
end
