defmodule Ket.AI do
  @moduledoc """
  The AI proxy / gateway (04). This step holds the provider registry (R-8, 04 §4.1, §11): `Ket.AI.Providers`
  (org- and project-level providers, project overrides and disables, apiKey storage as secrets, `<slug>/<model>`
  resolution and the direct access toggle of OD-57), `Ket.AI.Provider` (the compiled form adapters take),
  `Ket.AI.Presets` (`priv/ai/presets.json`) and `Ket.AI.Probe` (the test call); the hot path (#73): `Ket.AI.Snapshot`
  (env AI snapshot, §4.3), `Ket.AI.Adapter` and its four apiType adapters (§4.2), `Ket.AI.Relay` and `Ket.AI.Conns`
  (upstream HTTP/1.1 on Mint, §3.3), `Ket.AI.Formats` (ingress parse and error envelopes), `Ket.AI.SSE.Scan` and
  `Ket.AI.Usage` (passthrough usage, §3.4, §5.5). Model registry (#75): `Ket.AI.Catalog` (shipped
  `priv/ai/catalog.json`, the daily OpenRouter sync `Ket.AI.Jobs.CatalogSync`, per-project overrides) and
  `Ket.AI.Aliases` (alias definitions and per-env mappings, resolved by `Ket.AI.Snapshot`). #83: `Ket.AI.Cache`
  (exact-match response cache, §8.7), `Ket.AI.Guardrails` and `Ket.AI.Redact` (§14, §12.3), `Ket.AI.Prompts` (managed
  prompts, §15.1), `Ket.AI.Playground` (§15.2) and `Ket.AI.Text` (content strings per format); #167: `Ket.AI.SemanticCache` (§8.8) and
  `Ket.AI.Internal` (Ket's own embedding and classifier calls). The `/ai/` routes are
  `KetWeb.AI`. Ops: `ai_providers.*`, `ai_direct_models.*`, `ai_aliases.*`, `ai_catalog.*`, `ai_cache.*`,
  `ai_guardrails.*`, `ai_prompts.*`, `ai_playground.run` (`Ket.Ops.AI.*`).
  """
  use Boundary,
    deps: [
      Ket.Egress,
      Ket.Error,
      Ket.Flags,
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
      AliasMapping,
      Aliases,
      Attempt,
      Cache,
      Catalog,
      CatalogEntry,
      CatalogOverride,
      Conns,
      DirectModel,
      Formats,
      Guardrail,
      Guardrails,
      Internal,
      Jobs.CatalogSync,
      ModelAlias,
      Playground,
      Presets,
      Prompt,
      PromptLabel,
      PromptVersion,
      Prompts,
      Probe,
      Provider,
      ProviderDisable,
      ProviderRow,
      Providers,
      Redact,
      Redacted,
      Relay,
      SemanticCache,
      Snapshot,
      SSE.Scan,
      Text,
      Usage
    ]

  @doc false
  # Oban: the daily catalog sync (04 §6.1); the job itself checks KET_AI_CATALOG_SYNC
  def jobs, do: [crontab: [Ket.AI.Jobs.CatalogSync.cron()]]
end
