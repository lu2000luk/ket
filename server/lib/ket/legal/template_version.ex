defmodule Ket.Legal.TemplateVersion do
  @moduledoc """
  An immutable version of a legal template (`legal_template_versions`, 22 §12.1). `content`:
  `%{"default_locale", "locales" => %{locale => %{"title", "body"}}, "vars_schema", "filled_by"}`; `digest` is its
  sha256; `commit` the deployed commit of a repo template. Documents pin the version they were issued from.
  """
  use Ecto.Schema

  @type t :: %__MODULE__{}
  @primary_key false

  schema "legal_template_versions" do
    field :template_id, Ket.ID.Type, prefix: "lgt", primary_key: true
    field :version, :integer, primary_key: true
    field :content, Ket.Types.JSON
    field :digest, :string
    field :commit, :string
    field :note, :string
    field :created_by, :string
    field :inserted_at, :utc_datetime_usec
  end
end
