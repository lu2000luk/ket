defmodule Ket.Compliance.Subprocessors do
  @moduledoc """
  The subprocessor list generator (06 §5.1, §5.13; Op `compliance.subprocessors`): every third party (or piece of
  infrastructure) an install sends data to, read from the install's own configuration so the list cannot drift.

  Sources: the app database, ClickHouse and Valkey hosts from the boot config, object storage, the KMS, the mail
  server (`KET_SMTP_URL`), outbound webhook endpoints, export destinations and audit sinks of the org, and plugin
  sources of contexts that depend on `Ket.Compliance`: AI and search providers (`Ket.AI.ComplianceSource`),
  integration installs with their vendor metadata (`Ket.Integrations.ComplianceSource`), message channels
  (`Ket.Messaging.ComplianceSource`) and CRM destinations (`Ket.Messaging.Sync.ComplianceSource`), listed by module
  name and called through the `Source` behaviour (the plugin direction of `Ket.Compliance.DSR.Registry`).

  Each entry: `category`, `name`, `host` (nil when local), `purpose`, `data` (what personal data reaches it),
  `region` (when configured), `scope` (`org`, a `prj_` or an `env_` id) and `count` (configured items folded into
  the entry: entries with the same category, name and host are merged), and what a legal document adds (22 §13.1):
  `country` (ISO 3166-1), `mechanism` (`mechanisms/0`: what covers a transfer to it), `dpa_url`, `since` (the first
  configured item) and `personal` (false: no personal data of end users reaches it). Never a credential or a URL path.
  """
  import Ecto.Query, only: [from: 2]

  alias Ket.Repo

  defmodule Source do
    @moduledoc "A plugin source of subprocessor entries (see `Ket.Compliance.Subprocessors`)."
    @callback subprocessors(org_id :: String.t()) :: [map()]
  end

  @plugins [
    Ket.AI.ComplianceSource,
    Ket.Integrations.ComplianceSource,
    Ket.Messaging.ComplianceSource,
    Ket.Messaging.Sync.ComplianceSource
  ]
  @mechanisms ~w(adequacy sccs dpf bcr derogation none)

  @doc """
  The transfer mechanisms of GDPR Chapter V an entry may name: adequacy decision, Standard Contractual Clauses, EU-US
  Data Privacy Framework, binding corporate rules, a derogation (Art 49), none.
  """
  def mechanisms, do: @mechanisms

  @doc "The subprocessor entries of `org_id`, sorted by category then name."
  @spec list(String.t()) :: [map()]
  def list(org_id) do
    plugins = Application.get_env(:ket, __MODULE__, [])[:plugins] || @plugins

    (infrastructure() ++
       webhooks(org_id) ++
       destinations(org_id) ++
       audit_sinks(org_id) ++ Enum.flat_map(plugins, & &1.subprocessors(org_id)))
    |> Enum.group_by(&{&1.category, &1.name, &1.host})
    |> Enum.map(fn {_, [first | _] = es} ->
      first
      |> Map.put(:count, es |> Enum.map(&Map.get(&1, :count, 1)) |> Enum.sum())
      |> Map.put(:since, es |> Enum.map(& &1[:since]) |> Enum.reject(&is_nil/1) |> first_date())
      |> Map.put(
        :scope,
        es |> Enum.map(& &1.scope) |> Enum.uniq() |> Enum.sort() |> Enum.join(", ")
      )
    end)
    |> Enum.sort_by(&{&1.category, &1.name, &1.host || ""})
  end

  @doc "An entry (`Source` implementations build theirs with it). `url` gives the host; its path is dropped."
  @spec entry(
          String.t(),
          String.t(),
          String.t() | nil,
          String.t(),
          String.t(),
          String.t(),
          keyword()
        ) :: map()
  def entry(category, name, url, purpose, data, scope, opts \\ []) do
    %{
      category: category,
      name: name,
      host: host(url),
      purpose: purpose,
      data: data,
      region: opts[:region],
      country: opts[:country],
      mechanism: opts[:mechanism],
      dpa_url: opts[:dpa_url],
      since: day(opts[:since]),
      personal: Keyword.get(opts, :personal, true),
      scope: scope,
      count: 1
    }
  end

  @doc "`opts` of `entry/7` from vendor metadata (`country`, `location`, `dpa_url`, `mechanism`, `personal`)."
  @spec vendor_opts(map() | nil) :: keyword()
  def vendor_opts(nil), do: []

  def vendor_opts(v),
    do: [
      region: v[:location],
      country: v[:country],
      dpa_url: v[:dpa_url],
      mechanism: v[:mechanism],
      personal: Map.get(v, :personal, true)
    ]

  @doc "The vendor of `host` in `[{domain, vendor}]`: the domain itself or a name under it."
  @spec by_host([{String.t(), term()}], String.t() | nil) :: term() | nil
  def by_host(_vendors, nil), do: nil

  def by_host(vendors, host) do
    Enum.find_value(vendors, fn {domain, vendor} ->
      if host == domain or String.ends_with?(host, "." <> domain), do: vendor
    end)
  end

  defp day(%DateTime{} = at), do: DateTime.to_date(at)
  defp day(at), do: at

  defp first_date([]), do: nil
  defp first_date(days), do: Enum.min(days, Date)

  @doc "The host of a URL (or of a bare host name), nil for none or a local file URL."
  @spec host(String.t() | nil) :: String.t() | nil
  def host(nil), do: nil

  def host(url) when is_binary(url) do
    case URI.parse(url) do
      %URI{scheme: "file"} -> nil
      %URI{host: h} when is_binary(h) and h != "" -> String.downcase(h)
      %URI{scheme: nil, path: p} when is_binary(p) and p != "" -> p |> String.split("/") |> hd()
      _ -> nil
    end
  end

  defp local(c) when c in ["infrastructure", "key_management"], do: "in the install"
  defp local(_), do: "host not configured"

  @doc "The list as markdown, for the self-hoster's own notice."
  @spec markdown([map()], String.t()) :: String.t()
  def markdown(entries, org_name \\ "") do
    rows =
      for e <- entries do
        "| #{e.category} | #{cell(e.name)} | #{cell(e.host || local(e.category))} | #{cell(e.region || "")} | " <>
          "#{cell(e.purpose)} | #{cell(e.data)} | #{e.count} |"
      end

    """
    # Subprocessors#{if org_name != "", do: " of " <> org_name}

    Generated by Ket on #{Date.to_iso8601(Date.utc_today())} from the install's configuration (Op
    `compliance.subprocessors`). Review each entry: hosts you run yourself are infrastructure, not subprocessors.

    | Category | Name | Host | Region | Purpose | Personal data | Configured |
    |---|---|---|---|---|---|---|
    #{Enum.join(rows, "\n")}
    """
  end

  defp cell(v), do: v |> to_string() |> String.replace(~r/[|\r\n]/, " ")

  # --- sources ------------------------------------------------------------------------------------------------

  defp infrastructure do
    boot = Application.get_env(:ket, :boot, [])

    dbs =
      for {key, name, purpose} <- [
            {:app_db_url, "App database",
             "configuration, people, crash issues, feedback, DSR records"},
            {:ch_url, "ClickHouse", "events, sessions, crash occurrences, AI request logs"},
            {:valkey_url, "Valkey", "caches and rate-limit counters"}
          ],
          url = boot[key],
          is_binary(url),
          do: entry("infrastructure", name, url, purpose, "all collected personal data", "org")

    storage =
      entry(
        "infrastructure",
        "Object storage",
        boot[:storage_url] || "file:///var/lib/ket/objects",
        "attachments, crash dumps, exports, AI bodies",
        "content and attachments (sealed per environment)",
        "org"
      )

    dbs ++ [storage] ++ kms() ++ smtp(boot[:smtp_url])
  end

  defp smtp(url) when is_binary(url) and url != "" do
    [
      entry(
        "email",
        "Mail server",
        url,
        "delivery of alerts and transactional email",
        "email addresses and message text",
        "org"
      )
    ]
  end

  defp smtp(_), do: []

  defp kms do
    case Ket.Vault.kms() do
      %{provider: p, base: base} ->
        [
          entry(
            "key_management",
            "KMS (#{p})",
            base,
            "wraps the data and secret keys",
            "none (key material only)",
            "org"
          )
        ]

      nil ->
        []
    end
  end

  defp webhooks(org_id) do
    for e <-
          Repo.all(
            from(e in Ket.Webhooks.Endpoint, where: e.org_id == ^org_id and is_nil(e.deleted_at))
          ),
        do:
          entry(
            "webhook",
            "Webhook endpoint",
            e.url,
            "event notifications (#{Enum.join(e.events || [], ", ")})",
            "identifiers and payloads of the subscribed events",
            e.env_id || "org",
            since: e.inserted_at
          )
  end

  defp destinations(org_id) do
    for d <-
          Repo.all(
            from(d in Ket.Pipelines.Destination,
              where: d.org_id == ^org_id and is_nil(d.deleted_at)
            )
          ),
        do:
          entry(
            "export_destination",
            "Export destination (#{d.kind})",
            d.url,
            "scheduled data exports",
            "exported tables (#{Enum.join(d.tables || [], ", ")})",
            d.env_id,
            region: d.region,
            since: d.inserted_at
          )
  end

  defp audit_sinks(org_id) do
    for s <-
          Repo.all(from(s in Ket.Audit.Sink, where: s.org_id == ^org_id and is_nil(s.deleted_at))),
        do:
          entry(
            "audit_sink",
            "Audit sink (#{s.kind})",
            s.config["url"] || s.config["host"],
            "audit log streaming",
            "member e-mails, IP addresses and user agents of audited calls",
            "org",
            region: s.config["region"],
            since: s.inserted_at
          )
  end
end
