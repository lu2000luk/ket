defmodule Ket.Docs.Bundle do
  @moduledoc """
  A docs bundle (`docs_bundles`, `dcb_`, 30 §14.3): one docs markdown tree of this server's release line downloaded
  from a docs site's `bundles/index.json`, its tarball stored at `docs-bundles/<sha256>.tar.gz` in `Ket.Storage`.
  Status: `downloading`, `ready`, `active` (at most one row: the local tree every node reads), `failed`, `missing`
  (the stored object is gone). A download cache: backup class `excluded`.
  """
  use Ket.ID.Schema, prefix: "dcb"

  @type t :: %__MODULE__{}

  schema "docs_bundles" do
    field :version, :string
    field :commit, :string
    field :built_at, :utc_datetime_usec
    field :sha256, :string
    field :bytes, :integer
    field :file_count, :integer, default: 0
    field :source_url, :string
    field :status, Ecto.Enum, values: [:downloading, :ready, :active, :failed, :missing]
    field :error, :string
    field :fetched_at, :utc_datetime_usec
    field :activated_at, :utc_datetime_usec
    field :activated_by, :string
    timestamps()
  end

  @doc "The storage key of a bundle's tarball."
  @spec object_key(String.t()) :: String.t()
  def object_key(sha256), do: "docs-bundles/#{sha256}.tar.gz"

  @doc "The JSON view of the Ops."
  @spec view(t()) :: map()
  def view(%__MODULE__{} = b),
    do: %{
      id: b.id,
      version: b.version,
      commit: b.commit,
      built_at: b.built_at,
      sha256: b.sha256,
      bytes: b.bytes,
      file_count: b.file_count,
      source_url: b.source_url,
      status: Atom.to_string(b.status),
      error: b.error,
      fetched_at: b.fetched_at,
      activated_at: b.activated_at,
      activated_by: b.activated_by,
      created_at: b.inserted_at
    }
end
