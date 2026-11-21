defmodule Ket.Insights.SQL.History do
  @moduledoc """
  SQL editor query history per caller (`sql_query_history`, added to 02 §10.7): the text, dialect, status, error
  code, duration and row count of every `sql.query` / `sql.download` run, never a result. Kept: the latest
  #{500} per environment and caller (member, service account, key).
  """
  use Ket.ID.Schema, prefix: "sqh"

  import Ecto.Query, only: [from: 2]

  alias Ket.Repo

  @keep 500

  @type t :: %__MODULE__{}

  schema "sql_query_history" do
    field :env_id, Ket.ID.Type, prefix: "env"
    field :actor_kind, :string
    field :actor_id, :string
    field :query, :string
    field :dialect, :string
    field :status, Ecto.Enum, values: [:ok, :error]
    field :error_code, :string
    field :duration_ms, :integer
    field :rows, :integer
    timestamps(updated_at: false)
  end

  @doc "Appends one run and drops the caller's runs past the latest #{@keep}."
  @spec record(map) :: :ok
  def record(attrs) do
    Repo.insert!(struct(__MODULE__, attrs))

    cutoff =
      Repo.one(
        from h in __MODULE__,
          where: h.env_id == ^attrs.env_id and h.actor_id == ^attrs.actor_id,
          order_by: [desc: h.inserted_at, desc: h.id],
          offset: @keep,
          limit: 1,
          select: h.inserted_at
      )

    if cutoff,
      do:
        Repo.delete_all(
          from h in __MODULE__,
            where:
              h.env_id == ^attrs.env_id and h.actor_id == ^attrs.actor_id and
                h.inserted_at <= ^cutoff
        )

    :ok
  end

  @doc "The caller's runs in the env, newest first; `before` is the `sqh_` id of the last one of the previous page."
  @spec list(String.t(), String.t(), pos_integer, String.t() | nil) :: [t]
  def list(env_id, actor_id, limit, before) do
    q =
      from h in __MODULE__,
        where: h.env_id == ^env_id and h.actor_id == ^actor_id,
        order_by: [desc: h.inserted_at, desc: h.id],
        limit: ^limit

    q =
      case (is_binary(before) and match?({:ok, _}, Ket.ID.decode(before, "sqh"))) &&
             Repo.get(__MODULE__, before) do
        %__MODULE__{} = b ->
          from h in q,
            where:
              h.inserted_at < ^b.inserted_at or (h.inserted_at == ^b.inserted_at and h.id < ^b.id)

        _ ->
          q
      end

    Repo.all(q)
  end
end
