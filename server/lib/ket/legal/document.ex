defmodule Ket.Legal.Document do
  @moduledoc """
  An issued legal document (`legal_documents`, `lgd_`, 22 §12): a template version filled for a party (audience
  `customer`), for the owner's records (`own`) or to publish (`public`), or an uploaded PDF (no template). `number`
  is unique in the project (`DPA-2026-0001`). `env_id` is the environment its facts and repo template come from.

  `status`: `draft` (never rendered, or changed since the last render) → `ready` (its current version matches its
  data) → `published` (its current version is what the public address serves), `void` (`void_reason`), or what
  its envelope moves on (`out_for_signature`, `signed`, `declined`: #426), `superseded`; `archived` from any of them.
  Its data changes only while `draft`, `ready`, `published` or `declined` (agree on another text and send it again).

  `published_version` is what `/p/v1/legal/<org>/<project>/<slug>` serves (22 §13.4), nil when nothing is. It stays
  while the document gets newer versions, so a published document that is edited reads `draft` or `ready` and its
  address keeps the old text until the next publish. Documents with the same `slug` are the languages of one page.
  """
  use Ket.ID.Schema, prefix: "lgd"

  @type t :: %__MODULE__{}

  @statuses ~w(draft ready out_for_signature signed declined void superseded published archived)
  @editable ~w(draft ready published declined)

  schema "legal_documents" do
    field :project_id, Ket.ID.Type, prefix: "prj"
    field :env_id, Ket.ID.Type, prefix: "env"
    field :number, :string
    field :type, :string
    field :audience, :string
    field :title, :string
    field :status, :string, default: "draft"
    field :template_id, Ket.ID.Type, prefix: "lgt"
    field :template_version, :integer
    field :party_id, Ket.ID.Type, prefix: "lgp"
    field :locale, :string
    field :vars, Ket.Types.JSON, default: %{}
    field :tags, Ket.Types.JSON, default: []
    field :current_version, :integer, default: 0
    field :effective_at, :date
    field :expires_at, :date
    field :renewal_days, :integer
    field :renewal_notified_at, :utc_datetime_usec
    field :archived_at, :utc_datetime_usec
    field :slug, :string
    field :published_version, :integer
    field :published_at, :utc_datetime_usec
    field :voided_at, :utc_datetime_usec
    field :void_reason, :string
    field :facts_notified, :string
    field :created_by, :string
    timestamps()
  end

  def statuses, do: @statuses

  @doc "Whether the document's data may still change."
  def editable?(%__MODULE__{status: s}), do: s in @editable

  @doc false
  def changeset(d, attrs) do
    d
    |> cast(attrs, [
      :title,
      :party_id,
      :locale,
      :vars,
      :tags,
      :effective_at,
      :expires_at,
      :renewal_days,
      :template_version
    ])
    |> validate_required([:project_id, :number, :type, :audience, :title])
    |> validate_length(:title, max: 300)
    |> validate_number(:renewal_days, greater_than: 0, less_than_or_equal_to: 365)
    |> validate_change(:tags, fn :tags, tags ->
      if is_list(tags) and length(tags) <= 20 and
           Enum.all?(tags, &(is_binary(&1) and String.length(&1) in 1..64)),
         do: [],
         else: [tags: "at most 20 tags of 1..64 characters"]
    end)
    |> validate_dates()
    |> unique_constraint(:number, name: :legal_documents_project_id_number_index)
  end

  defp validate_dates(cs) do
    effective = get_field(cs, :effective_at)
    expires = get_field(cs, :expires_at)

    cond do
      effective && expires && Date.compare(expires, effective) != :gt ->
        add_error(cs, :expires_at, "must be after effective_at")

      get_field(cs, :renewal_days) && is_nil(expires) ->
        add_error(cs, :renewal_days, "needs expires_at: the reminder counts back from it")

      true ->
        cs
    end
  end
end
