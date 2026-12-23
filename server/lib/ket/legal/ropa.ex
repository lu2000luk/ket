defmodule Ket.Legal.Ropa do
  @moduledoc """
  The processing activities of the record under GDPR Art 30 (22 §13.3). One per feature that holds data in this
  environment (`keys/0`): product analytics (the project has event definitions), crash reports, feedback, AI features
  (an AI provider is set up), messages (a message channel or CRM is), agreements (the project has counterparties), and
  always the privacy requests with their consent records and the accounts of the team. Data categories name the
  properties the event catalog marks as personal, and whether they are hashed or dropped before storage.

  The owner replaces a field, hides an activity or adds one the install cannot see (`Ket.Legal.Overrides`).
  """
  import Ecto.Query, only: [from: 2]

  alias Ket.Compliance.Retention
  alias Ket.Crashes.Issue
  alias Ket.{Events, Repo}
  alias Ket.Feedback.Entry
  alias Ket.Legal.{Overrides, Party, Settings, Subprocessors}

  @fields ~w(name purpose legal_basis data_subjects data recipients transfers retention)a
  @users "end users of our apps and websites"
  @bases %{
    "consent" => "consent, Art 6(1)(a)",
    "contract" => "performance of a contract, Art 6(1)(b)",
    "legal_obligation" => "legal obligation, Art 6(1)(c)",
    "vital_interests" => "vital interests, Art 6(1)(d)",
    "public_task" => "public task, Art 6(1)(e)",
    "legitimate_interests" => "legitimate interests, Art 6(1)(f)"
  }
  # by activity: name, purpose, legal basis unless the owner chose one, data subjects, data, retention kinds and the
  # recipient categories besides infrastructure and the owner's own entries
  @activities [
    analytics: %{
      name: "Product analytics",
      purpose: "to measure how the product is used and improve it",
      basis: nil,
      subjects: @users,
      data: "usage events, sessions, device and approximate location",
      kinds: ~w(events sessions_release flag_exposures),
      to: ~w(export_destination integration webhook crm)
    },
    crashes: %{
      name: "Crash and error reports",
      purpose: "to find and fix errors and keep the service secure",
      basis: "legitimate_interests",
      subjects: @users,
      data: "error reports with device details, user ids and attachments",
      kinds: ~w(crash_occurrences attachments),
      to: ~w(integration webhook)
    },
    feedback: %{
      name: "Feedback and surveys",
      purpose: "to answer feedback and improve the product",
      basis: "legitimate_interests",
      subjects: @users,
      data: "messages, answers, screenshots and contact details people send",
      kinds: ~w(feedback feedback_media),
      to: ~w(integration webhook)
    },
    ai: %{
      name: "AI features",
      purpose: "to answer requests to AI features and check their quality",
      basis: "contract",
      subjects: @users,
      data: "prompts, answers, files and their metadata",
      kinds: ~w(ai_requests),
      to: ~w(ai_provider ai_search)
    },
    messaging: %{
      name: "Messages to users",
      purpose: "to send service messages and, with consent, marketing messages",
      basis: "contract",
      subjects: @users,
      data: "contact addresses, message content, delivery and opening records",
      kinds: ~w(deliveries),
      to: ~w(messaging email crm)
    },
    privacy: %{
      name: "Privacy requests and consent records",
      purpose: "to answer requests of data subjects and prove consent",
      basis: "legal_obligation",
      subjects: @users,
      data: "identity and contact details of requesters, their requests, consent choices",
      kinds: ~w(dsr_records consent_records),
      to: ~w(email messaging)
    },
    agreements: %{
      name: "Agreements and notices",
      purpose: "to conclude data protection agreements and announce sub-processor changes",
      basis: "contract",
      subjects: "contacts and signatories of customers",
      data: "names, job titles, business contact details, agreements",
      kinds: [],
      to: ~w(email messaging)
    },
    accounts: %{
      name: "Accounts of the team",
      purpose: "to give our staff access and keep a record of what they change",
      basis: "legitimate_interests",
      subjects: "employees and contractors",
      data: "names, email addresses, sign-ins, IP addresses, audit log",
      kinds: ~w(audit_entries),
      to: ~w(email audit_sink integration)
    }
  ]
  @keys Enum.map(@activities, &to_string(elem(&1, 0)))

  @doc "The keys of the generated activities."
  def keys, do: @keys

  @doc "The fields the owner can replace."
  def fields, do: @fields

  @doc "The words for a legal basis, nil for none given."
  @spec basis(String.t() | nil) :: String.t() | nil
  def basis(b), do: @bases[b]

  @doc "What a document prints for a purpose without a legal basis picked for it."
  def open_basis,
    do: "consent where it is required, Art 6(1)(a), otherwise legitimate interests, Art 6(1)(f)"

  @doc "The activities of `env`, hidden ones too; `recipients` are the listed sub-processors."
  @spec list(struct(), Settings.t(), [map()]) :: [map()]
  def list(env, settings, recipients) do
    retention = Map.new(Retention.list(env), &{&1.data_kind, &1.days})
    pii = pii(env.project_id)

    for {k, a} <- @activities, used?(k, env, recipients) do
      key = to_string(k)

      own =
        Enum.filter(
          recipients,
          &(&1.category in (Subprocessors.infrastructure() ++ a.to) or &1.source == "manual")
        )

      %{
        key: key,
        name: a.name,
        purpose: a.purpose,
        legal_basis: basis(settings.legal_bases[key] || a.basis) || open_basis(),
        data_subjects: a.subjects,
        data: a.data <> if(k == :analytics, do: pii, else: ""),
        recipients: join(own, & &1.name),
        transfers: own |> Enum.filter(& &1.transfer) |> join(&transfer/1),
        retention: kept(a.kinds, retention)
      }
    end
    |> Overrides.apply(settings.activities, @fields, %{
      legal_basis: "not recorded",
      recipients: "none",
      transfers: "none",
      retention: "not recorded"
    })
  end

  defp transfer(e),
    do:
      "#{e.name} (#{e.country}): #{Subprocessors.safeguard(e.mechanism) || "safeguard not recorded"}"

  defp join([], _), do: "none"
  defp join(l, f), do: l |> Enum.map(f) |> Enum.uniq() |> Enum.join(", ")

  # one line per activity: the periods of its data, shortest first
  defp kept([], _), do: "as long as the agreement and the limitation periods of claims"

  defp kept(kinds, retention) do
    case for(k <- kinds, Map.has_key?(retention, k), uniq: true, do: retention[k]) do
      [] ->
        "not recorded"

      days ->
        days
        |> Enum.sort_by(&(&1 || :infinity))
        |> Enum.map_join(", ", &if(&1, do: "#{&1} days", else: "until deleted"))
    end
  end

  defp pii(project_id) do
    case Events.list_properties(project_id, %{pii: true, limit: 100}) do
      [] ->
        ""

      props ->
        "; personal properties: " <>
          Enum.map_join(
            props,
            ", ",
            &"#{&1.key} (#{if &1.pii == "drop", do: "not stored", else: "stored as a hash"})"
          )
    end
  end

  defp used?(:analytics, env, _), do: Events.list_definitions(env.project_id, %{limit: 1}) != []
  defp used?(:crashes, env, _), do: Repo.exists?(from(i in Issue, where: i.env_id == ^env.id))
  defp used?(:feedback, env, _), do: Repo.exists?(from(f in Entry, where: f.env_id == ^env.id))
  defp used?(:ai, _, recipients), do: Enum.any?(recipients, &(&1.category == "ai_provider"))

  defp used?(:messaging, _, recipients),
    do: Enum.any?(recipients, &(&1.category in ~w(messaging crm)))

  defp used?(:agreements, env, _),
    do:
      Repo.exists?(
        from(p in Party, where: p.project_id == ^env.project_id and is_nil(p.deleted_at))
      )

  defp used?(_always, _, _), do: true
end
