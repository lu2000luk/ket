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
  `ai_conversations.*`. Satisfaction (#81): `Ket.AI.Satisfaction` (features, `heuristic-1`, scoring, option mapping),
  `Ket.AI.Satisfaction.Estimator` (provisional / final / updated), `.Writer` (request side), `.Store` (CH),
  `.Learn` (learned model, evaluation, promotion gate), `.Judge` (`ket.judge`), `.Settings` and the jobs
  `.Jobs.Estimate`, `.Jobs.Sweep`, `.Jobs.Train`, `.Jobs.Evaluate` (queue `ai_async`); Ops `ai_satisfaction.*`.
  """
  use Boundary,
    deps: [
      Ket.CH,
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
      Hooks,
      Jobs.CatalogSync,
      Jobs.ConversationsEnded,
      ModelAlias,
      Presets,
      Probe,
      Provider,
      ProviderDisable,
      ProviderRow,
      Providers,
      Redacted,
      Relay,
      Router,
      Router.Health,
      RoutingRule,
      RoutingRules,
      Satisfaction,
      Satisfaction.Estimator,
      Satisfaction.Jobs.Estimate,
      Satisfaction.Jobs.Evaluate,
      Satisfaction.Jobs.Sweep,
      Satisfaction.Jobs.Train,
      Satisfaction.Judge,
      Satisfaction.Learn,
      Satisfaction.Settings,
      Satisfaction.Store,
      Satisfaction.Writer,
      SatisfactionModel,
      Snapshot,
      SSE.Scan,
      Usage
    ]

  @doc false
  # Oban: the daily catalog sync (04 §6.1; the job itself checks KET_AI_CATALOG_SYNC), the idle-conversation
  # sweep that fires ai.conversation.ended (04 §9) and the satisfaction jobs on `ai_async` (04 §13.3, 01 §7.5)
  def jobs,
    do: [
      queues: [ai_async: 10],
      crontab: [
        Ket.AI.Jobs.CatalogSync.cron(),
        Ket.AI.Jobs.ConversationsEnded.cron(),
        Ket.AI.Satisfaction.Jobs.Sweep.cron(),
        Ket.AI.Satisfaction.Jobs.Train.cron(),
        Ket.AI.Satisfaction.Jobs.Evaluate.cron()
      ]
    ]
end
