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
  (OpenRouter-shaped usage, cost), `Ket.AI.Adapter.Google.CacheManager` (Gemini explicit cache); spend and logging
  (#79): `Ket.AI.Window` (R-12 windows), `Ket.AI.Spend` (live counters, §10.1), `Ket.AI.Settings` (env AI settings),
  `Ket.AI.LogLevel` (§12.1), `Ket.AI.Capture` (response capture buffer), `Ket.AI.Redact` (§12.3; `Redact.PII` holds the guardrail
  PII detectors) and `Ket.AI.Observe` (request rows, bodies, DSR and lifecycle; `Ket.AI.Observe.Writer`,
  `Ket.AI.Observe.Read`); budgets, rate limits and virtual keys (#82): `Ket.AI.Budgets` (`Ket.AI.Budget`,
  `Ket.AI.RateLimit`, `Ket.AI.VirtualKey`, the per-node state owner `Ket.AI.Budgets.Concurrency`, Valkey
  `Ket.AI.Budgets.Global`); #83: `Ket.AI.Cache` (exact-match response cache, §8.7), `Ket.AI.Guardrails` (§14),
  `Ket.AI.Prompts` (managed prompts, §15.1), `Ket.AI.Playground` (§15.2) and `Ket.AI.Text` (content strings per
  format). The `/ai/` routes are `KetWeb.AI`. Ops: `ai_providers.*`, `ai_direct_models.*`, `ai_settings.*`,
  `ai_spend.*`, `ai_requests.*`, `ai_budgets.*`, `ai_rate_limits.*`, `ai_virtual_keys.*`, `ai_cache.*`,
  `ai_guardrails.*`, `ai_prompts.*` and `ai_playground.run`
  (`Ket.Ops.AI.*`; `ai_providers.simulate_convert` is the custom dry run, `ai_providers.templates` lists the shipped
  Vertex AI and Bedrock SigV4 scripts of `Ket.AI.Templates`, #84). Model registry (#75): `Ket.AI.Catalog` (shipped `priv/ai/catalog.json`, the daily OpenRouter sync
  `Ket.AI.Jobs.CatalogSync`, per-project overrides) and `Ket.AI.Aliases` (alias definitions and per-env mappings,
  resolved by `Ket.AI.Snapshot`); Ops `ai_aliases.*` and `ai_catalog.*`. `Ket.AI.Adapter.Custom` holds the `custom` apiType's conversion scripts (§4.4, #139).
  Smart routing (#76): `Ket.AI.Router` (the §7.1 pipeline, target filter and order), `Ket.AI.RoutingRules` (env rules,
  KEX), `Ket.AI.Hooks` (`ai.onRequest.initialPickModel`), `Ket.AI.Decide` (smartDecide, bridge op `ai.smart_decide`,
  `ket.auto`) and `Ket.AI.Router.Health` (breakers, EWMAs); Ops `ai_routing_rules.*` and `ai_decide.run`.
  Realtime (#169, §25.7): `Ket.AI.Realtime` (session usage, audio seconds, log copies) and `Ket.AI.Realtime.Upstream`
  (the provider WebSocket); the sessions are `KetWeb.AI.Realtime`.
  Conversations (#78): `Ket.AI.Conversations` (identity, shard-owned state, `ai.conversation.*` hooks, overrides),
  `Ket.AI.Conversations.Writer` (`ai_conversations` batches) and `Ket.AI.Jobs.ConversationsEnded`; Ops
  `ai_conversations.*`.
  Generated media (#141): `Ket.AI.Media` (env media settings, stored outputs, `/ai/v1/outputs`) and its daily
  retention job `Ket.AI.Jobs.PruneMedia`.
  OpenRouter parity (§25.1, #162): `Ket.AI.Variants` (model variant suffixes) and `Ket.AI.RequestPresets` (versioned
  request presets with env labels); Ops `ai_presets.*`.
  Message transforms (#164): `Ket.AI.Transforms` (middle-out, truncate-tool-results,
  strip-images-if-unsupported, 04 §25.3).
  Endpoint stats and accounting (#165): `Ket.AI.Endpoints` (`/ai/v1/models/{model}/endpoints`, `/ai/v1/generation`,
  Ops `ai_endpoints.list` and `ai_status.get`), zero-completion insurance in `Ket.AI.Cost.charge/4`, the `app`
  dimension on rows and spend counters.
  Plugins (#163, §25.2): `Ket.AI.Plugins` (`web`, `file-parser`, `response-healing`), `Ket.AI.Search` (search
  providers, Ops `ai_search_providers.*`) and the `file-parser` cache (`Ket.AI.FileParse`, pruned by
  `Ket.AI.Jobs.FileParsePrune`).
  Agent models (#110, 07 §5.2): `Ket.AI.AgentModels` (Fast/Smart/small reserved aliases and their per-provider
  defaults, OD-66) and `Ket.AI.AgentCall` (the agent's in-process model call, rows tagged `origin='ket_agent'`).
  Semantic cache and model guardrails (#167): `Ket.AI.SemanticCache` (§8.8) and `Ket.AI.Internal` (Ket's own
  embedding, moderation and classifier calls).
  Satisfaction (#81): `Ket.AI.Satisfaction` (features, `heuristic-1`, scoring, option mapping),
  `Ket.AI.Satisfaction.Estimator` (provisional / final / updated), `.Writer` (request side), `.Store` (CH),
  `.Learn` (learned model, evaluation, promotion gate), `.Judge` (`ket.judge`), `.Settings` and the jobs
  `.Jobs.Estimate`, `.Jobs.Sweep`, `.Jobs.Train`, `.Jobs.Evaluate` (queue `ai_async`); Ops `ai_satisfaction.*`.
  Evals (#168): `Ket.AI.Evals` (datasets, items, evaluators, runs, online evals),
  `Ket.AI.Evals.Scorer` (evaluator kinds), `Ket.AI.Evals.Runner` (`Ket.AI.Jobs.EvalRun`, `Ket.AI.Jobs.OnlineEval`,
  queue `ai_async`) and `Ket.AI.Evals.Results` (ClickHouse `ai_eval_results`); Ops `ai_eval_datasets.*`,
  `ai_evaluators.*`, `ai_eval_runs.*`, `ai_online_evals.*`, `ai_eval_results.list` and `ai_evals.score`.
  Video jobs (#142): `Ket.AI.Videos` (submit acceptance, polling, terminal accounting, callbacks, content) over
  `Ket.AI.Job` rows, polled by `Ket.AI.Jobs.Video` on queue `ai_async`, resumed by `Ket.AI.Jobs.VideoSweep`, delivered
  by `Ket.AI.Jobs.VideoCallback`; Ops `ai_jobs.*`.
  Files and batches (#166): `Ket.AI.Files` (`ai_files`, `Ket.AI.Jobs.PruneFiles`) and `Ket.AI.Batches`
  (`ai_batches`, native through `Ket.AI.Batches.Upstream` or emulated, `Ket.AI.Jobs.Batch`); Ops `ai_files.*` and
  `ai_batches.*`.
  Feedback triage (#91, 06 §3.4): `Ket.AI.FeedbackTriage` (labels, embeddings, clusters, cluster titles through
  `Ket.AI.Internal`), `Ket.AI.Jobs.FeedbackTriage` (per-minute sweep, or one env from Op `feedback.triage`) and
  `Ket.AI.Jobs.FeedbackRecluster` (nightly).
  """
  use Boundary,
    deps: [
      Ket.Actor,
      Ket.Analytics,
      Ket.Audit,
      Ket.Cluster,
      Ket.Cohorts,
      Ket.Compliance,
      Ket.Egress,
      Ket.Error,
      Ket.Feedback,
      Ket.Flags,
      Ket.ID,
      Ket.Ingest,
      Ket.Keys,
      Ket.Native,
      Ket.Otel,
      Ket.Repo,
      Ket.Scripts,
      Ket.Shard,
      Ket.Secrets,
      Ket.Storage,
      Ket.Tenancy,
      Ket.Trace,
      Ket.Types.JSON,
      Ket.Vault,
      Ket.Webhooks,
      Ket.Config
    ],
    exports: [
      AbortPolicy,
      Adapter,
      AgentCall,
      AgentModels,
      Adapter.Custom,
      Adapter.Google.CacheManager,
      AliasMapping,
      Aliases,
      Attempt,
      Audio,
      Batch,
      Batches,
      Budget,
      Budgets,
      Budgets.Concurrency,
      Budgets.Global,
      Cache,
      CacheReport,
      CacheReport.Stream,
      Capture,
      Catalog,
      Catalog.ModelsDev,
      CatalogEntry,
      CatalogOverride,
      Conns,
      Cost,
      Conversation,
      Conversations,
      Conversations.Writer,
      Decide,
      Decisions,
      DirectModel,
      Endpoints,
      EvalDataset,
      EvalItem,
      EvalRun,
      Evals,
      Evals.Datasets,
      Evals.HF,
      Evals.Results,
      Evals.Runner,
      Evals.Scorer,
      Evaluator,
      FileParse,
      Files,
      Formats,
      Guardrail,
      Guardrails,
      Hooks,
      IR,
      IR.Request,
      Internal,
      Job,
      Jobs.Batch,
      Jobs.CatalogSync,
      Jobs.DatasetJob,
      Jobs.ConversationsEnded,
      Jobs.EvalRun,
      Jobs.EvalSweep,
      Jobs.FileParsePrune,
      Jobs.OnlineEval,
      Jobs.PruneFiles,
      Jobs.PruneMedia,
      Jobs.Video,
      Jobs.VideoCallback,
      Jobs.VideoSweep,
      Jobs.FeedbackTriage,
      FeedbackTriage,
      Media,
      ModelAlias,
      OnlineEval,
      ParamMatrix,
      Jobs.PruneBodies,
      LogLevel,
      Observe,
      Observe.Read,
      Observe.Writer,
      ParamCorrections,
      Playground,
      Plugins,
      Plugins.FileParser,
      Plugins.Healing,
      Plugins.Web,
      Presets,
      Prompt,
      PromptLabel,
      PromptTemplating,
      PromptVersion,
      Prompts,
      Probe,
      Provider,
      ProviderDisable,
      PromptCache,
      ProviderRow,
      Providers,
      RateLimit,
      Realtime,
      Realtime.Upstream,
      Redact,
      Redact.PII,
      Redacted,
      Relay,
      RequestPreset,
      RequestPresetLabel,
      RequestPresetVersion,
      RequestPresets,
      Router,
      Router.Health,
      Router.Sticky,
      RoutingRule,
      RoutingRules,
      Search,
      SearchProvider,
      Settings,
      SemanticCache,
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
      Spend,
      SSE.Scan,
      StoredFile,
      Templates,
      Text,
      Transforms,
      Translate,
      Translate.Stream,
      Usage,
      VirtualKey,
      Variants,
      Videos,
      Window
    ]

  alias Ket.AI.Jobs.FeedbackRecluster

  @doc false
  # Oban: the daily catalog sync (04 §6.1; the job itself checks KET_AI_CATALOG_SYNC), the daily prune of stored AI
  # body objects (§12.2), the idle-conversation sweep that fires ai.conversation.ended (04 §9), media retention
  # (§24.8), the file-parser cache prune (§25.2), file retention (§25.6), the stale eval run sweep (§15.3), the video
  # job resume sweep every minute (§24.4); queue `ai_async` (01 §7.5) runs the satisfaction jobs (§13.3), eval runs,
  # video polls and callbacks and the batch workers (§25.6); `ai_online` runs online eval scoring (never behind runs)
  def jobs,
    do: [
      queues: [ai_async: 10, ai_online: 4],
      crontab: [
        Ket.AI.Jobs.CatalogSync.cron(),
        Ket.AI.Jobs.PruneBodies.cron(),
        Ket.AI.Jobs.ConversationsEnded.cron(),
        Ket.AI.Jobs.PruneMedia.cron(),
        Ket.AI.Jobs.FileParsePrune.cron(),
        Ket.AI.Jobs.PruneFiles.cron(),
        Ket.AI.Satisfaction.Jobs.Sweep.cron(),
        Ket.AI.Satisfaction.Jobs.Train.cron(),
        Ket.AI.Satisfaction.Jobs.Evaluate.cron(),
        Ket.AI.Jobs.EvalSweep.cron(),
        Ket.AI.Jobs.VideoSweep.cron(),
        Ket.AI.Jobs.FeedbackTriage.cron(),
        FeedbackRecluster.cron()
      ]
    ]
end
