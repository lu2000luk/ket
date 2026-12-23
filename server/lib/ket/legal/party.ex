defmodule Ket.Legal.Party do
  @moduledoc """
  A counterparty of legal documents (`legal_parties`, `lgp_`, 22 §12): the company's registered facts, an optional
  link to a Ket group (`group_type`, `group_key`: the customer's account), and `people`: `%{"signatory" =>
  %{"name", "title", "email"}, "contacts" => [%{"name", "email", "phone", "role"}]}`, personal data stored as the
  `Ket.Legal.Sealed` value `sealed`/`kid` and loaded by `Ket.Legal.Parties`. `notices`: its contacts get the
  sub-processor change notices when it has a DPA (22 §13.2).
  """
  use Ket.ID.Schema, prefix: "lgp"

  @type t :: %__MODULE__{}
  @derive {Inspect, except: [:sealed, :people]}

  @fields ~w(legal_name address country registration_number vat_number website group_type group_key)a

  schema "legal_parties" do
    field :project_id, Ket.ID.Type, prefix: "prj"
    field :legal_name, :string
    field :address, :string
    field :country, :string
    field :registration_number, :string
    field :vat_number, :string
    field :website, :string
    field :group_type, :string
    field :group_key, :string
    field :sealed, :binary, redact: true
    field :kid, :string
    field :people, :map, virtual: true, default: %{}
    field :notices, :boolean, default: true
    field :created_by, :string
    field :deleted_at, :utc_datetime_usec
    timestamps()
  end

  @doc "The company fields a caller writes."
  def fields, do: @fields

  @doc false
  def changeset(p, attrs) do
    p
    |> cast(attrs, @fields ++ [:notices, :sealed, :kid, :created_by])
    |> validate_required([:project_id, :legal_name])
    |> validate_length(:legal_name, max: 300)
    |> validate_length(:address, max: 1000)
    |> validate_format(:country, ~r/\A[A-Z]{2}\z/,
      message: "is a two-letter country code (ISO 3166-1), e.g. DE"
    )
    |> validate_length(:registration_number, max: 100)
    |> validate_length(:vat_number, max: 50)
    |> validate_format(:website, ~r{\Ahttps?://[^\s/]+\S*\z}, message: "must be an http(s) URL")
    |> validate_length(:website, max: 500)
    |> validate_length(:group_type, max: 64)
    |> validate_length(:group_key, max: 200)
    |> validate_group()
  end

  defp validate_group(cs) do
    case {get_field(cs, :group_type), get_field(cs, :group_key)} do
      {nil, nil} -> cs
      {t, k} when is_binary(t) and is_binary(k) -> cs
      _ -> add_error(cs, :group_key, "group_type and group_key are set together")
    end
  end
end
