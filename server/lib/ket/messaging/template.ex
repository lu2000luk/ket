defmodule Ket.Messaging.Template do
  @moduledoc """
  A message template (`message_templates`, `tpl_`, project level, 05 §2.3, §11.5): one channel, one category, the
  marketing topic it sends under, its `vars_schema` (JSON Schema of `vars` plus `kv` and `event_counts` lists,
  §11.5.2) and its source: `stored` (content in `Ket.Messaging.TemplateVersion` rows, `current_version` is the live
  one) or `repo` (`repo_paths` into the project's git repository, resolved at each env's deployed commit).
  """
  use Ket.ID.Schema, prefix: "tpl"

  @type t :: %__MODULE__{}

  @key ~r/\A[a-z0-9][a-z0-9_.-]{0,63}\z/
  @channels ~w(email in_app webhook slack discord)
  @categories ~w(marketing transactional operational)

  schema "message_templates" do
    field :project_id, Ket.ID.Type, prefix: "prj"
    field :key, :string
    field :name, :string
    field :channel, :string
    field :category, :string
    field :topic_id, Ket.ID.Type, prefix: "sub"
    field :source, :string, default: "stored"
    field :repo_paths, Ket.Types.JSON
    field :vars_schema, Ket.Types.JSON, default: %{}
    field :current_version, :integer, default: 0
    field :deleted_at, :utc_datetime_usec
    timestamps()
  end

  @doc "Channels a template may target."
  def channels, do: @channels

  @doc "Categories."
  def categories, do: @categories

  @doc "Casts and validates `attrs` (the key, channel and source are fixed after creation)."
  def changeset(t, attrs) do
    fixed = if t.id, do: [], else: [:key, :channel, :source]

    t
    |> cast(attrs, fixed ++ [:name, :category, :topic_id, :repo_paths, :vars_schema])
    |> validate_required([:key, :name, :channel, :category, :source])
    |> validate_format(:key, @key, message: "lowercase letters, digits, _ . - (≤ 64)")
    |> validate_length(:name, min: 1, max: 200)
    |> validate_inclusion(:channel, @channels)
    |> validate_inclusion(:category, @categories)
    |> validate_inclusion(:source, ~w(stored repo))
    |> unique_constraint(:key, name: :message_templates_project_id_key_index)
  end
end

defmodule Ket.Messaging.TemplateVersion do
  @moduledoc """
  An immutable template version (`message_template_versions`, 05 §2.3): `content` as saved (stored:
  `{default_locale, locales: {<locale>: {subject, preheader, mjml | html, text, json}}}`; repo: `{source: "repo",
  commit, blobs: {path: blob sha}}` plus the files read), `compiled` (MJML already turned into HTML, the parts per
  locale, the flag keys the Liquid references, save-time warnings) and, for repo versions, `digest` (one row per
  distinct blob set).
  """
  use Ecto.Schema

  @type t :: %__MODULE__{}

  @primary_key false
  schema "message_template_versions" do
    field :template_id, Ket.ID.Type, prefix: "tpl", primary_key: true
    field :version, :integer, primary_key: true
    field :content, Ket.Types.JSON
    field :compiled, Ket.Types.JSON
    field :digest, :string
    field :created_by, :string
    field :inserted_at, :utc_datetime_usec
  end
end
