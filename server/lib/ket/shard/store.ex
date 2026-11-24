defmodule Ket.Shard.Store do
  @moduledoc """
  Where owners load and flush the persisted part of each key's state. `write/2` must apply an entry only if the stored
  version is still `expect` (0: no row) and report the keys it skipped; that check is what keeps a stale owner from
  overwriting a newer one. `Ket.Shard.Store.DB` is the app DB implementation. Both callbacks get the key, so a store
  may route by subject namespace to its own tables (e.g. per-key rows with expiry for UserKV, #28) and delegate
  the rest to `Ket.Shard.Store.DB`.
  """

  @type entry ::
          {Ket.Shard.key(), state :: map(), expect :: non_neg_integer(), new :: pos_integer()}

  @callback load(arg :: term(), Ket.Shard.key()) ::
              {:ok, {map(), non_neg_integer()}} | {:error, term()}
  @callback write(arg :: term(), [entry()]) ::
              {:ok, conflicts :: [Ket.Shard.key()]} | {:error, term()}
end

defmodule Ket.Shard.Store.DB do
  @moduledoc """
  `shard_state` rows: `(env_id, subject)` → `state` (`term_to_binary`), `version`. One transaction per flush batch.
  Subjects are stored as `<<0, binary>>` for binaries (user ids) and `<<1, term_to_binary(term, [:deterministic])>>`
  otherwise. Shortcut: the deterministic term encoding is stable within an OTP major; if an upgrade changes it,
  generic (non-binary) subjects start from empty state.
  """
  @behaviour Ket.Shard.Store

  import Ecto.Query, only: [from: 2]
  require Logger

  alias Ket.Repo

  defmodule Row do
    @moduledoc false
    use Ecto.Schema

    @primary_key false
    schema "shard_state" do
      field :env_id, Ket.ID.Type, prefix: "env", primary_key: true
      field :subject, :binary, primary_key: true
      field :state, :binary
      field :version, :integer
      field :updated_at, :utc_datetime_usec
    end

    @doc false
    # 06 §5.6.2 data classes (DSR coverage: app:user_kv)
    def __data_classes__, do: %{subject: [:identifier]}
  end

  @impl true
  def load(_, {env_id, subject} = key) do
    query =
      from r in Row,
        where: r.env_id == ^env_id and r.subject == ^encode(subject),
        select: {r.state, r.version}

    case Repo.one(query) do
      nil -> {:ok, {%{}, 0}}
      {bin, version} -> {:ok, {decode(bin, key), version}}
    end
  end

  # The DB is trusted (R-1), so no `:safe` (it would reject atoms a restart has not loaded yet). A row that does not
  # decode is treated as empty state, keeping its version so the next flush overwrites it, rather than wedging the key.
  # sobelow_skip ["Misc.BinToTerm"]
  defp decode(bin, key) do
    :erlang.binary_to_term(bin)
  rescue
    ArgumentError ->
      Logger.warning("ket shard: undecodable state row, starting empty: #{inspect(key)}")
      %{}
  end

  @impl true
  def write(_, entries) do
    now = DateTime.utc_now()

    Repo.transact_write(fn ->
      {:ok,
       for({key, state, expect, new} <- entries, not put(key, state, expect, new, now), do: key)}
    end)
  end

  defp put({env_id, subject}, state, 0, new, now) do
    row = %{
      env_id: env_id,
      subject: encode(subject),
      state: :erlang.term_to_binary(state),
      version: new,
      updated_at: now
    }

    {n, _} = Repo.insert_all(Row, [row], on_conflict: :nothing)
    n == 1
  end

  defp put({env_id, subject}, state, expect, new, now) do
    query =
      from r in Row,
        where: r.env_id == ^env_id and r.subject == ^encode(subject) and r.version == ^expect

    {n, _} =
      Repo.update_all(query,
        set: [state: :erlang.term_to_binary(state), version: new, updated_at: now]
      )

    n == 1
  end

  @doc """
  Deletes the rows of `keys` (retention). An owner still holding one of them meets a version conflict on its next
  flush and reloads from empty state.
  """
  @spec delete([Ket.Shard.key()]) :: :ok
  def delete(keys) do
    for {env_id, subject} <- keys,
        do:
          Repo.delete_all(
            from r in Row, where: r.env_id == ^env_id and r.subject == ^encode(subject)
          )

    :ok
  end

  @doc """
  Retention: at most `limit` rows of `env_id` not written since `before`, in stored-subject order after `cursor`
  (a stored subject from an earlier page, or `nil`), as `{key, stored_subject}`.
  """
  @spec stale(String.t(), DateTime.t(), binary() | nil, pos_integer()) :: [
          {Ket.Shard.key(), binary()}
        ]
  def stale(env_id, before, cursor, limit) do
    after_subject = cursor || <<>>

    Repo.all(
      from r in Row,
        where: r.env_id == ^env_id and r.updated_at < ^before and r.subject > ^after_subject,
        order_by: r.subject,
        limit: ^limit,
        select: r.subject
    )
    |> Enum.map(&{{env_id, decode_subject(&1)}, &1})
  end

  @doc """
  Deletes the rows of `env_id` with these stored subjects (from `stale/4`) still not written since `before`; an
  owner holding one meets a version conflict on its next flush. Returns the count.
  """
  @spec delete_stale(String.t(), [binary()], DateTime.t()) :: non_neg_integer()
  def delete_stale(_env_id, [], _before), do: 0

  def delete_stale(env_id, subjects, before) do
    {n, _} =
      Repo.delete_all(
        from r in Row,
          where: r.env_id == ^env_id and r.subject in ^subjects and r.updated_at < ^before
      )

    n
  end

  defp encode(subject) when is_binary(subject), do: <<0, subject::binary>>
  defp encode(subject), do: <<1, :erlang.term_to_binary(subject, [:deterministic])::binary>>

  defp decode_subject(<<0, subject::binary>>), do: subject
  # the DB is trusted (R-1), as in decode/2
  # sobelow_skip ["Misc.BinToTerm"]
  # an undecodable subject (an encoding change) is kept by retention instead of aborting the purge
  defp decode_subject(<<1, bin::binary>>) do
    :erlang.binary_to_term(bin)
  rescue
    ArgumentError -> :undecodable
  end
end
