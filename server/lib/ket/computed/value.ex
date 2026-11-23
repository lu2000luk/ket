defmodule Ket.Computed.Value do
  @moduledoc false
  # `computed_values` (02 §11.1); `value` is JSON text, `subject` '' (global) or the user id's 16 bytes as hex
  use Ecto.Schema

  @primary_key false
  schema "computed_values" do
    field :env_id, Ket.ID.Type, prefix: "env", primary_key: true
    field :definition_id, Ket.ID.Type, prefix: "cmp", primary_key: true
    field :subject, :string, primary_key: true
    field :value, :string
    field :version, :integer
    field :computed_by, :string
    field :expires_at, :utc_datetime_usec
    field :updated_at, :utc_datetime_usec
  end

  @doc false
  # 06 §5.6.2 data classes (DSR coverage: app:computed)
  def __data_classes__, do: %{subject: [:identifier]}
end
