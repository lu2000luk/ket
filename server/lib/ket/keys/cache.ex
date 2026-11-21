defmodule Ket.Keys.Cache do
  @moduledoc """
  Owns the per-node key tables and applies the `keys:all` broadcasts (`Ket.Keys`).

  `:ket_keys_by_hash` rows: `{hash, actor, key_id, org_id, project_id, env_id, expires_at_us}`.
  `:ket_keys_used` collects `{key_id, last_used_us}`, flushed to `api_keys.last_used_at` every 60 s.
  """
  use GenServer
  import Ecto.Query, only: [from: 2]
  require Logger

  @by_hash :ket_keys_by_hash
  @used :ket_keys_used
  @topic "keys:all"
  @flush_ms 60_000

  def topic, do: @topic

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @doc "Builds a table row from a `Ket.Keys.Key` (the one place `scopes: [\"all\"]` becomes `:all`)."
  def row(key, project_id) do
    actor = %Ket.Actor{
      kind: actor_kind(key.kind),
      id: if(key.kind == :pat, do: key.member_id, else: key.id),
      org_id: key.org_id,
      on_behalf_of: if(key.kind in [:mcp, :agt], do: key.member_id),
      scopes: if(key.scopes == ["all"], do: :all, else: key.scopes),
      env_ids: if(key.env_id, do: [key.env_id], else: :all),
      key_kind: key.kind
    }

    expires = key.expires_at && DateTime.to_unix(key.expires_at, :microsecond)
    {key.token_hash, actor, key.id, key.org_id, project_id, key.env_id, expires}
  end

  defp actor_kind(kind) when kind in [:pk, :sk, :vk], do: :api_key
  defp actor_kind(:pat), do: :member
  defp actor_kind(:sat), do: :service_account
  defp actor_kind(:mcp), do: :mcp
  defp actor_kind(:agt), do: :agent

  def fetch(hash) do
    case :ets.lookup(@by_hash, hash) do
      [{stored, actor, key_id, _, _, _, expires}] ->
        if :crypto.hash_equals(stored, hash), do: {:ok, actor, key_id, expires}, else: :error

      [] ->
        :error
    end
  end

  def touch(key_id), do: :ets.insert(@used, {key_id, System.os_time(:microsecond)})
  def put(row), do: :ets.insert(@by_hash, row)
  def delete(hash), do: :ets.delete(@by_hash, hash)

  def evict(scope, id) do
    pos = %{org: 4, project: 5, env: 6}[scope]
    :ets.select_delete(@by_hash, [{:erlang.make_tuple(7, :_, [{pos, id}]), [], [true]}])
  end

  @doc "Writes the collected `last_used_at` values; returns the number of keys."
  def flush, do: GenServer.call(__MODULE__, :flush)

  @impl true
  def init(opts) do
    for {t, kind} <- [{@by_hash, :set}, {@used, :set}] do
      :ets.new(t, [kind, :named_table, :public, read_concurrency: true, write_concurrency: true])
    end

    :ok = Phoenix.PubSub.subscribe(Ket.PubSub, @topic)
    Process.send_after(self(), :flush, @flush_ms)
    if opts[:load], do: send(self(), :load)
    {:ok, %{}}
  end

  @impl true
  def handle_info(:load, state) do
    # a node that cannot reach the DB retries rather than authenticating nothing
    try do
      Ket.Keys.load() |> Enum.each(&put/1)
    rescue
      e ->
        Logger.error("key snapshot load failed: #{Exception.message(e)}")
        Process.send_after(self(), :load, 1_000)
    end

    {:noreply, state}
  end

  def handle_info(:flush, state) do
    do_flush()
    Process.send_after(self(), :flush, @flush_ms)
    {:noreply, state}
  end

  def handle_info({:put, row}, state), do: also(state, put(row))
  def handle_info({:revoke, hash}, state), do: also(state, delete(hash))
  def handle_info({:evict, scope, id}, state), do: also(state, evict(scope, id))
  def handle_info(_, state), do: {:noreply, state}

  defp also(state, _applied), do: {:noreply, state}

  @impl true
  def handle_call(:flush, _from, state), do: {:reply, do_flush(), state}

  defp do_flush do
    for {id, _} <- :ets.tab2list(@used), [{_, us}] = :ets.take(@used, id) do
      Ket.Repo.update_all(from_key(id),
        set: [last_used_at: DateTime.from_unix!(us, :microsecond)]
      )
    end
    |> length()
  rescue
    e ->
      Logger.error("key last_used flush failed: #{Exception.message(e)}")
      0
  end

  defp from_key(id), do: from(k in Ket.Keys.Key, where: k.id == ^id)
end
