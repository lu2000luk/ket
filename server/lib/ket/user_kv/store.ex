defmodule Ket.UserKV.Store do
  @moduledoc """
  `Ket.Shard.Store` for the User Store (02 §9.5): a key `{env_id, {:kv, user_id}}` is persisted as one `user_kv_entries`
  row per KV key plus the small `shard_state` row of its non-KV part (idem replies, last version), written in one
  transaction under the shard's version check. Every other key goes to `Ket.Shard.Store.DB`.

  A flush reads the user's `(key, version)` pairs and writes the differences (changed and deleted keys); shortcut: one
  extra narrow SELECT per flushing user instead of dirty-key tracking, fine up to the 1,000 keys limit. After the commit
  the changes of non-reserved keys go to ClickHouse `user_kv_changes` (best effort: a failed insert is logged and not
  retried; the table is a change log). The analytics connection is `config :ket, Ket.UserKV, ch: pool` (default
  `:write` when the analytics pools run).
  """
  @behaviour Ket.Shard.Store

  import Ecto.Query, only: [from: 2]
  require Logger

  alias Ket.Repo
  alias Ket.Shard.Store.DB

  defmodule Row do
    @moduledoc false
    use Ecto.Schema

    @primary_key false
    schema "user_kv_entries" do
      field :env_id, Ket.ID.Type, prefix: "env", primary_key: true
      field :user_id, Ket.ID.Type, prefix: "usr", primary_key: true
      field :key, :string, primary_key: true
      field :value, :string
      field :version, :integer
      field :expires_at, :utc_datetime_usec
      field :updated_by, :string
      timestamps(type: :utc_datetime_usec)
    end

    @doc false
    # 06 §5.6.2 data classes (DSR coverage: app:user_kv)
    def __data_classes__, do: %{user_id: [:identifier]}
  end

  @columns ~w(value version expires_at updated_by updated_at)a

  @impl true
  def load(arg, {env_id, {:kv, user_id}} = key) do
    with {:ok, {state, version}} <- DB.load(arg, key) do
      rows = Repo.all(from r in Row, where: r.env_id == ^env_id and r.user_id == ^user_id)
      {:ok, {Map.put(state, :kv, Map.new(rows, &{&1.key, entry(&1)})), version}}
    end
  end

  def load(arg, key), do: DB.load(arg, key)

  defp entry(r) do
    exp = r.expires_at && DateTime.to_unix(r.expires_at, :millisecond)
    {Jason.decode!(r.value), r.version, exp, byte_size(r.value), r.updated_by}
  end

  @impl true
  def write(arg, entries) do
    {kv, rest} = Enum.split_with(entries, &match?({{_, {:kv, _}}, _, _, _}, &1))

    with {:ok, {conflicts, changes}} <- Repo.transact_write(fn -> write_all(arg, rest, kv) end) do
      changes_to_ch(changes)
      {:ok, conflicts}
    end
  end

  defp write_all(arg, rest, kv) do
    with {:ok, c1} <- write_rest(arg, rest) do
      {:ok, Enum.reduce(kv, {c1, []}, &write_kv(arg, &1, &2))}
    end
  end

  defp write_rest(_arg, []), do: {:ok, []}
  defp write_rest(arg, rest), do: DB.write(arg, rest)

  defp write_kv(arg, {{env_id, {:kv, user_id}} = key, state, expect, new}, {conflicts, changes}) do
    case DB.write(arg, [{key, Map.delete(state, :kv), expect, new}]) do
      {:ok, []} -> {conflicts, sync(env_id, user_id, state) ++ changes}
      {:ok, [_]} -> {[key | conflicts], changes}
    end
  end

  # the change-log rows (reserved `$` keys are not exported, 02 §9.5) of what `sync_rows/3` wrote
  defp sync(env_id, user_id, state) do
    kv = Map.get(state, :kv, %{})
    now = DateTime.utc_now()
    {changed, gone} = diff(env_id, user_id, kv)
    sync_rows(env_id, user_id, changed, gone, now)

    for({k, {value, ver, _, _, actor}} <- changed, not reserved?(k)) do
      {env_id, now, user_id, k, Jason.encode!(value), ver, actor}
    end ++
      for k <- gone, not reserved?(k) do
        {env_id, now, user_id, k, "null", Map.get(state, :kvv, 0), ""}
      end
  end

  defp diff(env_id, user_id, kv) do
    have =
      Repo.all(
        from r in Row,
          where: r.env_id == ^env_id and r.user_id == ^user_id,
          select: {r.key, r.version}
      )
      |> Map.new()

    changed = for {k, {_, ver, _, _, _} = e} <- kv, Map.get(have, k) != ver, do: {k, e}
    {changed, for({k, _} <- have, not is_map_key(kv, k), do: k)}
  end

  defp sync_rows(env_id, user_id, changed, gone, now) do
    rows =
      for {k, {value, ver, exp, _, actor}} <- changed do
        %{
          env_id: env_id,
          user_id: user_id,
          key: k,
          value: Jason.encode!(value),
          version: ver,
          expires_at: exp && DateTime.from_unix!(exp * 1000, :microsecond),
          updated_by: actor,
          inserted_at: now,
          updated_at: now
        }
      end

    for chunk <- Enum.chunk_every(rows, 500) do
      Repo.insert_all(Row, chunk,
        on_conflict: {:replace, @columns},
        conflict_target: [:env_id, :user_id, :key]
      )
    end

    if gone != [] do
      Repo.delete_all(
        from r in Row, where: r.env_id == ^env_id and r.user_id == ^user_id and r.key in ^gone
      )
    end
  end

  defp reserved?("$" <> _), do: true
  defp reserved?(_), do: false

  defp changes_to_ch([]), do: :ok

  defp changes_to_ch(changes) do
    case ch_pool() do
      nil -> :ok
      pool -> insert_changes(pool, changes)
    end
  end

  defp ch_pool do
    case Application.get_env(:ket, Ket.UserKV, [])[:ch] do
      nil -> if Ket.Analytics.running?(), do: :write
      pool -> pool
    end
  end

  @types ["UUID", "DateTime64(3, 'UTC')", "UUID", "String", "String", "UInt64", "String"]

  defp insert_changes(pool, changes) do
    rows =
      for {env, ts, user, key, value, ver, actor} <- changes,
          do: [uuid(env), ts, uuid(user), key, value, ver, actor]

    cols = ~w(env_id ts user_id key value version actor)

    case Ket.Analytics.insert("user_kv_changes", rows, conn: pool, columns: cols, types: @types) do
      :ok ->
        :ok

      {:error, e} when is_exception(e) ->
        Logger.warning("ket user_kv: change log insert failed: #{Exception.message(e)}")

      {:error, _} ->
        Logger.warning("ket user_kv: change log insert failed: analytics pool unavailable")
    end
  rescue
    e -> Logger.warning("ket user_kv: change log insert failed: #{Exception.message(e)}")
  end

  defp uuid(id) do
    {:ok, {_, bin}} = Ket.ID.decode(id)
    bin
  end
end
