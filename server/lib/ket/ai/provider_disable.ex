defmodule Ket.AI.ProviderDisable do
  @moduledoc "A project turning an org provider off for itself (`ai_provider_disables`, 04 §4.1): `env_id` NULL = every environment."
  use Ecto.Schema

  @type t :: %__MODULE__{}

  @primary_key false
  schema "ai_provider_disables" do
    field :project_id, Ket.ID.Type, prefix: "prj"
    field :provider_id, Ket.ID.Type, prefix: "prv"
    field :env_id, Ket.ID.Type, prefix: "env"
    field :inserted_at, :utc_datetime_usec
  end
end
