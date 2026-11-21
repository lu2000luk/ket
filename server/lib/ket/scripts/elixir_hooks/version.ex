defmodule Ket.Scripts.ElixirHooks.Version do
  @moduledoc """
  One built Elixir hook version (`elixir_hook_versions`, 03 §13): a `scv_` script version with `runtime = 'elixir'`
  kept on its own until the scripts tables of #52 exist. `status` is `ready` or `failed` (with `diagnostics`);
  `loaded` says whether every node loads it (now, and at boot).
  """
  use Ket.ID.Schema, prefix: "scv"

  @type t :: %__MODULE__{}

  schema "elixir_hook_versions" do
    field :project_id, Ket.ID.Type, prefix: "prj"
    field :slug, :string
    field :number, :integer
    field :status, :string
    field :elixir_module, :string
    field :bundle_sha256, :string
    field :bundle_bytes, :integer
    field :source_sha256, :string
    field :manifest, Ket.Types.JSON
    field :diagnostics, Ket.Types.JSON
    field :message, :string
    field :loaded, :boolean, default: false
    field :created_by, :string
    timestamps()
  end
end
