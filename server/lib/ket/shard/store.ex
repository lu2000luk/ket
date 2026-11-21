defmodule Ket.Shard.Store do
  @moduledoc """
  Where owners load and flush the persisted part of each key's state. `write/2` must apply an entry only if the stored
  version is still `expect` (0: no row) and report the keys it skipped; that check is what keeps a stale owner from
  overwriting a newer one. `Ket.Shard.Store.DB` is the app DB implementation.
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
  end

  @impl true
  def load(_, {env_id, subject}) do
    query =
      from r in Row,
        where: r.env_id == ^env_id and r.subject == ^encode(subject),
        select: {r.state, r.version}

    case Repo.one(query) do
      nil -> {:ok, {%{}, 0}}
      {bin, version} -> {:ok, {:erlang.binary_to_term(bin, [:safe]), version}}
    end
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

  defp encode(subject) when is_binary(subject), do: <<0, subject::binary>>
  defp encode(subject), do: <<1, :erlang.term_to_binary(subject, [:deterministic])::binary>>
end
