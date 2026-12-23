defmodule Ket.Legal.RequestPage do
  @moduledoc """
  A public page where customers ask for an agreement (`legal_request_pages`, `lrp_`, 22 §16.1). Members edit `draft`,
  `published` is the frozen copy the public gets; both hold the parts of `Ket.Legal.RequestForm`. `status`: `draft`,
  `published` or `closed` (no new requests, the ones there are go on).
  """
  use Ket.ID.Schema, prefix: "lrp"

  @type t :: %__MODULE__{}

  schema "legal_request_pages" do
    field :project_id, Ket.ID.Type, prefix: "prj"
    field :env_id, Ket.ID.Type, prefix: "env"
    field :slug, :string
    field :name, :string
    field :status, :string, default: "draft"
    field :draft, Ket.Types.JSON, default: %{}
    field :published, Ket.Types.JSON
    field :version, :integer, default: 0
    field :published_at, :utc_datetime_usec
    field :created_by, :string
    field :deleted_at, :utc_datetime_usec
    timestamps()
  end

  @slug ~r/\A[a-z0-9](?:[a-z0-9-]{0,62}[a-z0-9])?\z/

  def statuses, do: ~w(draft published closed)

  @doc false
  def changeset(p, attrs) do
    p
    |> cast(attrs, [:slug, :name, :env_id, :draft])
    |> validate_required([:project_id, :env_id, :slug, :name])
    |> validate_length(:name, max: 120)
    |> validate_format(:slug, @slug,
      message:
        "must be 1 to 64 lowercase letters, digits or dashes, not starting or ending with a dash"
    )
    # …/request/subscribe is the form of a document published at `request`
    |> validate_exclusion(:slug, ["subscribe"], message: "is reserved, choose another one")
    |> unique_constraint([:project_id, :slug],
      error_key: :slug,
      message: "is already used by another request page of this project"
    )
  end
end
