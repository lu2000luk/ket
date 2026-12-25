defmodule Ket.Legal.Template do
  @moduledoc """
  A legal document template of a project (`legal_templates`, `lgt_`, 22 §12): `source` `builtin` (shipped with Ket,
  read-only, keys `ket-…`), `stored` (written in Ket; `draft` holds unpublished edits) or `repo` (`legal/<key>.md` in
  the project's repository, read at each env's deployed commit). `version` is the last published (stored), shipped
  (built-in) or deployed (repo) entry of `legal_template_versions`; 0 before the first one.
  """
  use Ket.ID.Schema, prefix: "lgt"

  @type t :: %__MODULE__{}

  @types ~w(dpa baa subprocessors ropa privacy_policy cookie_policy terms custom)
  @audiences ~w(customer own public)
  @sources ~w(builtin stored repo)
  @key ~r/\A[a-z0-9][a-z0-9_-]{0,63}\z/

  schema "legal_templates" do
    field :project_id, Ket.ID.Type, prefix: "prj"
    field :key, :string
    field :name, :string
    field :type, :string
    field :audience, :string
    field :source, :string
    field :draft, Ket.Types.JSON
    # what changed in the draft: the note of the version it becomes
    field :draft_note, :string
    field :version, :integer, default: 0
    # scripts may send its documents for signature (`utils.legal.send`)
    field :script_send, :boolean, default: false
    field :created_by, :string
    field :deleted_at, :utc_datetime_usec
    timestamps()
  end

  def types, do: @types
  def audiences, do: @audiences
  def sources, do: @sources
  def key_format, do: @key

  @doc "Who a document of `type` is for unless its template says otherwise."
  def default_audience(t) when t in ~w(subprocessors privacy_policy cookie_policy terms),
    do: "public"

  def default_audience("ropa"), do: "own"
  def default_audience(_), do: "customer"

  @doc false
  def changeset(t, attrs) do
    t
    |> cast(attrs, [:key, :name, :type, :audience, :source, :draft, :draft_note, :created_by])
    |> validate_required([:project_id, :key, :name, :type, :audience, :source])
    |> validate_format(:key, @key,
      message: "is 1..64 lower-case letters, digits, dashes and underscores"
    )
    |> validate_length(:name, max: 200)
    |> validate_length(:draft_note, max: 500)
    |> validate_inclusion(:type, @types)
    |> validate_inclusion(:audience, @audiences)
    |> validate_inclusion(:source, @sources)
    |> unique_constraint(:key,
      name: :legal_templates_project_id_key_index,
      message: "is already used by another legal template of the project"
    )
  end
end
