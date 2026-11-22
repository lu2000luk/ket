defmodule Ket.Idempotency.Key do
  @moduledoc "One claimed `Idempotency-Key` of one caller (`idempotency_keys`); `status` is nil while it runs."
  use Ecto.Schema

  @primary_key false
  schema "idempotency_keys" do
    field :scope, :string, primary_key: true
    field :key, :string, primary_key: true
    field :request_hash, :binary
    field :status, :integer
    field :body, :binary
    field :inserted_at, :utc_datetime_usec
  end
end
