defmodule Ket.AI do
  @moduledoc """
  The AI proxy / gateway (04). This step holds the provider registry (R-8, 04 §4.1, §11): `Ket.AI.Providers`
  (org- and project-level providers, project overrides and disables, apiKey storage as secrets, `<slug>/<model>`
  resolution and the direct access toggle of OD-57), `Ket.AI.Provider` (the compiled form adapters take),
  `Ket.AI.Presets` (`priv/ai/presets.json`) and `Ket.AI.Probe` (the test call); the hot path (#73): `Ket.AI.Snapshot`
  (env AI snapshot, §4.3), `Ket.AI.Adapter` and its four apiType adapters (§4.2), `Ket.AI.Relay` and `Ket.AI.Conns`
  (upstream HTTP/1.1 on Mint, §3.3), `Ket.AI.Formats` (ingress parse and error envelopes), `Ket.AI.SSE.Scan` and
  `Ket.AI.Usage` (passthrough usage, §3.4, §5.5); translation (#74): `Ket.AI.IR`, `Ket.AI.Translate` (codecs per
  format, `Translate.Stream` for SSE) and `Ket.AI.ParamMatrix` (`priv/ai/param_matrix.json`, §5.3). The `/ai/` routes
  are `KetWeb.AI`. Ops: `ai_providers.*` and `ai_direct_models.*` (`Ket.Ops.AI.*`). Model registry (#75):
  `Ket.AI.Catalog` (shipped `priv/ai/catalog.json`, the daily OpenRouter sync `Ket.AI.Jobs.CatalogSync`, per-project
  overrides) and `Ket.AI.Aliases` (alias definitions and per-env mappings, resolved by `Ket.AI.Snapshot`); Ops
  `ai_aliases.*` and `ai_catalog.*`. Plugins (#163, §25.2): `Ket.AI.Plugins` (`web`, `file-parser`,
  `response-healing`), `Ket.AI.Search` (search providers, Ops `ai_search_providers.*`) and the `file-parser` cache
  (`Ket.AI.FileParse`, pruned by `Ket.AI.Jobs.FileParsePrune`).
  """
  use Boundary,
    deps: [
      Ket.Egress,
      Ket.Error,
      Ket.Flags,
      Ket.ID,
      Ket.Native,
      Ket.Repo,
      Ket.Scripts,
      Ket.Secrets,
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
      FileParse,
      Formats,
      IR,
      IR.Request,
      Jobs.CatalogSync,
      Jobs.FileParsePrune,
      ModelAlias,
      ParamMatrix,
      Plugins,
      Plugins.Healing,
      Plugins.Web,
      Presets,
      Probe,
      Provider,
      ProviderDisable,
      ProviderRow,
      Providers,
      Redacted,
      Relay,
      Search,
      SearchProvider,
      Snapshot,
      SSE.Scan,
      Translate,
      Translate.Stream,
      Usage
    ]

  @doc false
  # Oban: the daily catalog sync (04 §6.1; the job itself checks KET_AI_CATALOG_SYNC) and the file-parser cache prune
  def jobs, do: [crontab: [Ket.AI.Jobs.CatalogSync.cron(), Ket.AI.Jobs.FileParsePrune.cron()]]
end
