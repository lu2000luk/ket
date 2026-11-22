defmodule Ket.Crashes.IssueActivity do
  @moduledoc """
  One entry of an issue's activity log (`issue_activities`, 06 §2.7.1): `kind` is `comment`, `status`, `assign`,
  `priority`, `merge`, `regression`, `link` or `created`; `actor_kind`/`actor_id` name who did it (`system` for the
  pipeline and jobs). The id is an internal UUIDv7 (time ordered).
  """
  use Ecto.Schema

  @primary_key {:id, Ecto.UUID, autogenerate: false}

  @type t :: %__MODULE__{}

  schema "issue_activities" do
    field :issue_id, Ket.ID.Type, prefix: "iss"
    field :kind, :string
    field :actor_kind, :string
    field :actor_id, :string
    field :data, Ket.Types.JSON, default: %{}
    field :inserted_at, :utc_datetime_usec
  end

  @doc "A new activity row map for `Ket.Repo.insert_all/3`."
  @spec row(String.t(), String.t(), {String.t(), String.t() | nil}, map(), DateTime.t()) :: map()
  def row(issue_id, kind, {actor_kind, actor_id}, data, now),
    do: %{
      id: Ecto.UUID.load!(Ket.ID.uuid7()),
      issue_id: issue_id,
      kind: kind,
      actor_kind: actor_kind,
      actor_id: actor_id,
      data: data,
      inserted_at: now
    }
end
