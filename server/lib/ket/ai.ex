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
  per-env mappings, resolved by `Ket.AI.Snapshot`); Ops `ai_aliases.*` and `ai_catalog.*`. Generated media (#141):
  `Ket.AI.Media` (env media settings, stored outputs, `/ai/v1/outputs`) and its daily retention job
  `Ket.AI.Jobs.PruneMedia`. Video jobs (#142): `Ket.AI.Videos` (submit acceptance, polling, terminal accounting,
  callbacks, content) over `Ket.AI.Job` rows, polled by `Ket.AI.Jobs.Video` on queue `ai_async`, resumed by
  `Ket.AI.Jobs.VideoSweep`, delivered by `Ket.AI.Jobs.VideoCallback`; Ops `ai_jobs.*`.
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
      AliasMapping,
      Aliases,
      Attempt,
      Catalog,
      CatalogEntry,
      CatalogOverride,
      Conns,
      DirectModel,
      Formats,
      Job,
      Jobs.CatalogSync,
      Jobs.PruneMedia,
      Jobs.Video,
      Jobs.VideoCallback,
      Jobs.VideoSweep,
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
      Usage,
      Videos
    ]

  @doc false
  # Oban: the daily catalog sync (04 §6.1; the job itself checks KET_AI_CATALOG_SYNC), media retention (§24.8), and
  # video jobs (§24.4): polls and callbacks on `ai_async`, the resume sweep every minute
  def jobs,
    do: [
      queues: [ai_async: 10],
      crontab: [
        Ket.AI.Jobs.CatalogSync.cron(),
        Ket.AI.Jobs.PruneMedia.cron(),
        Ket.AI.Jobs.VideoSweep.cron()
      ]
    ]
end
