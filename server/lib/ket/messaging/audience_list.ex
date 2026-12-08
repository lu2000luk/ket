defmodule Ket.Messaging.AudienceList do
  @moduledoc """
  A broadcast audience list (`audience_lists`, `aul_`, env level, 22 §4.2): where its rows come from (`source`
  `upload`, or `url` with `refresh_s` ≥ 1 h), how a row names a person (`id_column`, `id_kind`), the extra `columns`
  kept as `list.<column>` template variables, the parser options (`parse`: `delimiter`, `encoding`, `sheet`,
  `header`), what happens to unmatched rows (`unmatched_policy`, `consent_basis` `attested` for `create_profiles`),
  and the current member snapshot on the analytics backend (`current_import`, `size`, `import`). Members are
  `Ket.Messaging.AudienceLists`'.
  """
  use Ket.ID.Schema, prefix: "aul"

  @type t :: %__MODULE__{}

  @id_kinds ~w(app_user_id email anonymous_id phone user_id)
  @policies ~w(skip create_profiles)
  @min_refresh_s 3_600
  @max_columns 50

  schema "audience_lists" do
    field :project_id, Ket.ID.Type, prefix: "prj"
    field :env_id, Ket.ID.Type, prefix: "env"
    field :name, :string
    field :description, :string
    field :source, :string, default: "upload"
    field :url, :string
    field :refresh_s, :integer
    field :next_refresh_at, :utc_datetime_usec
    field :id_column, :string
    field :id_kind, :string, default: "email"
    field :columns, Ket.Types.JSON, default: []
    field :parse, Ket.Types.JSON, default: %{}
    field :default_region, :string
    field :unmatched_policy, :string, default: "skip"
    field :consent_basis, :string
    field :current_import, :string
    field :size, :integer, default: 0
    field :status, :string, default: "empty"
    field :import, Ket.Types.JSON
    field :retired, Ket.Types.JSON, default: []
    field :deleted_at, :utc_datetime_usec
    timestamps()
  end

  @doc "Identifier kinds."
  def id_kinds, do: @id_kinds

  @doc "Unmatched-row policies."
  def policies, do: @policies

  @doc "The shortest URL refresh interval, seconds."
  def min_refresh_s, do: @min_refresh_s

  @doc "Casts and validates `attrs` (the source is fixed after creation)."
  def changeset(l, attrs) do
    fixed = if l.id, do: [], else: [:source]

    l
    |> cast(
      attrs,
      fixed ++
        ~w(name description url refresh_s id_column id_kind columns parse default_region unmatched_policy
           consent_basis)a
    )
    |> validate_required([:name, :source, :id_kind, :unmatched_policy])
    |> validate_length(:name, min: 1, max: 200)
    |> validate_length(:description, max: 2000)
    |> validate_inclusion(:source, ~w(upload url))
    |> validate_inclusion(:id_kind, @id_kinds)
    |> validate_inclusion(:unmatched_policy, @policies)
    |> validate_length(:id_column, min: 1, max: 200)
    |> validate_format(:default_region, ~r/\A[A-Z]{2}\z/, message: "an ISO 3166 alpha-2 code")
    |> validate_number(:refresh_s, greater_than_or_equal_to: @min_refresh_s)
    |> validate_change(:columns, &columns/2)
    |> validate_url()
    |> validate_consent()
  end

  defp columns(:columns, cs) do
    if is_list(cs) and length(cs) <= @max_columns and
         Enum.all?(cs, &(is_binary(&1) and byte_size(&1) in 1..200)),
       do: [],
       else: [columns: "at most #{@max_columns} column names of 1..200 bytes"]
  end

  defp validate_url(cs) do
    case {get_field(cs, :source), get_field(cs, :url)} do
      {"url", u} when is_binary(u) ->
        if String.starts_with?(u, "https://") and byte_size(u) <= 2048,
          do: cs,
          else: add_error(cs, :url, "an https:// URL of at most 2048 bytes")

      {"url", _} ->
        add_error(cs, :url, "a URL list needs its https:// URL")

      _ ->
        cs
    end
  end

  # created profiles carry the attested marketing consent the member confirmed (22 §4.2)
  defp validate_consent(cs) do
    if get_field(cs, :unmatched_policy) == "create_profiles" and
         get_field(cs, :consent_basis) != "attested",
       do: add_error(cs, :consent_basis, "create_profiles needs consent_basis attested"),
       else: cs
  end
end
