defmodule Ket.Storage.DataKeys do
  @moduledoc """
  Per-environment object data keys (06 §5.8, `env_data_keys`): AES-256 keys that `Ket.Storage.Encrypted` seals
  objects with, stored wrapped by `Ket.Vault` (keyring KEK or KMS; AAD `"ket-env-data-key:" <> kid`, so a wrapped
  key copied to another row does not unwrap). Kids are `<env_id>:<n>`; one is `active` (new objects), older ones
  are `retired` (still unwrap until their objects expire), and crypto-shredding sets every key of an environment
  to `destroyed` with its wrapped bytes overwritten, so its objects (backups included) stay unreadable for good.

  shortcut: unwrapped keys are not cached, every sealed read is one indexed row read plus a vault unwrap (the KMS
  backend caches its own unwraps); add a bounded cache if object reads become hot.
  """
  use Ecto.Schema

  import Ecto.Query

  alias Ket.Repo

  @primary_key false
  @derive {Inspect, except: [:wrapped_key]}
  schema "env_data_keys" do
    field :env_id, Ket.ID.Type, prefix: "env", primary_key: true
    field :kid, :string, primary_key: true
    field :n, :integer
    field :wrapped_key, :binary, redact: true
    field :wrap_kid, :string
    field :state, Ecto.Enum, values: [:active, :retired, :destroyed]
    timestamps(type: :utc_datetime_usec)
  end

  @type t :: %__MODULE__{}

  @doc "The active key of `env_id` (`{:ok, kid, key}`), created on first use; `{:error, :destroyed}` once shredded."
  @spec active(String.t()) :: {:ok, String.t(), binary()} | {:error, atom()}
  def active(env_id) do
    case current(env_id) do
      %__MODULE__{} = k ->
        with {:ok, key} <- unwrap(k), do: {:ok, k.kid, key}

      nil ->
        if shredded?(env_id), do: {:error, :destroyed}, else: create(env_id)
    end
  end

  defp current(env_id) do
    Repo.one(
      from k in __MODULE__,
        where: k.env_id == ^env_id and k.state == :active,
        order_by: [desc: k.n],
        limit: 1
    )
  end

  defp shredded?(env_id),
    do: Repo.exists?(from k in __MODULE__, where: k.env_id == ^env_id and k.state == :destroyed)

  # two nodes creating the first key at once: one insert wins, both read it back
  defp create(env_id) do
    with {:ok, row, key} <- new_row(env_id, 1),
         {:ok, _} <- Repo.insert(row, on_conflict: :nothing) do
      winner(current(env_id), row.kid, key)
    else
      {:error, %Ecto.Changeset{}} -> {:error, :unavailable}
      error -> error
    end
  end

  defp winner(%{kid: kid}, kid, key), do: {:ok, kid, key}

  defp winner(%__MODULE__{} = k, _kid, _key),
    do: with({:ok, key} <- unwrap(k), do: {:ok, k.kid, key})

  defp winner(nil, _kid, _key), do: {:error, :unavailable}

  defp new_row(env_id, n) do
    key = :crypto.strong_rand_bytes(32)
    kid = "#{env_id}:#{n}"

    case Ket.Vault.encrypt(key, aad(kid)) do
      {:ok, wrapped, wrap_kid} ->
        {:ok,
         %__MODULE__{
           env_id: env_id,
           kid: kid,
           n: n,
           wrapped_key: wrapped,
           wrap_kid: wrap_kid,
           state: :active
         }, key}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp aad(kid), do: "ket-env-data-key:" <> kid

  @doc "The key of `kid` for reading an object of `env_id`: `{:error, :destroyed | :unknown_kid | …}` otherwise."
  @spec fetch(String.t(), String.t()) :: {:ok, binary()} | {:error, atom()}
  def fetch(env_id, kid) do
    if String.starts_with?(kid, env_id <> ":") do
      case Repo.one(from k in __MODULE__, where: k.env_id == ^env_id and k.kid == ^kid) do
        nil -> {:error, :unknown_kid}
        %{state: :destroyed} -> {:error, :destroyed}
        k -> unwrap(k)
      end
    else
      {:error, :unknown_kid}
    end
  end

  defp unwrap(k) do
    case Ket.Vault.decrypt(k.wrapped_key, aad(k.kid)) do
      {:ok, <<_::binary-32>> = key} -> {:ok, key}
      {:ok, _} -> {:error, :invalid}
      {:error, reason} -> {:error, reason}
    end
  end

  @doc """
  Rotates `env_id`'s data key: the active key becomes `retired` (its objects stay readable) and a new `<env>:<n+1>`
  becomes active. Returns the new kid.
  """
  @spec rotate(String.t()) :: {:ok, String.t()} | {:error, atom()}
  def rotate(env_id) do
    Repo.transact_write(fn ->
      n = Repo.one(from k in __MODULE__, where: k.env_id == ^env_id, select: max(k.n)) || 0

      if shredded?(env_id), do: {:error, :destroyed}, else: retire_and_add(env_id, n + 1)
    end)
  end

  defp retire_and_add(env_id, n) do
    Repo.update_all(
      from(k in __MODULE__, where: k.env_id == ^env_id and k.state == :active),
      set: [state: :retired, updated_at: DateTime.utc_now()]
    )

    with {:ok, row, _key} <- new_row(env_id, n),
         {:ok, row} <- insert(row),
         do: {:ok, row.kid}
  end

  # a concurrent rotate took the same n: :conflict (rolls the transaction back) instead of a constraint raise
  defp insert(row) do
    now = DateTime.utc_now()

    fields =
      row |> Map.take(__schema__(:fields)) |> Map.merge(%{inserted_at: now, updated_at: now})

    case Repo.insert_all(__MODULE__, [fields], on_conflict: :nothing) do
      {1, _} -> {:ok, row}
      _ -> {:error, :conflict}
    end
  end

  @doc """
  Crypto-shreds every data key of `env_ids`: state `destroyed`, wrapped bytes overwritten. Objects sealed with them
  can never be read again. Returns how many keys it destroyed.
  """
  @spec shred([String.t()]) :: non_neg_integer()
  def shred([]), do: 0

  def shred(env_ids) do
    {n, _} =
      Repo.update_all(
        from(k in __MODULE__, where: k.env_id in ^env_ids and k.state != :destroyed),
        set: [state: :destroyed, wrapped_key: <<0>>, updated_at: DateTime.utc_now()]
      )

    # an environment that never sealed anything still gets a tombstone, so no key is created for it later
    have =
      Repo.all(
        from k in __MODULE__, where: k.env_id in ^env_ids, distinct: true, select: k.env_id
      )

    now = DateTime.utc_now()

    for env <- env_ids -- have do
      Repo.insert(
        %__MODULE__{
          env_id: env,
          kid: env <> ":0",
          n: 0,
          wrapped_key: <<0>>,
          wrap_kid: "none",
          state: :destroyed,
          inserted_at: now,
          updated_at: now
        },
        on_conflict: :nothing
      )
    end

    n
  end

  @doc "The keys of `env_id`, newest first (never key bytes)."
  @spec list(String.t()) :: [t()]
  def list(env_id),
    do: Repo.all(from k in __MODULE__, where: k.env_id == ^env_id, order_by: [desc: k.n])

  @doc """
  Re-wraps up to `limit` live keys whose wrapping kid is not the vault's active one (keyring rotation, keyring to
  KMS); the key bytes, and so every object, stay the same. Returns `%{rewrapped, failed, remaining}`.
  """
  @spec rewrap(pos_integer()) :: map()
  def rewrap(limit) do
    stale =
      for k <-
            Repo.all(
              from k in __MODULE__,
                where: k.state != :destroyed,
                order_by: [asc: k.env_id, asc: k.n]
            ),
          not Ket.Vault.current?(k.wrap_kid),
          do: k

    {done, failed} =
      stale
      |> Enum.take(limit)
      |> Enum.reduce({0, 0}, fn k, {ok, bad} ->
        case rewrap_one(k) do
          :ok -> {ok + 1, bad}
          :error -> {ok, bad + 1}
        end
      end)

    %{rewrapped: done, failed: failed, remaining: length(stale) - done}
  end

  defp rewrap_one(k) do
    with {:ok, wrapped, wrap_kid} <- Ket.Vault.rewrap(k.wrapped_key),
         {1, _} <-
           Repo.update_all(
             from(r in __MODULE__,
               where: r.env_id == ^k.env_id and r.kid == ^k.kid and r.wrap_kid == ^k.wrap_kid
             ),
             set: [wrapped_key: wrapped, wrap_kid: wrap_kid, updated_at: DateTime.utc_now()]
           ) do
      :ok
    else
      _ -> :error
    end
  end
end
