defmodule Ket.AI do
  @moduledoc """
  The AI proxy / gateway (04). This step holds the provider registry (R-8, 04 §4.1, §11): `Ket.AI.Providers`
  (org- and project-level providers, project overrides and disables, apiKey storage as secrets, `<slug>/<model>`
  resolution and the direct access toggle of OD-57), `Ket.AI.Provider` (the compiled form adapters take),
  `Ket.AI.Presets` (`priv/ai/presets.json`) and `Ket.AI.Probe` (the test call); the hot path (#73): `Ket.AI.Snapshot`
  (env AI snapshot, §4.3), `Ket.AI.Adapter` and its four apiType adapters (§4.2), `Ket.AI.Relay` and `Ket.AI.Conns`
  (upstream HTTP/1.1 on Mint, §3.3), `Ket.AI.Formats` (ingress parse and error envelopes), `Ket.AI.SSE.Scan` and
  `Ket.AI.Usage` (passthrough usage, §3.4, §5.5); translation (#74): `Ket.AI.IR`, `Ket.AI.Translate` (codecs per format,
  `Translate.Stream` for SSE) and `Ket.AI.ParamMatrix` (`priv/ai/param_matrix.json`, §5.3); prompt caching (#77, §8):
  `Ket.AI.PromptCache` (markers), `Ket.AI.Router.Sticky` (sticky routing), `Ket.AI.Cost` and `Ket.AI.CacheReport`
  (OpenRouter-shaped usage, cost), `Ket.AI.Adapter.Google.CacheManager` (Gemini explicit cache). The `/ai/` routes are
  `KetWeb.AI`. Ops: `ai_providers.*` and `ai_direct_models.*` (`Ket.Ops.AI.*`). Model registry (#75): `Ket.AI.Catalog`
  (shipped `priv/ai/catalog.json`, the daily OpenRouter sync `Ket.AI.Jobs.CatalogSync`, per-project overrides) and
  `Ket.AI.Aliases` (alias definitions and per-env mappings, resolved by `Ket.AI.Snapshot`); Ops `ai_aliases.*` and
  `ai_catalog.*`.
  """
  use Boundary,
    deps: [
      Ket.Egress,
      Ket.Error,
      Ket.ID,
      Ket.Repo,
      Ket.Scripts,
      Ket.Secrets,
      Ket.Tenancy,
      Ket.Types.JSON,
      Ket.Vault
    ],
    exports: [
      Adapter,
      Adapter.Google.CacheManager,
      AliasMapping,
      Aliases,
      Attempt,
      CacheReport,
      CacheReport.Stream,
      Catalog,
      CatalogEntry,
      CatalogOverride,
      Cost,
      Conns,
      DirectModel,
      Formats,
      IR,
      Jobs.CatalogSync,
      ModelAlias,
      ParamMatrix,
      Presets,
      Probe,
      Provider,
      ProviderDisable,
      PromptCache,
      ProviderRow,
      Providers,
      Redacted,
      Relay,
      Router.Sticky,
      Snapshot,
      SSE.Scan,
      Translate,
      Translate.Stream,
      Usage
    ]

  @doc false
  # Oban: the daily catalog sync (04 §6.1); the job itself checks KET_AI_CATALOG_SYNC
  def jobs, do: [crontab: [Ket.AI.Jobs.CatalogSync.cron()]]
end
