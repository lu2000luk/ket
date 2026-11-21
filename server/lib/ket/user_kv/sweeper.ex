defmodule Ket.UserKV.Sweeper do
  @moduledoc """
  Expiry sweep of the User Store (02 §9.5, every 5 min by default; `config :ket, Ket.UserKV, sweep_ms: ms`). Finds
  users with expired rows in keyset-paginated batches and has each owner drop them (`Ket.UserKV.State.expire/2`), so
  the delete is serialized with the user's writes and reaches the rows and the change log through the normal flush.
  Runs on every `state` node; a user another node owns is routed to its owner, and a repeat is a no-op.
  """
  use GenServer

  import Ecto.Query, only: [from: 2]
  require Logger

  alias Ket.Repo
  alias Ket.UserKV.Store.Row

  @interval_ms 300_000
  @batch 200

  def start_link(opts \\ []), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @doc "One full pass; returns the number of users visited. `now` is epoch ms."
  @spec sweep(integer()) :: non_neg_integer()
  def sweep(now \\ System.system_time(:millisecond)),
    do: sweep(DateTime.from_unix!(now, :millisecond), nil, now, 0)

  defp sweep(cutoff, cursor, now, count) do
    case page(cutoff, cursor) do
      [] ->
        count

      users ->
        for {env_id, user_id} <- users do
          Ket.Shard.run({env_id, {:kv, user_id}}, {Ket.UserKV.State, :expire, [now]}, safe: true)
        end

        sweep(cutoff, List.last(users), now, count + length(users))
    end
  end

  defp page(cutoff, cursor) do
    base =
      from r in Row,
        where: r.expires_at <= ^cutoff,
        distinct: true,
        order_by: [r.env_id, r.user_id],
        limit: @batch,
        select: {r.env_id, r.user_id}

    case cursor do
      nil ->
        Repo.all(base)

      {e, u} ->
        Repo.all(from r in base, where: r.env_id > ^e or (r.env_id == ^e and r.user_id > ^u))
    end
  end

  @impl true
  def init(_opts) do
    schedule()
    {:ok, nil}
  end

  @impl true
  def handle_info(:sweep, state) do
    try do
      sweep()
    rescue
      e -> Logger.warning("ket user_kv: expiry sweep failed: #{Exception.message(e)}")
    end

    schedule()
    {:noreply, state}
  end

  defp schedule do
    ms = Application.get_env(:ket, Ket.UserKV, [])[:sweep_ms] || @interval_ms
    Process.send_after(self(), :sweep, ms)
  end
end
