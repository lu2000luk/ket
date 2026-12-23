defmodule Ket.Integrations.Kinds do
  @moduledoc """
  The kinds catalog (12 §2.3): every `Ket.Integrations.Kind` module Ket ships, by key. Later rows add theirs here
  (#232 alert channels, #233 script sources, #238 OTLP export, #239 Grafana, #241 Prometheus/Loki/Tempo data sources,
  #397 Jaeger/Zipkin observability kinds, #398 the open-source ones: OpenObserve, SigNoz, Uptrace, HyperDX,
  ClickHouse with the Collector's schema and Elastic APM, #399 the SaaS ones: Datadog, Honeycomb, New Relic, Axiom,
  Grafana Cloud, Dynatrace and Better Stack, #242 Cap, #243 to #245 analytics imports,
  #247 Uptime Kuma and the Alertmanager receiver, R-31 backup targets, R-32 forges and form platforms (`google_forms`, `typeform`, `tally`, `jotform`, `surveymonkey`,
  `formbricks`, `limesurvey`, `fillout`, `form_webhook`),
  R-41 ad spend: `google_ads`, `meta_ads`, `linkedin_ads`, and e-signature: `docusign`, `dropbox_sign`, `documenso`,
  `opensign`; R-46 `railway`; R-47 `cloudflare`). `config :ket, Ket.Integrations,
  kinds: %{"key" => Module}` adds kinds (tests).
  """
  alias Ket.Integrations.Kinds.{
    BackupTargets,
    Channels,
    DataSources,
    ESign,
    Forms,
    ScriptJob,
    ScriptSources
  }

  alias Ket.Integrations.{Obs, Vendors}

  @builtin %{
    "discord" => Channels.Discord,
    "slack" => Channels.Slack,
    "msteams" => Channels.MSTeams,
    "email" => Channels.Email,
    "webhook" => Channels.Webhook,
    "pagerduty" => Channels.PagerDuty,
    "ntfy" => Channels.Ntfy,
    "gotify" => Channels.Gotify,
    "matrix" => Channels.Matrix,
    "mattermost" => Channels.Mattermost,
    "telegram" => Channels.Telegram,
    "grafana_irm" => Channels.GrafanaIRM,
    "alertmanager" => Channels.Alertmanager,
    "script_job" => ScriptJob,
    # 12 §5: external script sources (#233)
    "n8n" => ScriptSources.N8n,
    "node_red" => ScriptSources.NodeRed,
    "activepieces" => ScriptSources.Activepieces,
    "windmill" => ScriptSources.Windmill,
    "workflow" => ScriptSources.Workflow,
    "otlp" => Ket.Integrations.Kinds.Otlp,
    "grafana" => Ket.Integrations.Kinds.Grafana,
    "prometheus" => DataSources.Prometheus,
    "loki" => DataSources.Loki,
    "tempo" => DataSources.Tempo,
    "jaeger" => Obs.Jaeger,
    "zipkin" => Obs.Zipkin,
    "openobserve" => Obs.OpenObserve,
    "signoz" => Obs.SigNoz,
    "uptrace" => Obs.Uptrace,
    "hyperdx" => Obs.HyperDX,
    "otel_clickhouse" => Obs.OtelClickHouse,
    "elastic_apm" => Obs.ElasticAPM,
    "datadog" => Obs.Datadog,
    "honeycomb" => Obs.Honeycomb,
    "newrelic" => Obs.NewRelic,
    "axiom" => Obs.Axiom,
    "grafana_cloud" => Obs.GrafanaCloud,
    "dynatrace" => Obs.Dynatrace,
    "betterstack" => Obs.BetterStack,
    "posthog" => Ket.Integrations.Kinds.PostHog,
    "cap" => Ket.Integrations.Kinds.Cap,
    "uptime_kuma" => Ket.Integrations.Kinds.UptimeKuma,
    "alertmanager_receiver" => Ket.Integrations.Kinds.AlertmanagerReceiver,
    "umami" => Ket.Integrations.Kinds.Umami,
    "matomo" => Ket.Integrations.Kinds.Matomo,
    "plausible" => Ket.Integrations.Kinds.Plausible,
    "s3" => BackupTargets.S3,
    "r2" => BackupTargets.R2,
    "hf_bucket" => BackupTargets.HFBucket,
    "google_ads" => Ket.Integrations.Kinds.AdSpend.Google,
    "meta_ads" => Ket.Integrations.Kinds.AdSpend.Meta,
    "linkedin_ads" => Ket.Integrations.Kinds.AdSpend.LinkedIn,
    # R-46: the module lives in the Ket.Railway context (a bare module reference, not a call)
    "railway" => Ket.Railway.Kind,
    # R-40: another Ket instance; the module lives in the Ket.Peering context, likewise
    "ket" => Ket.Peering.Kind,
    # R-47 (28 §7): lives in the Ket.Cloudflare context, the same way
    "cloudflare" => Ket.Cloudflare.Kind,
    # crash imports live in Ket.Crashes (it depends on this context; a module name is not a call)
    "sentry" => Ket.Crashes.Imports.Sentry,
    "glitchtip" => Ket.Crashes.Imports.GlitchTip,
    # R-32 (14 Part B): the form platforms, `survey_source` (`Ket.Integrations.Forms`)
    "google_forms" => Forms.GoogleForms,
    "typeform" => Forms.Typeform,
    "tally" => Forms.Tally,
    "jotform" => Forms.Jotform,
    "surveymonkey" => Forms.SurveyMonkey,
    "formbricks" => Forms.Formbricks,
    "limesurvey" => Forms.LimeSurvey,
    "fillout" => Forms.Fillout,
    "form_webhook" => Forms.FormWebhook,
    # 22 §15 (#427): e-signature vendors, `esign` (`Ket.Integrations.ESign`)
    "docusign" => ESign.DocuSign,
    "dropbox_sign" => ESign.DropboxSign,
    "documenso" => ESign.Documenso,
    "opensign" => ESign.OpenSign,
    # R-32 forges: the clients live in Ket.Forges (14 §4), which depends on this context; a kind is a module name
    "github" => Ket.Forges.GitHub,
    "gitlab" => Ket.Forges.GitLab,
    "bitbucket" => Ket.Forges.Bitbucket,
    "bitbucket_dc" => Ket.Forges.BitbucketDC,
    "gitea" => Ket.Forges.Gitea,
    "forgejo" => Ket.Forges.Forgejo
  }

  @doc "Every kind: key → module."
  @spec all() :: %{String.t() => module()}
  def all,
    do:
      Map.merge(
        @builtin,
        Keyword.get(Application.get_env(:ket, Ket.Integrations, []), :kinds, %{})
      )

  @doc "The module of kind `key`, or `invalid_input`."
  @spec fetch(term()) :: {:ok, module()} | {:error, Ket.Error.t()}
  def fetch(key) do
    case Map.fetch(all(), key) do
      {:ok, mod} ->
        {:ok, mod}

      :error ->
        {:error,
         Ket.Error.new(:invalid_input, "unknown integration kind #{inspect(key)}", %{
           reason: "unknown_kind"
         })}
    end
  end

  @doc "One catalog entry: key, title, category, description, capabilities, config schema, inbound scheme, vendor, docs."
  @spec describe(String.t(), module()) :: map()
  def describe(key, mod) do
    meta = mod.meta()
    inbound = meta[:inbound]

    %{
      kind: key,
      title: meta.title,
      category: to_string(meta.category),
      description: meta[:description],
      capabilities: mod.capabilities(),
      config_schema: mod.config_schema(),
      inbound: inbound && to_string(inbound[:scheme]),
      testable: true,
      syncs: function_exported?(mod, :sync, 3),
      queries: function_exported?(mod, :query, 3),
      matrix: if(Obs.kind?(mod), do: mod.matrix()),
      vendor: key |> Vendors.of(meta) |> vendor(),
      docs: meta[:docs]
    }
  end

  defp vendor(nil), do: nil

  defp vendor(v),
    do:
      Map.merge(
        %{country: nil, location: nil, mechanism: nil, dpa_url: nil, hosts: [], personal: true},
        v
      )

  @doc "The catalog, sorted by category then title."
  @spec catalog() :: [map()]
  def catalog do
    all()
    |> Enum.map(fn {k, m} -> Code.ensure_loaded!(m) && describe(k, m) end)
    |> Enum.sort_by(&{&1.category, &1.title})
  end
end
