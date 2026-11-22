defmodule Ket.AI do
  @moduledoc """
  The AI proxy / gateway (04). This step holds the provider registry (R-8, 04 §4.1, §11): `Ket.AI.Providers`
  (org- and project-level providers, project overrides and disables, apiKey storage as secrets, `<slug>/<model>`
  resolution and the direct access toggle of OD-57), `Ket.AI.Provider` (the compiled form adapters take),
  `Ket.AI.Presets` (`priv/ai/presets.json`) and `Ket.AI.Probe` (the test call); the hot path (#73): `Ket.AI.Snapshot`
  (env AI snapshot, §4.3), `Ket.AI.Adapter` and its four apiType adapters (§4.2), `Ket.AI.Relay` and `Ket.AI.Conns`
  (upstream HTTP/1.1 on Mint, §3.3), `Ket.AI.Formats` (ingress parse and error envelopes), `Ket.AI.SSE.Scan` and
  `Ket.AI.Usage` (passthrough usage, §3.4, §5.5). The `/ai/` routes are `KetWeb.AI`. Ops: `ai_providers.*` and
  `ai_direct_models.*` (`Ket.Ops.AI.*`). Model registry (#75): `Ket.AI.Catalog` (shipped `priv/ai/catalog.json`, the
  daily OpenRouter sync `Ket.AI.Jobs.CatalogSync`, per-project overrides) and `Ket.AI.Aliases` (alias definitions and
  per-env mappings, resolved by `Ket.AI.Snapshot`); Ops `ai_aliases.*` and `ai_catalog.*`. Smart routing (#76):
  `Ket.AI.Router` (the §7.1 pipeline, target filter and order), `Ket.AI.RoutingRules` (env rules, KEX),
  `Ket.AI.Hooks` (`ai.onRequest.initialPickModel`), `Ket.AI.Decide` (smartDecide, bridge op `ai.smart_decide`,
  `ket.auto`) and `Ket.AI.Router.Health` (breakers, EWMAs); Ops `ai_routing_rules.*` and `ai_decide.run`.
  Spend and logging (#79): `Ket.AI.Window` (R-12 windows),
  `Ket.AI.Spend` (live counters, §10.1), `Ket.AI.Cost`, `Ket.AI.Settings` (env AI settings), `Ket.AI.LogLevel`
  (§12.1), `Ket.AI.Capture` (response capture buffer), `Ket.AI.Redact` (§12.3) and `Ket.AI.Observe` (request rows,
  bodies, DSR and lifecycle; `Ket.AI.Observe.Writer`, `Ket.AI.Observe.Read`). The `/ai/` routes are `KetWeb.AI`.
  Ops: `ai_providers.*`, `ai_direct_models.*`, `ai_settings.*`, `ai_spend.*` and `ai_requests.*` (`Ket.Ops.AI.*`).
  Endpoint stats and accounting (#165): `Ket.AI.Endpoints` (`/ai/v1/models/{model}/endpoints`, `/ai/v1/generation`,
  Ops `ai_endpoints.list` and `ai_status.get`), zero-completion insurance in `Ket.AI.Cost.charge/3`, the `app`
  dimension on rows and spend counters.
  """
  use Boundary,
    deps: [
      Ket.CH,
      Ket.Egress,
      Ket.Error,
      Ket.Flags,
      Ket.ID,
      Ket.Ingest,
      Ket.Repo,
      Ket.Scripts,
      Ket.Shard,
      Ket.Secrets,
      Ket.Storage,
      Ket.Tenancy,
      Ket.Types.JSON,
      Ket.Vault
    ],
    exports: [
      Adapter,
      AliasMapping,
      Aliases,
      Attempt,
      Capture,
      Catalog,
      CatalogEntry,
      CatalogOverride,
      Conns,
      Cost,
      Decide,
      DirectModel,
      Endpoints,
      Formats,
      Hooks,
      Jobs.CatalogSync,
      Jobs.PruneBodies,
      LogLevel,
      ModelAlias,
      Observe,
      Observe.Read,
      Observe.Writer,
      Presets,
      Probe,
      Provider,
      ProviderDisable,
      ProviderRow,
      Providers,
      Redact,
      Redacted,
      Relay,
      Router,
      Router.Health,
      RoutingRule,
      RoutingRules,
      Settings,
      Snapshot,
      Spend,
      SSE.Scan,
      Usage,
      Window
    ]

  @doc false
  # Oban: the daily catalog sync (04 §6.1; the job checks KET_AI_CATALOG_SYNC) and the daily body prune (§12.2)
  def jobs, do: [crontab: [Ket.AI.Jobs.CatalogSync.cron(), Ket.AI.Jobs.PruneBodies.cron()]]
end
