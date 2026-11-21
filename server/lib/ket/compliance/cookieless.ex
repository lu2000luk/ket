defmodule Ket.Compliance.Cookieless do
  @moduledoc """
  Cookieless daily ids (06 §5.3.4): `"ck_" <> base32(HMAC-SHA256(salt[env][utc_day], ip|ua|host))[0..20]`.

  The salt is 32 random bytes per env per UTC day in `cookieless_salts`, created insert-if-absent by the first node
  that needs it (so every node derives the same id) and cached per node in ETS. Salts older than yesterday are
  deleted from the app DB by the `Ket.Compliance.Jobs.RotateSalts` cron job (every 15 min) and from each edge node's
  cache by the `Ket.Ingest.Tables` sweep, traffic or not, so an id cannot be recomputed after 48 h, even by the
  operator (app DB backups and replicas keep a salt as long as they are kept: the compliance kit must say so).
  A failed salt read is cached for 2 s, so an app DB outage costs one attempt per env and node, not one per event.
  """
  import Ecto.Query, only: [from: 2]
  require Logger

  alias Ket.Repo

  defmodule Salt do
    @moduledoc false
    use Ecto.Schema

    @primary_key false
    schema "cookieless_salts" do
      field :env_id, Ket.ID.Type, prefix: "env", primary_key: true
      field :day, :string, primary_key: true
      field :salt, :binary
      timestamps(type: :utc_datetime_usec, updated_at: false)
    end
  end

  @table :ket_cookieless_salts
  # an unreachable app DB is retried at most this often per env and node, not once per event
  @fail_ms 2_000

  @doc false
  def create,
    do: :ets.new(@table, [:set, :public, :named_table, read_concurrency: true])

  @doc "The env's cookieless id of a visitor today (UTC); `:error` when the salt cannot be read or created."
  @spec anonymous_id(String.t(), String.t(), String.t(), String.t(), Date.t()) ::
          {:ok, String.t()} | :error
  def anonymous_id(env_id, ip, user_agent, host, day \\ Date.utc_today()) do
    with {:ok, salt} <- salt(env_id, day) do
      mac = :crypto.mac(:hmac, :sha256, salt, [ip, "|", user_agent, "|", host])
      {:ok, "ck_" <> binary_part(Base.encode32(mac, case: :lower, padding: false), 0, 20)}
    end
  end

  @doc """
  Deletes the salts older than yesterday (UTC) from the app DB and this node's cache
  (`Ket.Compliance.Jobs.RotateSalts`).
  """
  @spec prune(Date.t()) :: :ok
  def prune(today \\ Date.utc_today()) do
    oldest = oldest(today)
    Repo.delete_all(from s in Salt, where: s.day < ^oldest)
    prune_cache(oldest)
    :ok
  end

  @doc "Drops this node's cached salts older than yesterday (UTC); the edge sweep calls it, traffic or not."
  @spec sweep(Date.t()) :: :ok
  def sweep(today \\ Date.utc_today()) do
    prune_cache(oldest(today))
    :ok
  end

  defp oldest(today), do: Date.to_iso8601(Date.add(today, -1))

  defp salt(env_id, day) do
    key = {env_id, Date.to_iso8601(day)}

    case cached(key) do
      nil -> fetch(key)
      :error -> :error
      salt -> {:ok, salt}
    end
  end

  defp cached(key) do
    case :ets.lookup(@table, key) do
      [{_, {:error, until}}] -> if until > System.monotonic_time(:millisecond), do: :error
      [{_, salt}] -> salt
      [] -> nil
    end
  rescue
    ArgumentError -> nil
  end

  defp fetch({env_id, day} = key) do
    now = DateTime.utc_now()

    Repo.insert_all(
      Salt,
      [%{env_id: env_id, day: day, salt: :crypto.strong_rand_bytes(32), inserted_at: now}],
      on_conflict: :nothing,
      conflict_target: [:env_id, :day]
    )

    salt = Repo.one!(from s in Salt, where: s.env_id == ^env_id and s.day == ^day, select: s.salt)
    cache(key, salt)
    {:ok, salt}
  rescue
    e ->
      Logger.warning("cookieless salt of #{env_id} unavailable: #{Exception.message(e)}")
      cache(key, {:error, System.monotonic_time(:millisecond) + @fail_ms})
      :error
  end

  defp cache(key, value) do
    :ets.insert(@table, {key, value})
  rescue
    ArgumentError -> true
  end

  defp prune_cache(oldest) do
    :ets.select_delete(@table, [{{{:_, :"$1"}, :_}, [{:<, :"$1", oldest}], [true]}])
  rescue
    ArgumentError -> 0
  end
end
