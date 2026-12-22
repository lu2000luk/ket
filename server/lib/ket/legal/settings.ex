defmodule Ket.Legal.Settings do
  @moduledoc """
  The project's legal settings (`legal_settings`, 22 §12): `company`, the owner's facts templates read as `owner.*`
  (`keys/0`), the default locale of new documents and the paper size of their PDFs. The seal certificate, signing
  authorities and policy hosting options (22 §14, §16) add their columns with the rows that use them.
  """
  use Ket.ID.Schema, prefix: "cfg"

  @type t :: %__MODULE__{}

  @company [
    legal_name: "registered name",
    address: "registered address (several lines allowed)",
    country: "country of registration",
    registration_number: "company register number",
    vat_number: "VAT number",
    website: "website",
    email: "general contact email",
    privacy_email: "email for privacy requests",
    dpo_name: "data protection officer, if appointed",
    dpo_email: "the officer's email",
    eu_representative: "representative in the EU (GDPR Art 27), if needed",
    uk_representative: "representative in the UK, if needed",
    supervisory_authority: "competent data protection authority",
    governing_law: "law that governs agreements, e.g. the law of Ireland",
    jurisdiction: "courts with jurisdiction, e.g. the courts of Dublin",
    signatory_name: "who signs for the company",
    signatory_title: "the signatory's job title"
  ]
  @keys Enum.map(@company, &to_string(elem(&1, 0)))
  @locale ~r/\A[a-z]{2,3}(-[A-Za-z0-9]{2,8}){0,2}\z/

  schema "legal_settings" do
    field :project_id, Ket.ID.Type, prefix: "prj"
    field :company, Ket.Types.JSON, default: %{}
    field :default_locale, :string, default: "en"
    field :paper, :string, default: "a4"
    timestamps()
  end

  @doc "The company facts with their meaning, in form order."
  def company, do: @company

  @doc "The names under `owner.*`."
  def keys, do: @keys

  @doc "Whether `l` is a locale tag (`en`, `pt-BR`)."
  def locale?(l), do: is_binary(l) and l =~ @locale

  @doc false
  def changeset(s, attrs) do
    s
    |> cast(attrs, [:company, :default_locale, :paper])
    |> validate_required([:project_id])
    |> validate_format(:default_locale, @locale, message: "is a locale such as en or pt-BR")
    |> validate_inclusion(:paper, ~w(a4 letter))
    |> validate_change(:company, &check_company/2)
    |> unique_constraint(:project_id)
  end

  defp check_company(:company, c) when is_map(c) do
    case Enum.find(c, fn {k, v} ->
           k not in @keys or not is_binary(v) or String.length(v) > 1000
         end) do
      nil -> []
      {k, _} when k in @keys -> [company: "#{k} must be a text of at most 1000 characters"]
      {k, _} -> [company: "#{k} is not a company fact; use one of #{Enum.join(@keys, ", ")}"]
    end
  end

  defp check_company(:company, _), do: [company: "must be an object"]
end
