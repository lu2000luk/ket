defmodule Ket.Keys.Usage do
  @moduledoc false
  # #146 `api_key_usage`: one row per key, hour, Op, surface and peer IP ("" = unknown); `Ket.Keys.Cache` adds to it
  use Ecto.Schema

  @primary_key false
  @type t :: %__MODULE__{}

  schema "api_key_usage" do
    field :key_id, Ket.ID.Type, prefix: "key", primary_key: true
    field :hour, :utc_datetime_usec, primary_key: true
    field :op, :string, primary_key: true
    field :surface, :string, primary_key: true
    field :ip, :string, primary_key: true
    field :calls, :integer, default: 0
    field :errors, :integer, default: 0
    field :last_at, :utc_datetime_usec
  end
end
