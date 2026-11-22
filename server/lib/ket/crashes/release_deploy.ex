defmodule Ket.Crashes.ReleaseDeploy do
  @moduledoc """
  A deploy marker (`release_deploys`, 06 §2.7.3): a release deployed to an environment at a time. The id is an
  internal UUIDv7.
  """
  use Ecto.Schema

  @primary_key {:id, Ecto.UUID, autogenerate: false}

  @type t :: %__MODULE__{}

  schema "release_deploys" do
    field :release_id, Ket.ID.Type, prefix: "rel"
    field :env_id, Ket.ID.Type, prefix: "env"
    field :deployed_at, :utc_datetime_usec
    field :url, :string
    field :inserted_at, :utc_datetime_usec
  end
end
