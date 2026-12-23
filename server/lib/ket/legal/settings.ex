defmodule Ket.Legal.Settings do
  @moduledoc """
  The project's legal settings (`legal_settings`, 22 §12): `company`, the owner's facts templates read as `owner.*`
  (`keys/0`), the default locale of new documents and the paper size of their PDFs, and what the owner says about the
  generated facts (22 §13):

    * `subprocessors`: by entry key (`Ket.Legal.Subprocessors`), the fields that replace the generated ones, `hidden`,
      or a whole `manual` entry; `activities`: the same for the record of processing (`Ket.Legal.Ropa`);
    * `cookies`: the owner's own cookies (`%{"name", "provider", "purpose", "lifetime", "type"}`);
    * `legal_bases`: consent purpose or activity key → one of `legal_bases/0`;
    * `notice_days`: days between a sub-processor notice and its effective date;
    * `page`: the public pages: `theme` (`Ket.DataRequests.Theme`: `accent`, `background`, `contrast`, `font`,
      `radius`, `scheme`, `logo`), `texts` (locale → key of `Ket.Legal.Copy` → text), `allowed_origins` (sites that
      may frame the documents; empty: any), `subscriptions` (default true) and the limits of the confirmation
      mails of new subscribers: `confirmations_per_hour` (all addresses, default 100), `confirmations_per_address`
      (3 until it is confirmed or deleted), `confirmation_resend_minutes` (10 between two of them) and
      `confirmation_days` (7, then an unconfirmed address is deleted).

  `esign_provider` is who signs when an envelope names no provider: `ket` or an `int_` id (#427). The built-in
  e-signature (22 §14) uses `signing` (`signing/1` with its defaults), `signing_authorities` (the members
  who may countersign) and `seal`, the public facts of the seal certificate. `sealed` (`Ket.Legal.Sealed`) holds
  `%{"seal" => %{"key", "chain"}, "signatures" => %{member id => stored signature}}` (`Ket.Legal.Authorities`).
  """
  use Ket.ID.Schema, prefix: "cfg"

  alias Ket.Compliance.Banner
  alias Ket.DataRequests.Theme
  alias Ket.Legal.{Copy, Ropa}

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
  @bases ~w(consent contract legal_obligation vital_interests public_task legitimate_interests)
  @origin ~r"\Ahttps?://[a-zA-Z0-9.-]+(:\d{1,5})?\z"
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
    field :subprocessors, Ket.Types.JSON, default: %{}
    field :activities, Ket.Types.JSON, default: %{}
    field :cookies, Ket.Types.JSON, default: []
    field :legal_bases, Ket.Types.JSON, default: %{}
    field :notice_days, :integer, default: 30
    field :page, Ket.Types.JSON, default: %{}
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

  @doc "The legal bases of GDPR Art 6(1), in its order."
  def legal_bases, do: @bases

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
      :subprocessors,
      :activities,
      :cookies,
      :legal_bases,
      :notice_days,
      :page,
      :esign_provider,
      :signing,
      :signing_authorities
    ])
    |> validate_required([:project_id])
    |> validate_format(:default_locale, @locale, message: "is a locale such as en or pt-BR")
    |> validate_inclusion(:paper, ~w(a4 letter))
    |> validate_change(:company, &check_company/2)
    |> validate_number(:notice_days, greater_than_or_equal_to: 1, less_than_or_equal_to: 365)
    |> validate_change(:legal_bases, fn :legal_bases, bases ->
      bases |> Enum.flat_map(&basis_problem/1) |> problems(:legal_bases)
    end)
    |> validate_change(:page, fn :page, page -> page |> page_problems() |> problems(:page) end)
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

  # as values: a problem can quote a `%{name}` somebody typed, which is no variable of the message
  defp problems(list, field), do: for(m <- list, do: {field, {"%{problem}", problem: m}})

  defp basis_problem({k, v}) do
    known = Enum.uniq(Banner.purposes() ++ Ropa.keys())

    cond do
      k not in known ->
        [
          "#{k} is neither a consent purpose nor an activity; use one of #{Enum.join(known, ", ")}"
        ]

      v not in @bases ->
        ["#{k}: use one of #{Enum.join(@bases, ", ")}"]

      true ->
        []
    end
  end

  defp page_problems(page) do
    origins = for o <- page["allowed_origins"] || [], not (o =~ @origin), do: o

    Theme.problems(page["theme"] || %{}) ++
      Enum.flat_map(page["texts"] || %{}, &text_problems/1) ++
      Enum.map(
        origins,
        &"allowed_origins: #{inspect(&1)} is not an origin such as https://example.com"
      )
  end

  defp text_problems({locale, texts}) do
    if locale?(locale),
      do: for({k, v} <- texts, m = text_problem(k, v), do: "texts.#{locale}.#{k} #{m}"),
      else: ["texts: #{inspect(locale)} is not a locale such as en or pt-BR"]
  end

  defp text_problem(k, v) do
    if k in Copy.keys(),
      do: Copy.problem(k, v),
      else: "is not a text of the pages; use one of #{Enum.join(Copy.keys(), ", ")}"
  end

  defp check_company(:company, c) when is_map(c),
    do: c |> Enum.flat_map(&fact_problem/1) |> Enum.take(1) |> problems(:company)

  defp check_company(:company, _), do: [company: "must be an object"]

  defp fact_problem({k, v}) do
    cond do
      k not in @keys ->
        ["#{k} is not a company fact; use one of #{Enum.join(@keys, ", ")}"]

      not is_binary(v) or String.length(v) > 1000 ->
        ["#{k} must be a text of at most 1000 characters"]

      true ->
        []
    end
  end
end
