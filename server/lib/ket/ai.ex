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
  Conversations (#78): `Ket.AI.Conversations` (identity, shard-owned state, `ai.conversation.*` hooks, overrides),
  `Ket.AI.Conversations.Writer` (`ai_conversations` batches) and `Ket.AI.Jobs.ConversationsEnded`; Ops
  `ai_conversations.*`. #83: `Ket.AI.Cache` (exact-match response cache, §8.7), `Ket.AI.Guardrails` and
  `Ket.AI.Redact` (§14, §12.3), `Ket.AI.Prompts` (managed prompts, §15.1), `Ket.AI.Playground` (§15.2) and
  `Ket.AI.Text` (content strings per format); Ops `ai_cache.*`, `ai_guardrails.*`, `ai_prompts.*`,
  `ai_playground.run`.
  """
  use Boundary,
    deps: [
      Ket.Egress,
      Ket.Error,
      Ket.Flags,
      Ket.ID,
      Ket.Repo,
      Ket.Scripts,
      Ket.Shard,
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
      Conversation,
      Conversations,
      Conversations.Writer,
      Decide,
      DirectModel,
      Formats,
      Guardrail,
      Guardrails,
      Hooks,
      Jobs.CatalogSync,
      Jobs.ConversationsEnded,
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
      Router,
      Router.Health,
      RoutingRule,
      RoutingRules,
      Snapshot,
      SSE.Scan,
      Text,
      Usage
    ]

  @doc false
  # Oban: the daily catalog sync (04 §6.1; the job itself checks KET_AI_CATALOG_SYNC) and the idle-conversation
  # sweep that fires ai.conversation.ended (04 §9)
  def jobs,
    do: [crontab: [Ket.AI.Jobs.CatalogSync.cron(), Ket.AI.Jobs.ConversationsEnded.cron()]]
end
