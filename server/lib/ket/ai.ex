defmodule Ket.AI do
  @moduledoc """
  The AI proxy / gateway (04). This step holds the provider registry (R-8, 04 §4.1, §11): `Ket.AI.Providers`
  (org- and project-level providers, project overrides and disables, apiKey storage as secrets, `<slug>/<model>`
  resolution and the direct access toggle of OD-57), `Ket.AI.Provider` (the compiled form adapters take),
  `Ket.AI.Presets` (`priv/ai/presets.json`) and `Ket.AI.Probe` (the test call); the hot path (#73): `Ket.AI.Snapshot`
  (env AI snapshot, §4.3), `Ket.AI.Adapter` and its four apiType adapters (§4.2), `Ket.AI.Relay` and `Ket.AI.Conns`
  (upstream HTTP/1.1 on Mint, §3.3), `Ket.AI.Formats` (ingress parse and error envelopes), `Ket.AI.SSE.Scan` and
  `Ket.AI.Usage` (passthrough usage, §3.4, §5.5); `Ket.AI.Adapter.Custom` (the `custom` apiType's conversion
  scripts, §4.4, #139). The `/ai/` routes are `KetWeb.AI`. Ops: `ai_providers.*` (with `ai_providers.simulate_convert`, the
  custom dry run) and
  `ai_direct_models.*` (`Ket.Ops.AI.*`). Model registry (#75): `Ket.AI.Catalog` (shipped `priv/ai/catalog.json`, the
  daily OpenRouter sync `Ket.AI.Jobs.CatalogSync`, per-project overrides) and `Ket.AI.Aliases` (alias definitions and
  per-env mappings, resolved by `Ket.AI.Snapshot`); Ops `ai_aliases.*` and `ai_catalog.*`. Generated media (#141):
  `Ket.AI.Media` (env media settings, stored outputs, `/ai/v1/outputs`) and its daily retention job
  `Ket.AI.Jobs.PruneMedia`. Files and batches (#166): `Ket.AI.Files` (`ai_files`, `Ket.AI.Jobs.PruneFiles`) and
  `Ket.AI.Batches` (`ai_batches`, native through `Ket.AI.Batches.Upstream` or emulated, `Ket.AI.Jobs.Batch`); Ops
  `ai_files.*` and `ai_batches.*`.
  """
  use Boundary,
    deps: [
      Ket.Egress,
      Ket.Error,
      Ket.ID,
      Ket.Repo,
      Ket.Scripts,
      Ket.Secrets,
      Ket.Storage,
      Ket.Tenancy,
      Ket.Types.JSON,
      Ket.Vault
    ],
    exports: [
      Adapter,
      Adapter.Custom,
      AliasMapping,
      Aliases,
      Attempt,
      Audio,
      Batch,
      Batches,
      Catalog,
      CatalogEntry,
      CatalogOverride,
      Conns,
      DirectModel,
      Files,
      Formats,
      Jobs.Batch,
      Jobs.CatalogSync,
      Jobs.PruneFiles,
      Jobs.PruneMedia,
      Media,
      ModelAlias,
      Presets,
      Probe,
      Provider,
      ProviderDisable,
      ProviderRow,
      Providers,
      Redacted,
      Relay,
      Snapshot,
      SSE.Scan,
      StoredFile,
      Usage
    ]

  @doc false
  # Oban: the daily catalog sync (04 §6.1; the job itself checks KET_AI_CATALOG_SYNC), media retention (§24.8),
  # file retention and the batch workers on `ai_async` (§25.6)
  def jobs,
    do: [
      queues: [ai_async: 10],
      crontab: [
        Ket.AI.Jobs.CatalogSync.cron(),
        Ket.AI.Jobs.PruneMedia.cron(),
        Ket.AI.Jobs.PruneFiles.cron()
      ]
    ]
end
