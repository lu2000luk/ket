defmodule Ket.Integrations.Vendors do
  @moduledoc """
  Who is behind an integration kind (22 §13.1): what `Ket.Compliance.Subprocessors`, legal documents and the kinds
  catalog say about the company an install sends data to. Per kind: `name`, `purpose`, `data` (what personal data
  reaches it), `country` (ISO 3166-1), `location` (where it stores by default, when one answer is right), `dpa_url`,
  `mechanism` (`Ket.Compliance.Subprocessors.mechanisms/0`), `personal: false` when no personal data of end users
  reaches it (source code, campaign totals), and `hosts`: software people also run themselves is this vendor only at
  one of these domains, anywhere else the install belongs to whoever runs the host.

  A kind can bring its own (`meta/0` key `vendor`, the same map); one without either is listed by its title and host.
  Starting points from the vendors' public pages (checked 2026-12-23): an owner corrects an entry with
  `subprocessors.update_entry`. Transfers to US vendors name the Standard Contractual Clauses, which their DPAs
  include, rather than the EU-US Data Privacy Framework: that one holds only for certified companies and is under
  appeal before the Court of Justice (C-703/25 P, no judgment found on 2026-12-23).
  """
  alias Ket.Compliance.Subprocessors

  @alerts "alert titles, details and links, which can name a person"
  @telemetry "traces, logs and metrics, which can hold identifiers"
  @forms "form answers of respondents"
  @code "source code, releases and commit authors"
  @campaigns "campaign names and totals"
  @documents "agreements with the names and email addresses of their signers"
  @backups "backup files (encrypted when the plan says so)"

  @vendors %{
    "slack" => %{
      name: "Slack Technologies, LLC",
      purpose: "alert notifications",
      data: @alerts,
      country: "US",
      mechanism: "sccs",
      dpa_url: "https://slack.com/terms-of-service/data-processing"
    },
    "discord" => %{
      name: "Discord Inc.",
      purpose: "alert notifications",
      data: @alerts,
      country: "US",
      mechanism: "sccs"
    },
    "msteams" => %{
      name: "Microsoft Corporation",
      purpose: "alert notifications",
      data: @alerts,
      country: "US",
      mechanism: "sccs"
    },
    "pagerduty" => %{
      name: "PagerDuty, Inc.",
      purpose: "on-call alerting",
      data: @alerts,
      country: "US",
      mechanism: "sccs",
      dpa_url: "https://www.pagerduty.com/data-processing-addendum/"
    },
    "telegram" => %{
      name: "Telegram FZ-LLC",
      purpose: "alert notifications",
      data: @alerts,
      country: "AE"
    },
    "ntfy" => %{
      name: "ntfy.sh",
      purpose: "alert notifications",
      data: @alerts,
      country: "US",
      hosts: ~w(ntfy.sh)
    },
    "matrix" => %{
      name: "The Matrix.org Foundation C.I.C.",
      purpose: "alert notifications",
      data: @alerts,
      country: "GB",
      mechanism: "adequacy",
      hosts: ~w(matrix.org)
    },
    "grafana_irm" => %{
      name: "Grafana Labs",
      purpose: "on-call alerting",
      data: @alerts,
      country: "US",
      mechanism: "sccs",
      hosts: ~w(grafana.net grafana.com)
    },
    "grafana" => %{
      name: "Grafana Labs",
      purpose: "dashboards and annotations",
      data: @telemetry,
      country: "US",
      mechanism: "sccs",
      hosts: ~w(grafana.net grafana.com)
    },
    "loki" => %{
      name: "Grafana Labs",
      purpose: "logs",
      data: @telemetry,
      country: "US",
      mechanism: "sccs",
      hosts: ~w(grafana.net grafana.com)
    },
    "tempo" => %{
      name: "Grafana Labs",
      purpose: "traces",
      data: @telemetry,
      country: "US",
      mechanism: "sccs",
      hosts: ~w(grafana.net grafana.com)
    },
    "prometheus" => %{
      name: "Grafana Labs",
      purpose: "metrics",
      data: @telemetry,
      country: "US",
      mechanism: "sccs",
      hosts: ~w(grafana.net grafana.com)
    },
    "openobserve" => %{
      name: "Zinc Labs, Inc. (OpenObserve)",
      purpose: "observability",
      data: @telemetry,
      country: "US",
      mechanism: "sccs",
      dpa_url: "https://openobserve.ai/legal/dpa/",
      hosts: ~w(openobserve.ai)
    },
    "signoz" => %{
      name: "SigNoz Inc.",
      purpose: "observability",
      data: @telemetry,
      country: "US",
      mechanism: "sccs",
      hosts: ~w(signoz.cloud signoz.io)
    },
    "uptrace" => %{
      name: "Uptrace",
      purpose: "observability",
      data: @telemetry,
      country: "EE",
      dpa_url: "https://uptrace.dev/dpa",
      hosts: ~w(uptrace.dev)
    },
    "hyperdx" => %{
      name: "ClickHouse, Inc. (HyperDX)",
      purpose: "observability",
      data: @telemetry,
      country: "US",
      mechanism: "sccs",
      hosts: ~w(hyperdx.io clickhouse.cloud)
    },
    "otel_clickhouse" => %{
      name: "ClickHouse, Inc.",
      purpose: "observability storage",
      data: @telemetry,
      country: "US",
      mechanism: "sccs",
      hosts: ~w(clickhouse.cloud)
    },
    "elastic_apm" => %{
      name: "Elasticsearch, Inc.",
      purpose: "observability",
      data: @telemetry,
      country: "US",
      mechanism: "sccs",
      hosts: ~w(elastic.co elastic-cloud.com found.io)
    },
    "sentry" => %{
      name: "Functional Software, Inc. (Sentry)",
      purpose: "crash reports",
      data: "crash reports with user ids and IP addresses",
      country: "US",
      mechanism: "sccs",
      dpa_url: "https://sentry.io/legal/dpa/",
      hosts: ~w(sentry.io)
    },
    "posthog" => %{
      name: "PostHog, Inc.",
      purpose: "product analytics import",
      data: "usage events and person properties",
      country: "US",
      mechanism: "sccs",
      dpa_url: "https://posthog.com/dpa",
      hosts: ~w(posthog.com)
    },
    "railway" => %{
      name: "Railway Corporation",
      purpose: "hosting of the services it runs",
      data: "everything the hosted services process",
      country: "US",
      mechanism: "sccs",
      dpa_url: "https://railway.com/legal/dpa"
    },
    "cloudflare" => %{
      name: "Cloudflare, Inc.",
      purpose: "content delivery, Workers and their telemetry",
      data: "IP addresses, request data and worker telemetry",
      country: "US",
      mechanism: "sccs",
      dpa_url: "https://www.cloudflare.com/cloudflare-customer-dpa/"
    },
    "s3" => %{
      name: "Amazon Web Services, Inc.",
      purpose: "backup storage",
      data: @backups,
      country: "US",
      mechanism: "sccs",
      dpa_url: "https://aws.amazon.com/compliance/gdpr-center/",
      hosts: ~w(amazonaws.com)
    },
    "r2" => %{
      name: "Cloudflare, Inc.",
      purpose: "backup storage",
      data: @backups,
      country: "US",
      mechanism: "sccs",
      dpa_url: "https://www.cloudflare.com/cloudflare-customer-dpa/"
    },
    "hf_bucket" => %{
      name: "Hugging Face, Inc.",
      purpose: "backup storage",
      data: @backups,
      country: "US",
      mechanism: "sccs",
      dpa_url: "https://huggingface.co/DPA"
    },
    "google_ads" => %{
      name: "Google LLC",
      purpose: "ad spend reports",
      data: @campaigns,
      country: "US",
      mechanism: "sccs",
      dpa_url: "https://business.safety.google/adsprocessorterms/",
      personal: false
    },
    "meta_ads" => %{
      name: "Meta Platforms, Inc.",
      purpose: "ad spend reports",
      data: @campaigns,
      country: "US",
      mechanism: "sccs",
      dpa_url: "https://www.facebook.com/legal/terms/dataprocessing",
      personal: false
    },
    "linkedin_ads" => %{
      name: "LinkedIn Corporation",
      purpose: "ad spend reports",
      data: @campaigns,
      country: "US",
      mechanism: "sccs",
      dpa_url: "https://www.linkedin.com/legal/l/dpa",
      personal: false
    },
    "google_forms" => %{
      name: "Google LLC",
      purpose: "forms and surveys",
      data: @forms,
      country: "US",
      mechanism: "sccs",
      dpa_url: "https://cloud.google.com/terms/data-processing-addendum"
    },
    "typeform" => %{
      name: "TYPEFORM SL",
      purpose: "forms and surveys",
      data: @forms,
      country: "ES"
    },
    "tally" => %{
      name: "Tally BV",
      purpose: "forms and surveys",
      data: @forms,
      country: "BE",
      dpa_url: "https://tally.so/help/data-processing-agreement"
    },
    "jotform" => %{
      name: "Jotform Inc.",
      purpose: "forms and surveys",
      data: @forms,
      country: "US",
      mechanism: "sccs",
      dpa_url: "https://www.jotform.com/dpa/"
    },
    "surveymonkey" => %{
      name: "SurveyMonkey Inc.",
      purpose: "forms and surveys",
      data: @forms,
      country: "US",
      mechanism: "sccs",
      dpa_url: "https://www.surveymonkey.com/mp/legal/data-processing-agreement/"
    },
    "formbricks" => %{
      name: "Formbricks GmbH",
      purpose: "forms and surveys",
      data: @forms,
      country: "DE",
      dpa_url: "https://formbricks.com/dpa",
      hosts: ~w(formbricks.com)
    },
    "limesurvey" => %{
      name: "LimeSurvey GmbH",
      purpose: "forms and surveys",
      data: @forms,
      country: "DE",
      hosts: ~w(limesurvey.net limesurvey.org)
    },
    "fillout" => %{
      name: "Fillout",
      purpose: "forms and surveys",
      data: @forms,
      country: "US",
      mechanism: "sccs"
    },
    "github" => %{
      name: "GitHub, Inc.",
      purpose: "source code hosting",
      data: @code,
      country: "US",
      mechanism: "sccs",
      hosts: ~w(github.com ghe.com),
      personal: false
    },
    "gitlab" => %{
      name: "GitLab Inc.",
      purpose: "source code hosting",
      data: @code,
      country: "US",
      mechanism: "sccs",
      hosts: ~w(gitlab.com),
      personal: false
    },
    "bitbucket" => %{
      name: "Atlassian Pty Ltd",
      purpose: "source code hosting",
      data: @code,
      country: "AU",
      mechanism: "sccs",
      dpa_url: "https://www.atlassian.com/legal/data-processing-addendum",
      personal: false
    },
    "gitea" => %{
      name: "CommitGo, Inc. (Gitea)",
      purpose: "source code hosting",
      data: @code,
      country: "US",
      mechanism: "sccs",
      hosts: ~w(gitea.com gitea.cloud),
      personal: false
    },
    "forgejo" => %{
      name: "Codeberg e.V.",
      purpose: "source code hosting",
      data: @code,
      country: "DE",
      hosts: ~w(codeberg.org),
      personal: false
    },
    "n8n" => %{
      name: "n8n GmbH",
      purpose: "automation",
      data: "the fields of the events its workflows receive",
      country: "DE",
      dpa_url: "https://n8n.io/legal/data-processing-agreement/",
      hosts: ~w(n8n.cloud)
    },
    "activepieces" => %{
      name: "Activepieces Inc.",
      purpose: "automation",
      data: "the fields of the events its flows receive",
      country: "US",
      mechanism: "sccs",
      hosts: ~w(activepieces.com)
    },
    "windmill" => %{
      name: "Windmill Labs, Inc.",
      purpose: "automation",
      data: "the fields of the events its scripts receive",
      country: "US",
      mechanism: "sccs",
      hosts: ~w(windmill.dev)
    },
    "docusign" => %{
      name: "Docusign, Inc.",
      purpose: "electronic signatures",
      data: @documents,
      country: "US",
      mechanism: "sccs"
    },
    "dropbox_sign" => %{
      name: "Dropbox, Inc.",
      purpose: "electronic signatures",
      data: @documents,
      country: "US",
      mechanism: "sccs"
    }
  }

  # what an install without vendor metadata is, by the category of its kind: `{purpose, data, personal data?}`
  @own %{
    "notifications" => {"alert notifications", @alerts, true},
    "automation" => {"automation", "the fields of the events it receives", true},
    "observability" => {"observability", @telemetry, true},
    "forms" => {"forms and surveys", @forms, true},
    "backups" => {"backup storage", @backups, true},
    "crashes" => {"crash reports", "crash reports with user ids and IP addresses", true},
    "esign" => {"electronic signatures", @documents, true},
    "forges" => {"source code hosting", @code, false},
    "status" => {"uptime monitoring", "none", false}
  }

  # settings that hold the address of an install, in this order
  @address ~w(url base_url api_url endpoint host)

  @doc "The kinds with shipped metadata."
  @spec kinds() :: [String.t()]
  def kinds, do: Map.keys(@vendors)

  @doc "The vendor of `kind` whose module says `meta`, or nil."
  @spec of(String.t(), map()) :: map() | nil
  def of(kind, meta), do: meta[:vendor] || @vendors[kind]

  @doc "The host of an install's settings, nil when its kind has a fixed address."
  @spec host(map()) :: String.t() | nil
  def host(config) do
    Enum.find_value(@address, fn k ->
      if is_binary(config[k]), do: Subprocessors.host(config[k])
    end)
  end

  @doc """
  What to say about an install of `kind` with `meta` and `config`: `%{name, purpose, data, host, opts}` with the `opts`
  of `Ket.Compliance.Subprocessors.entry/7`.
  """
  @spec describe(String.t(), map(), map()) :: map()
  def describe(kind, meta, config) do
    host = host(config)
    vendor = of(kind, meta)

    if vendor &&
         (vendor[:hosts] == nil or
            Subprocessors.by_host(Enum.map(vendor.hosts, &{&1, true}), host)) do
      opts = Subprocessors.vendor_opts(vendor)
      region = config["region"] || config["jurisdiction"]

      %{
        name: vendor.name,
        purpose: vendor.purpose,
        data: vendor.data,
        host: host,
        opts: if(is_binary(region), do: Keyword.put(opts, :region, region), else: opts)
      }
    else
      {purpose, data, personal} =
        Map.get(
          @own,
          to_string(meta.category),
          {meta.title, "the data the integration exchanges", true}
        )

      %{
        name: meta.title,
        purpose: purpose,
        data: data,
        host: host,
        opts: [personal: personal, region: config["region"]]
      }
    end
  end
end
