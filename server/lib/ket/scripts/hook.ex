defmodule Ket.Scripts.Hook do
  @moduledoc "One hook a version registers (`script_hooks`, 03 §9.1): the manifest denormalized for the registry and UI."
  use Ecto.Schema

  @primary_key false
  schema "script_hooks" do
    field :script_version_id, Ket.ID.Type, prefix: "scv", primary_key: true
    field :hook_id, :string, primary_key: true
    field :durable, :boolean, default: false
    field :timeout_ms, :integer
    field :priority, :integer, default: 100
    field :options, Ket.Types.JSON, default: %{}
  end
end
