defmodule Ket.Scripts.HookCatalog do
  @moduledoc """
  The hook catalog (03 §6.1, §6.2): every hook family as data, the single source of truth. `mix ket.gen.hooks`
  exports it to `packages/script-types/hooks.json` and `docs/reference/hooks.md`; tests fail when either is stale.

  A family is the sync hook id without key (`events.trigger`, `crash.report`). Hook ids follow
  `<family>[.background][:<key>]` (`parse_id/1`). The `.background` entry is derived: the sync effects minus the
  ones that only mean something before the call site moves on, `nil` for the sync-only families
  (`no_background: true`). Always-durable families accept `.background` as an alias with the sync behaviour.

  Fields beyond 03 §6.1, all taken from the §6.2 table and rules: `api` (Script API path), `fires` (what triggers
  the call site), `keyed?`, `no_background`, and in `sync`: `fanout` (rule 1: `:pick`, `:chain`, `:all`, or
  `:single` for the provider hooks), `decide_*_timeout_ms` (scripts declaring `ai: ["decide"]`) and
  `allow_fail_closed?` (`hook({onError: "closed"})`); `cacheable?` and `dep_roots` (03 §6.4: whether `hook({deps})`
  may cache the family's result, and the ctx roots its paths may name). `ctx_schema` / `result_schema` name the context and return
  types in `packages/script-types/index.d.ts` (`scripts/ci/hooks-dts.mjs` checks they match; a `nil` result means
  the return value is ignored).
  """

  alias Ket.Scripts.Bridge.Catalog, as: Ops

  @type variant :: :sync | :background
  @type family :: map()

  @conv_fx ~w(ai.conversation.set_model ai.conversation.set_model_reasoning_effort ai.conversation.set_metadata
              ai.conversation.clear_overrides)
  @req_fx ~w(ai.tag ai.set_log_mode ai.set_abort_behavior)
  @crash_fx ~w(crash.set_priority crash.add_tags crash.assign crash.ignore crash.skip_alerts)

  # §4.1: effects are a closed set; this is every effect name a hook may emit
  @effects Enum.sort(
             @conv_fx ++
               @req_fx ++
               @crash_fx ++
               ~w(crash.set_fingerprint feedback.set_category feedback.add_tags feedback.set_sentiment
                  ai.set_params ai.set_messages ai.add_fallback ai.block messaging.cancel messaging.set_var
                  journeys.set_var)
           )

  # §6.2: rejected from a .background invocation (`messaging.*` is matched by prefix)
  @background_rejected ~w(crash.skip_alerts crash.set_fingerprint ai.set_params ai.set_messages ai.add_fallback
                          ai.block ai.tag ai.set_log_mode ai.set_abort_behavior)

  @ops Enum.sort(Ops.names())
  # §9.4: request-path sync hooks never toggle flags or move rollouts (the call site waits on them; these writes are
  # audited and confirm-gated); every other variant gets the whole table, `insights.transform` none (§6.2)
  # 05 §11.3.1: no transactional send from inside the send pipeline's own hooks (a loop)
  @send_loop ~w(messages.send)
  @request_path_denied ~w(flags.set_state flags.set_rollout_plan flags.pause_rollout flags.resume_rollout
                          flags.cancel_rollout flags.advance_rollout flags.check_rollout_guards
                          flags.schedule_change flags.update_scheduled_change flags.cancel_scheduled_change)

  # §6.2 .background timeouts {default, max}, plain and with hook({durable: true})
  @bg_timeouts {5_000, 30_000}
  @durable_timeouts {30_000, 900_000}

  # §5.4 per-invocation limits
  @limits %{
    request_path: %{bridge_calls: 10, net_fetch: 1, appdb_query: 2, response_bytes: 1_048_576},
    sync: %{bridge_calls: 100, net_fetch: 10, appdb_query: 20, response_bytes: 8_388_608},
    background: %{bridge_calls: 100, net_fetch: 10, appdb_query: 20, response_bytes: 8_388_608},
    durable: %{bridge_calls: 1000, net_fetch: 100, appdb_query: 200, response_bytes: 33_554_432}
  }

  @lane "the user's next sync event or lifecycle hook (per-user order, §6.3)"

  # §6.4 (R-27): the ctx roots a `deps` path may name. Every ctx has user, config and env (BaseContext) and its own
  # top-level fields (`input.<field>`); the AI request contexts also carry `request` and `conversation`
  @base_dep_roots ~w(user config env input)
  @ai_request_ctx ~w(AiRequestContext BeforeSendContext AiErrorContext AiResponseContext ConversationContext
                     ResolveAliasContext)

  # {index, id, api, call_site, fires, waits_before, {default_ms, max_ms}, fail_mode, ctx_schema, result_schema,
  #  effects, opts}; opts: keyed, request_path, always_durable, no_background, fanout, decide, allow_fail_closed,
  #  provider, ops, tier, test (R-37 test fields). Indexes are stable: append new families, never renumber.
  # fanout :pick on http.route, insights.transform, policies.*: the plan is silent; the first non-nil wins
  @rows [
    {0, "events.trigger", "events.event(name).trigger", :ingest,
     "after WAL ack, for each matching event, at the user's shard owner", @lane, {5_000, 30_000},
     :log, "EventContext", nil, [], keyed: true},
    {1, "events.transform", "events.transform", :ingest,
     "per batch of up to 1000 events between WAL and batcher", "the batch goes to the batcher",
     {200, 1_000}, :open, "TransformContext", "TransformResult | void", [],
     request_path: true, fanout: :chain},
    {2, "users.created", "users.created", :users, "first User row", @lane, {5_000, 30_000}, :log,
     "UserLifecycleContext", nil, [], []},
    {3, "users.identified", "users.identified", :users, "anonymous user becomes identified",
     @lane, {5_000, 30_000}, :log, "UserLifecycleContext", nil, [], []},
    {4, "users.merged", "users.merged", :users, "two users merged", @lane, {5_000, 30_000}, :log,
     "MergeContext", nil, [], []},
    {5, "users.deleted", "users.deleted", :compliance, "DSR delete executed",
     "the DSR is marked complete", {60_000, 900_000}, :retry, "UserDeletedContext", nil, [],
     always_durable: true},
    {6, "sessions.ended", "sessions.ended", :analytics, "session closes (30 min idle)", nil,
     {5_000, 30_000}, :log, "SessionContext", nil, [], []},
    {7, "cohorts.entered", "cohorts.cohort(key).entered", :cohorts,
     "dynamic cohort recompute diff", "the recompute job finishes", {30_000, 900_000}, :retry,
     "CohortContext", nil, [], keyed: true, always_durable: true},
    {8, "cohorts.left", "cohorts.cohort(key).left", :cohorts, "dynamic cohort recompute diff",
     "the recompute job finishes", {30_000, 900_000}, :retry, "CohortContext", nil, [],
     keyed: true, always_durable: true},
    {9, "crash.report", "crash.report", :crashes, "after crash stored and grouped",
     "alert rules run for this occurrence", {5_000, 30_000}, :log, "CrashContext", nil, @crash_fx,
     []},
    {10, "crash.beforeGroup", "crash.beforeGroup", :crashes, "before fingerprinting, sampled",
     "fingerprinting", {20, 100}, :open, "BeforeGroupContext", nil, ["crash.set_fingerprint"],
     request_path: true, fanout: :chain},
    {11, "crash.issueCreated", "crash.issueCreated", :crashes, "new issue", "issue alert rules",
     {5_000, 30_000}, :log, "CrashContext", nil, @crash_fx, []},
    {12, "crash.regressed", "crash.regressed", :crashes, "resolved issue reappears",
     "issue alert rules", {5_000, 30_000}, :log, "CrashContext", nil, @crash_fx, []},
    {13, "feedback.submitted", "feedback.submitted", :feedback, "feedback stored",
     "feedback notifications and triage", {5_000, 30_000}, :log, "FeedbackContext", nil,
     ~w(feedback.set_category feedback.add_tags feedback.set_sentiment), []},
    {14, "feedback.surveyResponse", "feedback.surveyResponse", :feedback, "survey answer stored",
     "survey-response notifications", {5_000, 30_000}, :log, "SurveyContext", nil, [], []},
    {15, "ai.conversation.newMessage", "ai.conversation.newMessage", :ai,
     "request with a conversation accepted, stage 3 of the routing pipeline (04 §7.1)",
     "the conversation override is read and the request is routed", {50, 500}, :open,
     "ConversationContext", nil, @conv_fx ++ @req_fx,
     request_path: true, fanout: :chain, decide: {400, 1_000}},
    {16, "ai.conversation.started", "ai.conversation.started", :ai,
     "first request of a conversation, stage 3 (runs before newMessage)",
     "the conversation override is read and the request is routed", {50, 500}, :open,
     "ConversationContext", nil, @conv_fx ++ @req_fx,
     request_path: true, fanout: :chain, decide: {400, 1_000}},
    {17, "ai.conversation.ended", "ai.conversation.ended", :ai, "conversation idle timeout", nil,
     {5_000, 30_000}, :log, "ConversationContext", nil, @conv_fx, []},
    {18, "ai.onRequest.initialPickModel", "ai.onRequest.initialPickModel", :ai,
     "stage 4 of the routing pipeline", "routing", {50, 500}, :open, "AiRequestContext",
     "ModelPick", ["ai.set_params" | @req_fx] ++ @conv_fx,
     request_path: true, fanout: :pick, decide: {400, 1_000}},
    {19, "ai.onRequest.beforeSend", "ai.onRequest.beforeSend", :ai,
     "after target pick, before provider call", "the provider call", {30, 500}, :open,
     "BeforeSendContext", nil,
     ~w(ai.set_params ai.set_messages ai.add_fallback ai.block) ++ @req_fx,
     request_path: true, fanout: :chain, allow_fail_closed: true},
    {20, "ai.onRequest.onError", "ai.onRequest.onError", :ai, "provider error before first byte",
     "the retry", {50, 500}, :open, "AiErrorContext", "ModelPick", [],
     request_path: true, fanout: :pick},
    {21, "ai.provider.convertRequest", "ai.provider(slug).convertRequest", :ai,
     "step 7 of the AI request lifecycle for a custom provider, per attempt (04 §4.4)",
     "the upstream call", {50, 500}, :closed, "AiProviderContext", "AiUpstreamRequest", [],
     provider: true},
    {22, "ai.provider.convertResponse", "ai.provider(slug).convertResponse", :ai,
     "non-streaming upstream response complete, custom provider (04 §4.4)",
     "the client response and accounting", {50, 500}, :closed, "AiProviderResponseContext",
     "AiClientResponse", [], provider: true},
    {23, "ai.provider.convertStream", "ai.provider(slug).convertStream", :ai,
     "a coalesced batch of upstream stream events, then once more with final: true (04 §4.4)",
     "the next client chunk", {20, 200}, :closed, "AiProviderStreamContext", "AiStreamResult", [],
     provider: true},
    {24, "ai.provider.convertError", "ai.provider(slug).convertError", :ai,
     "upstream status >= 400 from a custom provider (04 §4.4)", "the retry/fallback decision",
     {20, 100}, :open, "AiProviderResponseContext", "AiErrorVerdict", [], provider: true},
    {25, "ai.onResponse", "ai.onResponse", :ai, "upstream finished, usage known",
     "Ket sends the final bytes and emits the request row", {50, 500}, :open, "AiResponseContext",
     nil, ~w(ai.tag ai.set_log_mode) ++ @conv_fx, request_path: true},
    {26, "ai.satisfactionEstimated", "ai.satisfactionEstimated", :ai,
     "satisfaction estimate written", nil, {5_000, 30_000}, :log, "SatisfactionContext", nil, [],
     []},
    {27, "ai.budgetExceeded", "ai.budgetExceeded", :ai,
     "budget threshold crossed; the budget's own action applies regardless", nil, {5_000, 30_000},
     :log, "BudgetContext", nil, [], []},
    {28, "ai.eval.score", "ai.eval.score", :ai,
     "a script evaluator scores an eval item or a sampled request (04 §15.3)", "the item's score",
     {5_000, 30_000}, :log, "EvalScoreContext", "EvalScore | undefined", [], []},
    {29, "flags.evaluate", "flags.flag(key).evaluate", :flags,
     "server-side eval of a flag whose env rules contain a script rule", "the evaluation result",
     {20, 50}, :open, "FlagContext", "string | undefined", [],
     keyed: true, request_path: true, fanout: :pick},
    {30, "schedules.cron", "schedules.cron(name, expr).run", :schedules,
     "minute scheduler (Oban)", "the job finishes", {60_000, 900_000}, :retry, "ScheduleContext",
     nil, [], keyed: true, always_durable: true},
    {31, "jobs.run", "jobs.job(name).run", :jobs, "jobs.enqueue (Oban)", "the job finishes",
     {30_000, 900_000}, :retry, "JobContext", nil, [], keyed: true, always_durable: true},
    {32, "computed.compute", "computed.value(key).compute", :computed, "/c/v1/compute/<key> miss",
     "the response", {200, 2_000}, :closed, "ComputeContext", "CompVal<K>", [],
     keyed: true, request_path: true, fanout: :pick},
    {33, "http.route", "http.route(spec).handle", :computed,
     "/c/v1/fn/<script>/<path> (computed edge)", "the response", {1_000, 10_000}, :closed,
     "HttpContext", "Response | JsonValue", [], keyed: true, request_path: true, fanout: :pick},
    {34, "webhooks.receive", "webhooks.incoming(name).receive", :pipelines,
     "POST /i/v1/hooks/<whk_id> after the signature is verified; request persisted, then 202",
     "the job finishes", {30_000, 900_000}, :retry, "IncomingWebhookContext", nil, [],
     keyed: true, always_durable: true},
    {35, "messaging.beforeSend", "messaging.beforeSend", :messaging,
     "before each message delivery (05 §11.3)", "the delivery", {50, 200}, :open,
     "MessageBeforeSendContext", nil, ~w(messaging.cancel messaging.set_var),
     request_path: true, fanout: :chain},
    # R-28 replaced the per-journey journeys.step hook (never released) with custom nodes in its slot; the timeout
    # is the definition's (sync 5 s / 30 s, durable 30 s / 15 min, Ket.Scripts.JourneyNode)
    {36, "journeys.node", "journeys.node(slug, def).run", :journeys,
     "a journey reaches a custom node using this slug (05 §11.1.1)",
     "the enrollment advances on the returned port", {5_000, 900_000}, :closed,
     "JourneyNodeContext", "JourneyNodeResult", ~w(journeys.set_var),
     keyed: true, no_background: true, fanout: :single, max_handlers: 1},
    {37, "insights.transform", "insights.transform(name).run", :insights,
     "an SQL insight or view tile using the transform renders, or insights.transforms.test (02 §10.9); " <>
       "sandbox pool", "the tile result", {2_000, 10_000}, :open, "InsightTransformContext",
     "InsightTransformResult", [], keyed: true, no_background: true, ops: [], fanout: :pick},
    {38, "policies.target", "policies.policy(key).target", :policies,
     "each fit of the policy, for its targets of kind script (05 §8.6)",
     "the fit uses the target", {30_000, 900_000}, :retry, "PolicyTargetContext",
     "PolicyTargetResult | undefined", [], keyed: true, always_durable: true, fanout: :pick},
    {39, "policies.decide", "policies.policy(key).decide", :policies,
     "each assignment batch of up to 1000 users (05 §8.6)", "the batch is written",
     {30_000, 900_000}, :retry, "PolicyDecideContext",
     "Record<string, PolicyAssignment | null> | undefined", [],
     keyed: true, always_durable: true, fanout: :pick},
    {40, "dataset.preprocess", "ai.dataset.preprocess", :ai,
     "an eval dataset preprocess (dry run or apply) sends a batch of 1-200 entries to the chosen script " <>
       "(04 §15.3)", "the batch is written to the new dataset", {10_000, 60_000}, :closed,
     "DatasetPreprocessContext", "DatasetEntry[] | undefined", [],
     no_background: true, fanout: :pick},
    {41, "ai.onRequest.resolveAlias", "ai.onRequest.resolveAlias", :ai,
     "stage 4b of the routing pipeline: a $$ket:alias=<alias> placeholder is resolved (04 §7.3b, R-27)",
     "routing", {20, 200}, :open, "ResolveAliasContext", "AliasResolution", [],
     request_path: true, fanout: :pick},
    {42, "messaging.provider.send", "messaging.provider(slug, def).send", :messaging,
     "step 11 of the send pipeline for a channel connection with provider script:<slug>, inside the " <>
       "delivery job (05 §11.4.1)", "the delivery status", {10_000, 30_000}, :closed,
     "ProviderSendContext", "ProviderSendResult", [], messaging_provider: true},
    {43, "messaging.provider.callback", "messaging.provider(slug, def).callback", :messaging,
     "POST /api/v1/messaging/callbacks/script/<chn_id> for a script-provider connection (05 §11.4.1)",
     "the HTTP answer to the provider", {2_000, 10_000}, :closed, "ProviderCallbackContext",
     "ProviderCallbackResult", [], messaging_provider: true},
    {44, "ui.props", "ui.item(path).props", :ui,
     "POST /f/v1/ui/props when a custom UI whose item has props: script is about to show (19 §8)",
     "the UI shows (fail-open: the static props stand)", {200, 1_000}, :open, "UiPropsContext",
     "UiPropsResult | undefined", [],
     keyed: true,
     request_path: true,
     fanout: :pick,
     test: %{
       kind: "user_context",
       input: %{
         "type" => "object",
         "properties" => %{
           "slot" => %{
             "type" => "string",
             "description" => "the bound slot, e.g. in_app or survey:srv_…"
           },
           "context" => %{
             "type" => "object",
             "description" => "the evaluation context (user, locale, …)"
           }
         },
         "required" => ["slot"]
       },
       example: %{
         "slot" => "in_app",
         "context" => %{"user" => %{"appId" => "user-42"}, "locale" => "en"}
       }
     }},
    # 26 §15.3 (#554): R-36 triggers of KetResourceMonitor, fired after the change commits, never on ingest
    {45, "krm.statusChanged", "krm.statusChanged", :krm,
     "a KRM monitor went online, degraded, offline or disabled (26 §15.3)", nil, {5_000, 30_000},
     :log, "KrmStatusContext", nil, [], []},
    {46, "krm.checkChanged", "krm.checkChanged", :krm,
     "a health check of a KRM monitor's status report turned up or down (26 §15.3)", nil,
     {5_000, 30_000}, :log, "KrmCheckContext", nil, [], []},
    {47, "krm.configApplied", "krm.configApplied", :krm,
     "a KRM agent acked or rejected a config version (26 §15.3)", nil, {5_000, 30_000}, :log,
     "KrmConfigContext", nil, [], []},
    # 27 §18.2 (#565, #573): R-36 triggers of the Railway integration, fired after the change is saved
    {48, "railway.deployChanged", "railway.deployChanged", :railway,
     "a tracked Railway service's deployment changed status: Railway's notification webhook or the poller " <>
       "(27 §16 idea 1)", "the next deploy event of the install", {5_000, 30_000}, :log,
     "RailwayDeployContext", nil, [], []},
    {49, "railway.replicasChanged", "railway.replicasChanged", :railway,
     "a replica of a tracked Railway service appeared, changed status, retired, or joined or left the cluster (27 §18.2)",
     nil, {5_000, 30_000}, :log, "RailwayReplicaContext", nil, [], []},
    {50, "railway.scaleApplied", "railway.scaleApplied", :railway,
     "a Railway scale change finished: done, failed or rolled back, manual or autoscale (27 §18.2)",
     nil, {5_000, 30_000}, :log, "RailwayScaleContext", nil, [], []},
    # 28 §18.2 (#586): R-36 triggers of the Cloudflare integration, fired off the request that brought the data
    {51, "cloudflare.workerException", "cloudflare.workerException", :cloudflare,
     "an uncaught exception of a Cloudflare worker, once whichever path delivered it: a Worker trace or log, a " <>
       "Workers Trace Events row or the Tail Worker (28 §18.2)", nil, {5_000, 30_000}, :log,
     "CloudflareExceptionContext", nil, [], []},
    {52, "cloudflare.deployChanged", "cloudflare.deployChanged", :cloudflare,
     "a tracked Cloudflare worker got a new active deployment (28 §18.2, §19 idea 3)", nil,
     {5_000, 30_000}, :log, "CloudflareDeployContext", nil, [], []},
    {53, "cloudflare.deliveryChanged", "cloudflare.deliveryChanged", :cloudflare,
     "a Cloudflare destination or Logpush job went silent, recovered, lost its worker export or has an error at " <>
       "Cloudflare (28 §9, §18.2)", nil, {5_000, 30_000}, :log, "CloudflareDeliveryContext", nil,
     [], []}
  ]

  # ai.provider.*: keyed by slug, request path, sync only, one handler (the provider's attached script); no model
  # inference there (R-29: it would recurse into the proxy that is running the conversion)
  @provider [
    ops: @ops -- (@request_path_denied ++ ~w(ai.complete ai.inference)),
    keyed: true,
    request_path: true,
    no_background: true,
    fanout: :single,
    max_handlers: 1
  ]

  # messaging.provider.* (R-28): keyed by slug, sync only, one handler per slug and env; no transactional send
  # from inside the transport (loop)
  @messaging_provider [
    keyed: true,
    no_background: true,
    fanout: :single,
    max_handlers: 1,
    ops: @ops -- ~w(messages.send)
  ]

  @families (for {index, id, api, site, fires, waits, {dt, mt}, fail, ctx, result, fx, opts} <-
                   @rows do
               opts =
                 cond do
                   opts[:provider] -> @provider
                   opts[:messaging_provider] -> @messaging_provider
                   true -> opts
                 end

               rp = Keyword.get(opts, :request_path, false)
               {dd, dm} = Keyword.get(opts, :decide, {nil, nil})

               all_ops =
                 if String.starts_with?(id, "messaging."), do: @ops -- @send_loop, else: @ops

               ops =
                 Keyword.get(
                   opts,
                   :ops,
                   if(rp, do: all_ops -- @request_path_denied, else: all_ops)
                 )

               bg_ops = Keyword.get(opts, :ops, all_ops)
               no_bg = Keyword.get(opts, :no_background, false)
               durable = Keyword.get(opts, :always_durable, false)

               # §6.4: a sync result can be cached unless it is a route response, a provider conversion or a
               # provider's transport (each call sends a message or answers a callback)
               cacheable =
                 result != nil and id != "http.route" and
                   not String.starts_with?(id, "ai.provider.") and
                   not String.starts_with?(id, "messaging.provider.")

               bg_fx =
                 if durable,
                   do: fx,
                   else:
                     Enum.reject(
                       fx,
                       &(&1 in @background_rejected or String.starts_with?(&1, "messaging."))
                     )

               %{
                 id: id,
                 index: index,
                 api: api,
                 fires: fires,
                 call_site: site,
                 keyed?: Keyword.get(opts, :keyed, false),
                 request_path?: rp,
                 always_durable?: durable,
                 no_background: no_bg,
                 sync: %{
                   default_timeout_ms: dt,
                   max_timeout_ms: mt,
                   decide_default_timeout_ms: dd,
                   decide_max_timeout_ms: dm,
                   fail_mode: fail,
                   allow_fail_closed?: Keyword.get(opts, :allow_fail_closed, false),
                   fanout: Keyword.get(opts, :fanout, :all),
                   waits_before: waits,
                   result_schema: result,
                   effects_allowed: fx
                 },
                 background: if(no_bg, do: nil, else: %{effects_allowed: bg_fx}),
                 ctx_schema: ctx,
                 cacheable?: cacheable,
                 dep_roots:
                   if(cacheable,
                     do:
                       @base_dep_roots ++
                         if(ctx in @ai_request_ctx, do: ~w(request conversation), else: []),
                     else: []
                   ),
                 ops_allowed: %{
                   sync: ops,
                   background: if(no_bg, do: nil, else: if(durable, do: ops, else: bg_ops))
                 },
                 max_handlers: Keyword.get(opts, :max_handlers, if(rp, do: 3, else: 20)),
                 tier: Keyword.get(opts, :tier, :v1),
                 # R-37 test fields (`kind`, `input` JSON Schema, `example`); #364 gives every family one
                 test: Keyword.get(opts, :test)
               }
             end)

  @by_id Map.new(@families, &{&1.id, &1})

  @doc "Every family in index order."
  @spec families() :: [family()]
  def families, do: @families

  @spec family(String.t()) :: {:ok, family()} | :error
  def family(id), do: Map.fetch(@by_id, id)

  @doc "The §5.4 per-invocation limits of `class` (`:request_path`, `:sync`, `:background` or `:durable`)."
  @spec limits(:request_path | :sync | :background | :durable) :: map()
  def limits(class), do: Map.fetch!(@limits, class)

  @doc "The closed set of effect names (03 §4.1)."
  @spec effects() :: [String.t()]
  def effects, do: @effects

  @doc "Effects a `.background` invocation may not emit (03 §6.2); `messaging.*` is matched by prefix."
  @spec background_rejected() :: [String.t()]
  def background_rejected, do: @background_rejected

  @doc """
  Parses `<family>[.background][:<key>]`. The key is everything after the first `:` (it may hold `:`, `.` and
  spaces: `journeys.node:lead_score`, `http.route:GET /x/:id`). Errors are `invalid_input` with `details.reason`
  `unknown_hook`, `key_required`, `key_forbidden` or `no_background_variant`.
  """
  @spec parse_id(String.t()) ::
          {:ok, %{family: String.t(), variant: variant(), key: String.t() | nil}}
          | {:error, Ket.Error.t()}
  def parse_id(hook_id) when is_binary(hook_id) do
    {base, key} =
      case String.split(hook_id, ":", parts: 2) do
        [base, key] -> {base, key}
        [base] -> {base, nil}
      end

    {name, variant} =
      case String.split_at(base, -11) do
        {name, ".background"} -> {name, :background}
        _ -> {base, :sync}
      end

    case Map.fetch(@by_id, name) do
      :error -> invalid("unknown hook #{inspect(hook_id)}", "unknown_hook")
      {:ok, f} -> check_id(f, variant, key)
    end
  end

  def parse_id(_), do: invalid("hook id must be a string", "unknown_hook")

  defp check_id(f, variant, key) do
    cond do
      f.keyed? and key in [nil, ""] ->
        invalid("#{f.id} needs a key: #{f.id}:<key>", "key_required")

      not f.keyed? and key != nil ->
        invalid("#{f.id} takes no key", "key_forbidden")

      variant == :background and f.no_background ->
        invalid("#{f.id} has no .background variant", "no_background_variant")

      true ->
        {:ok, %{family: f.id, variant: variant, key: key}}
    end
  end

  defp invalid(message, reason),
    do: {:error, Ket.Error.new(:invalid_input, message, %{reason: reason})}

  @doc """
  How an external tool may handle the hook (12 §5.2): `:async` (the call returns at once, its answer is ignored) for a
  `.background` variant of its own and for an always-durable family without a result, `:reply` (the answer is the
  hook's result) for `journeys.node`, nil when the hook waits for or uses a result a remote tool must not give.
  """
  @spec external(family(), variant()) :: :async | :reply | nil
  def external(%{id: "journeys.node"}, :sync), do: :reply

  def external(%{always_durable?: true, sync: %{result_schema: r}}, _variant),
    do: if(r == nil, do: :async)

  def external(%{no_background: true}, _variant), do: nil
  def external(_family, :background), do: :async
  def external(_family, :sync), do: nil

  @doc """
  What one variant runs with: timeouts, fail mode, fan-out, effects, ops, handler cap and §5.4 limits. `durable`
  holds the timeouts and limits of `.background` with `hook({durable: true})`; the sync variant of an
  always-durable family is `durable?: true` already. `.background` of an always-durable family is the sync
  variant (an alias, §6.2). `nil` for `.background` of a sync-only family.
  """
  @spec variant(family(), variant()) :: map() | nil
  def variant(%{sync: s} = f, :sync) do
    %{
      variant: :sync,
      durable?: f.always_durable?,
      default_timeout_ms: s.default_timeout_ms,
      max_timeout_ms: s.max_timeout_ms,
      decide_default_timeout_ms: s.decide_default_timeout_ms,
      decide_max_timeout_ms: s.decide_max_timeout_ms,
      fail_mode: s.fail_mode,
      allow_fail_closed?: s.allow_fail_closed?,
      fanout: s.fanout,
      waits_before: s.waits_before,
      result_schema: s.result_schema,
      effects_allowed: s.effects_allowed,
      ops_allowed: f.ops_allowed.sync,
      max_handlers: f.max_handlers,
      limits:
        cond do
          f.always_durable? -> @limits.durable
          f.request_path? -> @limits.request_path
          true -> @limits.sync
        end,
      durable: nil
    }
  end

  def variant(%{no_background: true}, :background), do: nil

  def variant(%{always_durable?: true} = f, :background),
    do: %{variant(f, :sync) | variant: :background}

  def variant(f, :background) do
    {dt, mt} = @bg_timeouts
    {ddt, dmt} = @durable_timeouts

    %{
      variant: :background,
      durable?: false,
      default_timeout_ms: dt,
      max_timeout_ms: mt,
      decide_default_timeout_ms: nil,
      decide_max_timeout_ms: nil,
      fail_mode: :log,
      allow_fail_closed?: false,
      fanout: :independent,
      waits_before: nil,
      result_schema: nil,
      effects_allowed: f.background.effects_allowed,
      ops_allowed: f.ops_allowed.background,
      max_handlers: 20,
      limits: @limits.background,
      durable: %{default_timeout_ms: ddt, max_timeout_ms: dmt, limits: @limits.durable}
    }
  end

  # ── exports (mix ket.gen.hooks) ──

  @doc "The deterministic `packages/script-types/hooks.json` text."
  @spec hooks_json() :: String.t()
  def hooks_json do
    {bdt, bmt} = @bg_timeouts
    {ddt, dmt} = @durable_timeouts

    doc =
      obj(
        version: 1,
        generated_by: "mix ket.gen.hooks (server/lib/ket/scripts/hook_catalog.ex)",
        grammar: "<family>[.background][:<key>]",
        background_timeouts:
          obj(
            default_timeout_ms: bdt,
            max_timeout_ms: bmt,
            durable_default_timeout_ms: ddt,
            durable_max_timeout_ms: dmt
          ),
        effects: @effects,
        background_rejected_effects: @background_rejected ++ ["messaging.*"],
        ops: @ops,
        families: Enum.map(@families, &family_json/1)
      )

    Jason.encode!(doc, pretty: true) <> "\n"
  end

  defp family_json(f) do
    s = f.sync

    obj(
      id: f.id,
      index: f.index,
      api: f.api,
      fires: f.fires,
      call_site: f.call_site,
      tier: f.tier,
      keyed: f.keyed?,
      request_path: f.request_path?,
      always_durable: f.always_durable?,
      no_background: f.no_background,
      max_handlers: f.max_handlers,
      ctx_schema: f.ctx_schema,
      cacheable: f.cacheable?,
      dep_roots: f.dep_roots,
      sync:
        obj(
          default_timeout_ms: s.default_timeout_ms,
          max_timeout_ms: s.max_timeout_ms,
          decide_default_timeout_ms: s.decide_default_timeout_ms,
          decide_max_timeout_ms: s.decide_max_timeout_ms,
          fail_mode: s.fail_mode,
          allow_fail_closed: s.allow_fail_closed?,
          fanout: s.fanout,
          waits_before: s.waits_before,
          result_schema: s.result_schema,
          effects_allowed: s.effects_allowed
        ),
      background: f.background && obj(effects_allowed: f.background.effects_allowed),
      external: obj(sync: external(f, :sync), background: external(f, :background)),
      ops_allowed: obj(sync: f.ops_allowed.sync, background: f.ops_allowed.background)
    )
    |> test_json(f.test)
  end

  defp test_json(o, nil), do: o

  defp test_json(o, t),
    do:
      Jason.OrderedObject.new(
        o.values ++
          [
            test_kind: t.kind,
            test_input: sorted(t.input),
            test_example: sorted(t.example)
          ]
      )

  # deterministic key order for the generated file
  defp sorted(%{} = m),
    do: m |> Enum.sort_by(&elem(&1, 0)) |> Enum.map(fn {k, v} -> {k, sorted(v)} end) |> obj()

  defp sorted(l) when is_list(l), do: Enum.map(l, &sorted/1)
  defp sorted(v), do: v

  defp obj(kv), do: Jason.OrderedObject.new(kv)

  @doc "The deterministic `docs/reference/hooks.md` text."
  @spec reference_md() :: String.t()
  def reference_md do
    {bdt, bmt} = @bg_timeouts
    {ddt, dmt} = @durable_timeouts
    rows = Enum.map_join(@families, "\n", &md_row/1)

    """
    # Hook reference

    Generated by `mix ket.gen.hooks` from `Ket.Scripts.HookCatalog`. Do not edit by hand; the same
    data is in `packages/script-types/hooks.json`.

    Hook ids are `<family>[.background][:<key>]`, the dotted script-API path: `events.event("signup").trigger.background`
    is `events.trigger.background:signup`. Assigning to a path registers the sync variant, which the call site
    awaits up to the sync timeout; assigning to `.background` registers the async variant, never awaited
    (timeout #{ms(bdt)} / #{ms(bmt)}, durable #{ms(ddt)} / #{ms(dmt)}). Always-durable families run inside a job
    and accept `.background` as an alias. An effect not listed for a hook is rejected (`effect_rejected`).

    On error: `open` = the call site continues with its default, `closed` = the call fails, `log` = logged and the
    call site moves on, `retry` = retried as a job. Timeouts are default / max.

    External: the ids a script with runtime `external` (n8n, Node-RED, Activepieces, Windmill, any HTTP workflow)
    can handle. `reply` = the workflow's JSON answer is the result.

    | Hook id | Script API | Call site | Sync timeout | On error | Sync: call site waits before | Returns | Effects (sync) | `.background` | External | Tier |
    |---|---|---|---|---|---|---|---|---|---|---|
    #{rows}
    """
  end

  defp md_row(f) do
    s = f.sync

    cells = [
      "`#{f.id}#{if f.keyed?, do: ":<key>"}`",
      "`#{f.api}`",
      to_string(f.call_site),
      ms(s.default_timeout_ms) <> " / " <> ms(s.max_timeout_ms) <> decide(s),
      to_string(s.fail_mode) <> if(s.allow_fail_closed?, do: " (closed opt-in)", else: ""),
      s.waits_before || "—",
      code(s.result_schema),
      list(s.effects_allowed),
      background_cell(f),
      external_cell(f),
      to_string(f.tier)
    ]

    "| " <> Enum.map_join(cells, " | ", &String.replace(&1, "|", "\\|")) <> " |"
  end

  defp ms(n) when n >= 60_000 and rem(n, 60_000) == 0, do: "#{div(n, 60_000)} min"
  defp ms(n) when n >= 1_000 and rem(n, 1_000) == 0, do: "#{div(n, 1_000)} s"
  defp ms(n), do: "#{n} ms"

  defp decide(%{decide_default_timeout_ms: nil}), do: ""

  defp decide(s),
    do:
      "; #{ms(s.decide_default_timeout_ms)} / #{ms(s.decide_max_timeout_ms)} with `ai: [\"decide\"]`"

  defp code(nil), do: "—"
  defp code(t), do: "`#{t}`"

  defp list([]), do: "—"
  defp list(fx), do: Enum.map_join(fx, ", ", &"`#{&1}`")

  defp external_cell(f) do
    case {external(f, :sync), external(f, :background)} do
      {:reply, _} -> "`reply`"
      {:async, _} -> "yes"
      {nil, :async} -> "`.background`"
      _ -> "—"
    end
  end

  defp background_cell(%{no_background: true}), do: "none (sync only)"
  defp background_cell(%{always_durable?: true}), do: "alias (always durable)"
  defp background_cell(f), do: "effects: " <> list(f.background.effects_allowed)
end
