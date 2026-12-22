defmodule Ket.Legal.DocumentVersion do
  @moduledoc """
  An immutable version of a legal document (`legal_document_versions`, `ldv_`, 22 §12): the PDF object (`pdf_key`,
  its `sha256`, `bytes` and `pages`), the `fields` its signature tags laid out (`%{"kind", "role", "page", "x", "y",
  "w", "h"}`, PDF points from the bottom left corner), the `facts` snapshot it was rendered from, and `sealed`
  (`Ket.Legal.Sealed`): `%{"markdown", "vars", "names", "file_key"}`, the rendered text, the values it was filled
  with, the personal data in it that is masked without `pii:read`, and the key its PDF is encrypted with. `source`
  is `rendered` or `uploaded` (no markdown, facts or fields).
  """
  use Ket.ID.Schema, prefix: "ldv"

  @type t :: %__MODULE__{}
  @derive {Inspect, except: [:sealed, :body]}

  schema "legal_document_versions" do
    field :document_id, Ket.ID.Type, prefix: "lgd"
    field :version, :integer
    field :source, :string
    field :template_version, :integer
    field :locale, :string
    field :sealed, :binary, redact: true
    field :kid, :string
    field :body, :map, virtual: true
    field :pdf_key, :string
    field :sha256, :string
    field :bytes, :integer
    field :pages, :integer
    field :fields, Ket.Types.JSON, default: []
    field :facts, Ket.Types.JSON
    field :note, :string
    field :created_by, :string
    timestamps(updated_at: false)
  end
end
