defmodule Ket.Legal.Settings do
  @moduledoc """
  The project's legal settings (`legal_settings`, 22 §12): `company`, the owner's facts templates read as `owner.*`
  (`keys/0`), the default locale of new documents and the paper size of their PDFs, and what the built-in e-signature
  uses (22 §14): `esign_provider`, who signs when an envelope names no provider (`ket` or an `int_` id, #427), `signing` (`signing/1` with its defaults), `signing_authorities` (the members who may countersign) and
  `seal`, the public facts of the seal certificate. `sealed` (`Ket.Legal.Sealed`) holds `%{"seal" => %{"key", "chain"},
  "signatures" => %{member id => stored signature}}` (`Ket.Legal.Authorities`). Policy hosting options (§16) add their
  columns with the row that uses them.
  """
  use Ket.ID.Schema, prefix: "cfg"

  @type t :: %__MODULE__{}
  @derive {Inspect, except: [:sealed]}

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

  # `{default, allowed}`: a range of integers or a list of values; `:text`, `:map` checked below
  @signing %{
    "expiry_days" => {30, 1..180},
    "reminder_days" => {3, 0..90},
    "reminder_max" => {3, 0..20},
    "verification" => {"link_and_code", ~w(link_and_code link)},
    "code_ttl_min" => {15, 5..60},
    "code_attempts" => {5, 3..10},
    "codes_max" => {10, 1..50},
    "access_attempts" => {10, 3..50},
    "session_hours" => {12, 1..72},
    "max_signers" => {10, 1..50},
    "attach_max_mb" => {10, 0..25},
    "retention_days" => {365, 30..3650},
    "contact" => {nil, :text},
    "accent" => {"#1d4ed8", :color},
    "background" => {"#ffffff", :color},
    "contrast" => {30, 0..100},
    "scheme" => {"auto", ~w(auto light dark)},
    "disclosure" => {%{}, :map}
  }

  schema "legal_settings" do
    field :project_id, Ket.ID.Type, prefix: "prj"
    field :company, Ket.Types.JSON, default: %{}
    field :default_locale, :string, default: "en"
    field :paper, :string, default: "a4"
    field :esign_provider, :string, default: "ket"
    field :signing, Ket.Types.JSON, default: %{}
    field :signing_authorities, Ket.Types.JSON, default: []
    field :seal, Ket.Types.JSON
    field :sealed, :binary, redact: true
    field :kid, :string
    timestamps()
  end

  @doc "The company facts with their meaning, in form order."
  def company, do: @company

  @doc "The names under `owner.*`."
  def keys, do: @keys

  @doc "Whether `l` is a locale tag (`en`, `pt-BR`)."
  def locale?(l), do: is_binary(l) and l =~ @locale

  @doc "The options of the built-in e-signature, saved ones over the defaults."
  @spec signing(t()) :: map()
  def signing(s), do: Map.merge(Map.new(@signing, fn {k, {d, _}} -> {k, d} end), s.signing)

  @doc false
  # the allowed range of an option, for the Op schemas
  def signing_range(key), do: @signing |> Map.fetch!(key) |> elem(1)

  @doc false
  def changeset(s, attrs) do
    s
    |> cast(attrs, [
      :company,
      :default_locale,
      :paper,
      :esign_provider,
      :signing,
      :signing_authorities
    ])
    |> validate_required([:project_id])
    |> validate_format(:default_locale, @locale, message: "is a locale such as en or pt-BR")
    |> validate_inclusion(:paper, ~w(a4 letter))
    |> validate_change(:company, &check_company/2)
    |> validate_change(:signing, fn :signing, m ->
      for {k, v} <- m, why = signing_problem(k, v), do: {:signing, "#{k} #{why}"}
    end)
    |> unique_constraint(:project_id)
  end

  defp signing_problem(k, v) do
    case @signing[k] do
      nil -> "is not an option"
      {_, :text} -> if text?(v, 300), do: nil, else: "must be a text of at most 300 characters"
      {_, :color} -> if color?(v), do: nil, else: "must be a color like #1d4ed8"
      {_, :map} -> disclosure_problem(v)
      {_, ok} -> if v in ok, do: nil, else: "must be #{allowed(ok)}"
    end
  end

  defp text?(v, max), do: is_binary(v) and String.length(v) <= max
  defp color?(v), do: is_binary(v) and v =~ ~r/\A#[0-9a-fA-F]{6}\z/

  defp disclosure_problem(m) do
    if is_map(m) and map_size(m) <= 50 and
         Enum.all?(m, fn {k, v} -> locale?(k) and text?(v, 10_000) end),
       do: nil,
       else: "must be texts of at most 10000 characters by locale"
  end

  defp allowed(%Range{first: a, last: b}), do: "#{a} to #{b}"
  defp allowed(l), do: Enum.join(l, ", ")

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
