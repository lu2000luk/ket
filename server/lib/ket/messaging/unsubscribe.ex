defmodule Ket.Messaging.Unsubscribe do
  @moduledoc """
  A user's "unsubscribe from all" (`user_unsubscribes`, 05 §11.8, §12.3): every marketing send to the user is
  suppressed (reason `unsubscribed`) until they opt in to a topic again. `source` says who set it.
  """
  use Ecto.Schema

  @type t :: %__MODULE__{}

  @primary_key false
  schema "user_unsubscribes" do
    field :env_id, Ket.ID.Type, prefix: "env", primary_key: true
    field :user_id, Ket.ID.Type, prefix: "usr", primary_key: true
    field :source, :string
    field :inserted_at, :utc_datetime_usec
  end
end
