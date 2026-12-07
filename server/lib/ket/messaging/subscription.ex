defmodule Ket.Messaging.Subscription do
  @moduledoc "One user's choice for a topic on a channel (`user_subscriptions`, 05 §2.3); `source` says who set it."
  use Ecto.Schema

  @type t :: %__MODULE__{}

  @primary_key false
  schema "user_subscriptions" do
    field :env_id, Ket.ID.Type, prefix: "env", primary_key: true
    field :user_id, Ket.ID.Type, prefix: "usr", primary_key: true
    field :topic_id, Ket.ID.Type, prefix: "sub", primary_key: true
    field :channel, :string, primary_key: true
    field :status, :string
    field :source, :string
    field :updated_at, :utc_datetime_usec
  end
end
