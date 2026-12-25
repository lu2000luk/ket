defmodule Ket.Legal.Subprocessors do
  @moduledoc """
  The sub-processor list of legal documents (22 §13.1): what `Ket.Compliance.Subprocessors` finds for one environment
  (its own entries, its project's and the org's), with the owner's changes and manual entries
  (`Ket.Legal.Overrides`). An entry's `key` is `<category>: <name> (<host>)` as generated, so an override survives a
  new name. Left out of documents (`hidden`): what the owner hides, and by default what gets no personal data of end
  users (a source code host, an ad platform's totals). Hosts inside the install are no entry at all.

  `transfer` is true when the entry's country is outside the EEA; `missing` names what such an entry, or any other,
  still lacks for a complete record: `location` or `mechanism` (GDPR Art 30(1)(e), Art 46).
  """
  alias Ket.Compliance.Subprocessors, as: Generator
  alias Ket.Legal.{Overrides, Settings}

  @fields ~w(category name host purpose data location country mechanism dpa_url since)a
  @infrastructure ~w(infrastructure key_management)
  # they always go to somebody else: with no host, nobody could tell to whom
  @services ~w(messaging crm ai_provider ai_search)
  @eea ~w(AT BE BG HR CY CZ DK EE FI FR DE GR HU IE IT LV LT LU MT NL PL PT RO SK SI ES SE IS LI NO)
  @safeguards %{
    "adequacy" => "adequacy decision (Art 45 GDPR)",
    "sccs" => "EU Standard Contractual Clauses (Art 46(2)(c) GDPR)",
    "dpf" => "EU-US Data Privacy Framework (Art 45 GDPR)",
    "bcr" => "binding corporate rules (Art 47 GDPR)",
    "derogation" => "derogation (Art 49 GDPR)",
    "none" => "none"
  }

  @doc "The fields the owner can replace."
  def fields, do: @fields

  @doc "The categories shown as infrastructure."
  def infrastructure, do: @infrastructure

  @doc "The words for a transfer mechanism, nil for none given."
  def safeguard(mechanism), do: @safeguards[mechanism]

  @doc "The entries of `env`, hidden ones too, by category and name."
  @spec list(String.t(), struct(), Settings.t()) :: [map()]
  def list(org_id, env, settings) do
    org_id
    |> generated(env)
    |> Overrides.apply(settings.subprocessors, @fields, %{
      category: "service",
      purpose: nil,
      data: nil,
      personal: true,
      scope: env.project_id
    })
    |> Enum.map(&derive/1)
    |> Enum.sort_by(&{&1.category, &1.name, &1.key})
  end

  defp generated(org_id, env) do
    scopes = ["org", env.project_id, env.id]

    for e <- Generator.list(org_id),
        external?(e),
        e.scope |> String.split(", ") |> Enum.any?(&(&1 in scopes)) do
      e
      |> Map.drop([:region, :count])
      |> Map.merge(%{
        key: key(e),
        location: e.region,
        since: e.since && Date.to_iso8601(e.since),
        hidden: not e.personal
      })
    end
  end

  @doc "The key of a generated entry."
  def key(e), do: "#{e.category}: #{e.name}" <> if(e.host, do: " (#{e.host})", else: "")

  # a loopback address or a bare name (`postgres` in a compose file) is the install itself, and so is an entry
  # without a host, unless a vendor or a service somebody configured stands behind it. Private addresses count as
  # external: a managed database is often reached over one, and a recipient left out is worse than one to delete
  defp external?(%{host: nil} = e), do: e.country != nil or e.category in @services
  defp external?(%{host: "127." <> _}), do: false
  defp external?(%{host: host}) when host in ["::1", "host.docker.internal"], do: false
  defp external?(%{host: host}), do: String.contains?(host, [".", ":"])

  defp derive(e) do
    transfer = is_binary(e.country) and e.country not in @eea

    Map.merge(e, %{
      transfer: transfer,
      missing:
        if(is_nil(e.location) and is_nil(e.country), do: ["location"], else: []) ++
          if(transfer and e.mechanism in [nil, "none"], do: ["mechanism"], else: [])
    })
  end

  @doc "An entry as documents store and print it."
  @spec fact(map()) :: map()
  def fact(e) do
    e
    |> Map.take([:key | @fields])
    |> Map.new(fn {k, v} -> {to_string(k), v} end)
    |> Map.merge(%{
      "location" => e.location || e.country,
      "safeguard" => if(e.transfer, do: safeguard(e.mechanism) || "not recorded")
    })
  end
end
