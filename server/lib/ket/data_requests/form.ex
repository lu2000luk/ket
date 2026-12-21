defmodule Ket.DataRequests.Form do
  @moduledoc "A `dsr_forms` row (14 §14): the draft columns, and `published`, the frozen copy the public gets."
  use Ket.ID.Schema, prefix: "dsf"

  @type t :: %__MODULE__{}

  schema "dsr_forms" do
    field :org_id, Ket.ID.Type, prefix: "org"
    field :project_id, Ket.ID.Type, prefix: "prj"
    field :env_id, Ket.ID.Type, prefix: "env"
    field :slug, :string
    field :name, :string
    field :status, :string, default: "draft"
    field :request_types, Ket.Types.JSON, default: []
    field :fields, Ket.Types.JSON, default: []
    field :verification, Ket.Types.JSON, default: %{}
    field :jurisdictions, Ket.Types.JSON, default: %{}
    field :content, Ket.Types.JSON, default: %{}
    field :locales, Ket.Types.JSON, default: []
    field :theme, Ket.Types.JSON, default: %{}
    field :protection, Ket.Types.JSON, default: %{}
    field :routing, Ket.Types.JSON, default: %{}
    field :version, :integer, default: 0
    field :published, Ket.Types.JSON
    field :published_at, :utc_datetime_usec
    field :created_by, :string
    field :deleted_at, :utc_datetime_usec
    timestamps()
  end

  @slug ~r/\A[a-z0-9](?:[a-z0-9-]{0,62}[a-z0-9])?\z/

  @doc false
  def changeset(f, attrs) do
    f
    |> cast(attrs, [
      :slug,
      :name,
      :request_types,
      :fields,
      :verification,
      :jurisdictions,
      :content,
      :locales,
      :theme,
      :protection,
      :routing
    ])
    |> validate_required([:slug, :name])
    |> validate_length(:name, max: 120)
    |> validate_format(:slug, @slug,
      message:
        "must be 1 to 64 lowercase letters, digits or dashes, not starting or ending with a dash"
    )
    |> unique_constraint([:project_id, :slug],
      error_key: :slug,
      message: "is already used by another form of this project"
    )
  end
end
