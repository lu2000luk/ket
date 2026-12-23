defmodule Ket.Compliance.Tombstones do
  @moduledoc """
  The erased subjects of an environment, for the Ket instances that synced its data (21 §9.2): every erase request
  leaves one `dsr_tombstones` row per distinct id, `sha256(salt ‖ ":" ‖ id)`. The salt is one per environment,
  derived from the instance secret and handed out with the log (`peering.dsr_log`), so a peer finds the subjects it
  has without learning who the others are. Rows go after `KET_PEERING_DSR_LOG_DAYS`: a peer that did not sync for
  longer has to be synced afresh.
  """
  import Ecto.Query, only: [from: 2]

  alias Ket.Compliance.Subject
  alias Ket.{Config, Repo}

  @chunk 500

  defmodule Entry do
    @moduledoc false
    use Ecto.Schema

    @primary_key false
    schema "dsr_tombstones" do
      field :env_id, Ket.ID.Type, prefix: "env", primary_key: true
      field :subject_hash, :string, primary_key: true
      field :erased_ms, :integer
      field :origin, :string
    end

    @doc false
    def __dsr_exempt__,
      do: "salted hashes only: the record that an id was erased, read by peers that hold copies"

    @doc false
    def __data_classes__, do: %{subject_hash: [:identifier]}
  end

  @doc "The salt of `env_id`'s hashes, hex."
  @spec salt(String.t()) :: String.t()
  def salt(env_id) do
    base = Application.get_env(:ket, :boot, [])[:secret_key_base] || "ket-dev-dsr-pepper"
    {:ok, env} = Ket.ID.decode(env_id, "env")

    :hmac
    |> :crypto.mac(:sha256, base, ["ket:peer:dsr:v1", env])
    |> Base.encode16(case: :lower)
  end

  @doc "The hash of distinct id `id` under `salt`, hex."
  @spec hash(String.t(), String.t()) :: String.t()
  def hash(salt, id), do: :sha256 |> :crypto.hash([salt, ":", id]) |> Base.encode16(case: :lower)

  @doc "Writes the tombstones of `set`; `reference` is the request's."
  @spec put(Subject.t(), String.t() | nil) :: :ok
  def put(%Subject{env_id: env_id} = set, reference) do
    salt = salt(env_id)
    origin = if is_binary(reference) and String.starts_with?(reference, "peer:"), do: reference
    now = System.os_time(:millisecond)

    (set.app_user_ids ++ set.anonymous_ids)
    |> Enum.uniq()
    |> Enum.map(&%{env_id: env_id, subject_hash: hash(salt, &1), erased_ms: now, origin: origin})
    |> Enum.chunk_every(@chunk)
    |> Enum.each(
      &Repo.insert_all(Entry, &1,
        on_conflict: {:replace, [:erased_ms, :origin]},
        conflict_target: [:env_id, :subject_hash]
      )
    )
  end

  @doc """
  One page of `env_id`'s tombstones after `{ms, hash}` in order of time; `:except` leaves out those of one `origin`.
  """
  @spec list(String.t(), {integer(), String.t()}, pos_integer(), keyword()) :: [struct()]
  def list(env_id, {ms, hash}, limit, opts \\ []) do
    q =
      from t in Entry,
        where: t.env_id == ^env_id,
        where: t.erased_ms > ^ms or (t.erased_ms == ^ms and t.subject_hash > ^hash),
        order_by: [t.erased_ms, t.subject_hash],
        limit: ^limit

    q =
      if o = opts[:except],
        do: from(t in q, where: is_nil(t.origin) or t.origin != ^o),
        else: q

    Repo.all(q)
  end

  @doc "Deletes tombstones past `KET_PEERING_DSR_LOG_DAYS` (`PurgeAppData`). Returns how many."
  @spec prune(DateTime.t()) :: non_neg_integer()
  def prune(now \\ DateTime.utc_now()) do
    key = :peering_dsr_log_days
    days = Keyword.get(Application.get_env(:ket, :boot, []), key, Config.default(key))
    before = DateTime.to_unix(now, :millisecond) - days * 86_400_000
    {n, _} = Repo.delete_all(from(t in Entry, where: t.erased_ms < ^before))
    n
  end
end
