defmodule Ket.Compliance.Cookieless do
  @moduledoc """
  Cookieless daily ids (06 §5.3.4): `"ck_" <> base32(HMAC-SHA256(salt[env][utc_day], ip|ua|host))[0..20]`.

  The salt is 32 random bytes per env per UTC day in `cookieless_salts`, created insert-if-absent by the first node
  that needs it (so every node derives the same id) and cached per node in ETS. Salts older than yesterday are
  deleted, so an id cannot be recomputed after 48 h, even by the operator.

  shortcut: old salts are deleted when any node fetches a new day's salt (the first cookieless event of an env per
  day), not by the `Ket.Compliance.Jobs.RotateSalts` cron job; an install with no cookieless traffic at all keeps its
  last salts until it gets some. Move the prune to the job once Oban cron runs.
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

  defp salt(env_id, day) do
    key = {env_id, Date.to_iso8601(day)}

    case cached(key) do
      nil -> fetch(key, Date.to_iso8601(Date.add(day, -1)))
      salt -> {:ok, salt}
    end
  end

  defp cached(key) do
    case :ets.lookup(@table, key) do
      [{_, salt}] -> salt
      [] -> nil
    end
  rescue
    ArgumentError -> nil
  end

  defp fetch({env_id, day} = key, oldest) do
    now = DateTime.utc_now()

    Repo.insert_all(
      Salt,
      [%{env_id: env_id, day: day, salt: :crypto.strong_rand_bytes(32), inserted_at: now}],
      on_conflict: :nothing,
      conflict_target: [:env_id, :day]
    )

    salt = Repo.one!(from s in Salt, where: s.env_id == ^env_id and s.day == ^day, select: s.salt)
    Repo.delete_all(from s in Salt, where: s.day < ^oldest)
    prune_cache(oldest)

    try do
      :ets.insert(@table, {key, salt})
    rescue
      ArgumentError -> :ok
    end

    {:ok, salt}
  rescue
    e ->
      Logger.warning("cookieless salt of #{env_id} unavailable: #{Exception.message(e)}")
      :error
  end

  defp prune_cache(oldest) do
    :ets.select_delete(@table, [{{{:_, :"$1"}, :_}, [{:<, :"$1", oldest}], [true]}])
  rescue
    ArgumentError -> 0
  end
end
