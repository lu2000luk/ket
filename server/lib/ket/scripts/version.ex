defmodule Ket.Scripts.Version do
  @moduledoc """
  An immutable built version of a script (`script_versions`, 03 §9.1). `building` until the pipeline
  (`Ket.Scripts.Build`) marks it `ready` (bundle, manifest, pinned deps) or `failed` (diagnostics).
  """
  use Ket.ID.Schema, prefix: "scv"

  @type t :: %__MODULE__{}

  schema "script_versions" do
    field :script_id, Ket.ID.Type, prefix: "scr"
    field :project_id, Ket.ID.Type, prefix: "prj"
    field :number, :integer
    field :status, Ecto.Enum, values: [:building, :ready, :failed]
    field :api_version, :string
    field :compat_date, :string
    field :bundle_sha256, :binary
    field :bundle_bytes, :integer
    field :source_sha256, :binary
    field :sourcemap_sha256, :binary
    field :manifest, Ket.Types.JSON, default: %{}
    field :deps, Ket.Types.JSON, default: %{}
    field :diagnostics, Ket.Types.JSON, default: []
    field :message, :string
    field :git_sha, :string
    field :tree_sha, :binary
    field :elixir_module, :string
    field :build_ms, :integer
    field :created_by, :string
    timestamps(updated_at: false)
  end

  @doc """
  The runtime version key of this version in `env_id`: `scv_<id>:<sha12>:<env_id>` (03 §3.3, §4.4). An Elixir
  version (03 §13) runs under its loader key instead: its `scv_` id, or `plugin:<app>` for a plugin version. An
  external version (12 §5) has no bundle: its key is its `scv_` id.
  """
  @spec version_key(t(), String.t()) :: String.t()
  def version_key(%__MODULE__{elixir_module: "plugin:" <> _ = key}, _env_id), do: key
  def version_key(%__MODULE__{elixir_module: m, id: id}, _env_id) when is_binary(m), do: id
  def version_key(%__MODULE__{manifest: %{"external" => %{}}, id: id}, _env_id), do: id
  def version_key(%__MODULE__{} = v, env_id), do: manifest_key(v) <> ":" <> env_id

  @doc "The env-less key the manifest is extracted under: `scv_<id>:<sha12>` (03 §9.2 step 7)."
  @spec manifest_key(t()) :: String.t()
  def manifest_key(%__MODULE__{id: id, bundle_sha256: sha}),
    do: id <> ":" <> binary_part(Base.encode16(sha || <<0::96>>, case: :lower), 0, 12)
end
