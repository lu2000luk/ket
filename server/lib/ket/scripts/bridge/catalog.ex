defmodule Ket.Scripts.Bridge.Catalog do
  @moduledoc """
  The ops catalog (03 §5.4): op name -> `{capability, handler}`. Adding an op is one line.

    * capability: `nil` (always) or the permission the invocation's `capabilities` must cover
      (`Ket.Authz.covers?/2`, so `kv:write` covers `kv:read`)
    * handler: `{module, fun}` called as `module.fun(call, args)` (`call` = the invocation's context plus `inv`,
      `deadline_mono_ms`, `request_id`; `args` = the decoded JSON object) returning `{:ok, data}` or
      `{:error, %Ket.Error{}}`; `{:op, "name"}` runs the registered Op `name` as the invocation's script actor
      (`Ket.Ops.run/4`, the Op's scope id is forced to the invocation's, 03 §16), `{:op, "name", permission}` the
      same with `permission` added to the actor's scopes for that call (a script capability standing for an Op
      permission: `policies` runs the `experiments:*` policies Ops); `{:unavailable, what}` answers
      `unavailable` ("not available yet: what").

  `invocation.complete` and the bundle route are host-only plumbing (the router serves them), not in this table.
  `config :ket, :bridge_ops, %{...}` adds entries (tests; plugins).
  """
  alias Ket.Scripts.Bridge.Events, as: Ev
  alias Ket.Scripts.Bridge.Handlers, as: H

  @catalog %{
    "config.get" => {nil, {H, :config_get}},
    "user.kv.get" => {"kv:read", {H, :user_kv_get}},
    "user.kv.cas" => {"kv:write", {H, :user_kv_cas}},
    "user.kv.incr" => {"kv:write", {H, :user_kv_incr}},
    "users.get" => {"users:read", {H, :users_get}},
    "users.get_props" => {"users:read", {H, :users_get_props}},
    "users.set_props" => {"users:write", {Ev, :users_set_props}},
    "users.event_count" => {"users:read", {H, :users_event_count}},
    "users.in_cohort" => {"users:read", {H, :users_in_cohort}},
    "events.trigger" => {"events:write", {Ev, :events_trigger}},
    "events.tail" => {"events:read", {:op, "events.tail"}},
    "groups.get" => {"users:read", {:op, "groups.get"}},
    "groups.list_types" => {"users:read", {:op, "groups.list_types"}},
    "cohorts.list" => {"cohorts:read", {:op, "cohorts.list"}},
    "cohorts.get" => {"cohorts:read", {:op, "cohorts.get"}},
    "cohorts.members" => {"cohorts:read", {:op, "cohorts.members"}},
    "insights.query" => {"insights:read", {:op, "insights.query"}},
    # 15 §10: a saved insight's result, and any insight as a file (the shim's insights.run reads its json table)
    "insights.run" => {"insights:read", {:op, "insights.run"}},
    "insights.export" => {"insights:read", {:op, "insights.export"}},
    "dashboards.export" => {"insights:read", {:op, "dashboards.export"}},
    "reports.export" => {"insights:read", {:op, "reports.export"}},
    "sql.query" => {"sql:read", {:op, "sql.query"}},
    # per-connector grants are checked by the handler (03 §12.5)
    "appdb.query" => {nil, {Ket.Scripts.Bridge.AppDb, :query}},
    "net.fetch" => {nil, {Ket.Scripts.Bridge.NetFetch, :run}},
    "ext.call" => {nil, {Ket.Scripts.ElixirHooks.Runner, :ext_call}},
    "computed.get" => {"computed:read", {H, :computed_get}},
    "computed.set" => {"computed:write", {H, :computed_set}},
    "computed.delete" => {"computed:write", {H, :computed_delete}},
    "computed.list" => {"computed:read", {:op, "computed.list"}},
    "jobs.enqueue" => {"jobs:write", {:unavailable, "script jobs, #61"}},
    # Ket.AI depends on this boundary, so its module is named at run time (no compile-time cycle)
    "ai.smart_decide" => {"ai:read", {Module.concat(["Ket", "AI", "Decide"]), :bridge}},
    # R-29 (04 §16.1): direct model inference through the AI proxy (KetWeb, named at run time like Decide)
    "ai.complete" =>
      {"ai:write", {Module.concat(["KetWeb", "AI", "ScriptInference"]), :complete}},
    "ai.inference" =>
      {"ai:write", {Module.concat(["KetWeb", "AI", "ScriptInference"]), :inference}},
    # ai.prompts.get (04 §15.1): a prompt's text or rendered messages; render is an ai:write Op of risk read
    "ai.prompts.get" => {"ai:read", {:op, "ai_prompts.render", "ai:write"}},
    "secrets.get" => {nil, {Ket.Scripts.Bridge.Secrets, :get}},
    "flags.evaluate" => {"flags:read", {H, :flags_evaluate}},
    "flags.override" => {"flags:write", {H, :flags_override}},
    "flags.get" => {"flags:read", {:op, "flags.get"}},
    "flags.list" => {"flags:read", {:op, "flags.list"}},
    "flags.set_state" => {"flags:write", {:op, "flags.set_state"}},
    "flags.get_override" => {"flags:read", {H, :flags_get_override}},
    # incremental rollouts (05 §5.1); writes are audited as the script actor
    "flags.get_rollout_plan" => {"flags:read", {:op, "flags.get_rollout_plan"}},
    "flags.list_rollout_plans" => {"flags:read", {:op, "flags.list_rollout_plans"}},
    "flags.set_rollout_plan" => {"flags:write", {:op, "flags.set_rollout_plan"}},
    "flags.pause_rollout" => {"flags:write", {:op, "flags.pause_rollout"}},
    "flags.resume_rollout" => {"flags:write", {:op, "flags.resume_rollout"}},
    "flags.cancel_rollout" => {"flags:write", {:op, "flags.cancel_rollout"}},
    "flags.advance_rollout" => {"flags:write", {:op, "flags.advance_rollout"}},
    "experiments.list" => {"experiments:read", {:op, "experiments.list"}},
    "experiments.get" => {"experiments:read", {:op, "experiments.get"}},
    "experiments.results" => {"experiments:read", {:op, "experiments.results"}},
    "experiments.readout" => {"experiments:read", {:op, "experiments.readout"}},
    "experiments.restart" => {"experiments:write", {:op, "experiments.restart"}},
    "experiments.power" => {"experiments:read", {:op, "experiments.power"}},
    "experiments.compute" => {"experiments:read", {:op, "experiments.compute"}},
    "experiments.analyze" => {"experiments:write", {:op, "experiments.analyze"}},
    "experiments.start" => {"experiments:write", {:op, "experiments.start"}},
    "experiments.stop" => {"experiments:write", {:op, "experiments.stop"}},
    "experiments.conclude" => {"experiments:write", {:op, "experiments.conclude"}},
    "metrics.list" => {"experiments:read", {:op, "metrics.list"}},
    "metrics.get" => {"experiments:read", {:op, "metrics.get"}},
    # guarded rollouts and scheduled changes (05 §5.2, §5.3)
    "flags.check_rollout_guards" => {"flags:write", {:op, "flags.check_rollout_guards"}},
    "flags.schedule_change" => {"flags:write", {:op, "flags.schedule_change"}},
    "flags.update_scheduled_change" => {"flags:write", {:op, "flags.update_scheduled_change"}},
    "flags.cancel_scheduled_change" => {"flags:write", {:op, "flags.cancel_scheduled_change"}},
    "flags.get_scheduled_change" => {"flags:read", {:op, "flags.get_scheduled_change"}},
    "flags.list_scheduled_changes" => {"flags:read", {:op, "flags.list_scheduled_changes"}},
    "policies.list" => {"policies:read", {:op, "policies.list", "experiments:read"}},
    "policies.get" => {"policies:read", {:op, "policies.get", "experiments:read"}},
    "policies.model" => {"policies:read", {:op, "policies.model", "experiments:read"}},
    "policies.models" => {"policies:read", {:op, "policies.models", "experiments:read"}},
    "policies.update" => {"policies:write", {:op, "policies.update", "experiments:write"}},
    "policies.fit" => {"policies:write", {:op, "policies.fit", "experiments:write"}},
    "policies.assignment" => {"policies:read", {:op, "policies.assignment", "experiments:read"}},
    "policies.explain" => {"policies:read", {:op, "policies.explain", "experiments:read"}},
    "policies.preview" => {"policies:read", {:op, "policies.preview", "experiments:read"}},
    "policies.results" => {"policies:read", {:op, "policies.results", "experiments:read"}},
    "policies.check" => {"policies:write", {:op, "policies.check", "experiments:write"}},
    "policies.assign" => {"policies:write", {:op, "policies.assign", "experiments:write"}},
    "policies.start" => {"policies:write", {:op, "policies.start", "experiments:write"}},
    "policies.pause" => {"policies:write", {:op, "policies.pause", "experiments:write"}},
    "policies.resume" => {"policies:write", {:op, "policies.resume", "experiments:write"}},
    "policies.halt" => {"policies:write", {:op, "policies.halt", "experiments:write"}},
    "behavior.vector" => {"users:read", {:op, "behavior.vector_get"}},
    "behavior.clusters" =>
      {"policies:read", {:op, "behavior_spaces.clusters", "experiments:read"}},
    "offers.active" => {"offers:read", {H, :offers_active}},
    "offers.grant" => {"offers:write", {H, :offers_grant}},
    "offers.revoke" => {"offers:write", {H, :offers_revoke}},
    # journeys and transactional sends reach end users: messaging:send (R-28)
    "journeys.enroll" => {"messaging:send", {:op, "journeys.enroll", "messaging:send"}},
    "messages.send" => {"messaging:send", {H, :messages_send}},
    "log.flush" => {nil, {H, :log_flush}},
    # utils.notify (12 §2.5): per-integration grants and the request-path refusal are the handler's
    "notify.send" => {nil, {Ket.Scripts.Bridge.Notify, :send}},
    # utils.scratchpad.* (03 §22): scratch runs only; the read Op of each kind checks the caller's permission
    "scratchpad.load" => {nil, {Ket.Scripts.Scratch, :load}},
    # utils.adSpend (22 §9.4): spend rows and the script source's state
    "ad_spend.upsert" => {"ad_spend:write", {:op, "ad_spend.upsert"}},
    "ad_spend.query" => {"ad_spend:read", {:op, "ad_spend.query"}},
    # utils.adSpend.report (22 §10.3, #423): ROAS with Ket's attribution
    "ad_spend.report" => {"ad_spend:read", {:op, "ad_spend.report"}},
    # utils.adSpend.diagnose / .audit (22 §10.3, §10.6, #544): readiness, source health, the UTM audit, fixes
    "ad_spend.diagnose" => {"ad_spend:read", {:op, "ad_spend.diagnose"}},
    "ad_spend.audit" => {"ad_spend:read", {:op, "ad_spend.audit"}},
    "ad_spend_sources.get_state" => {"ad_spend:write", {:op, "ad_spend_sources.get_state"}},
    "ad_spend_sources.set_state" => {"ad_spend:write", {:op, "ad_spend_sources.set_state"}},
    # utils.annotations (22 §20, #431): chart annotations, run with the insights permissions of their Ops
    "annotations.list" => {"annotations:read", {:op, "annotations.list", "insights:read"}},
    "annotations.create" => {"annotations:write", {:op, "annotations.create", "insights:write"}},
    "annotations.update" => {"annotations:write", {:op, "annotations.update", "insights:write"}},
    "annotations.delete" => {"annotations:write", {:op, "annotations.delete", "insights:write"}},
    # utils.legal (22 §18, #424): issue and look up documents, and send those of a template a
    # member approved for it (#426); signing stays with people
    "legal_documents.list" => {"legal:read", {:op, "legal_documents.list", "legal:read"}},
    "legal_documents.get" => {"legal:read", {:op, "legal_documents.get", "legal:read"}},
    "legal_documents.create" => {"legal:write", {:op, "legal_documents.create", "legal:write"}},
    "legal_envelopes.request" => {"legal:write", {:op, "legal_envelopes.request", "legal:write"}},
    # utils.metrics (26 §15.2, #554): KRM series, PromQL and the monitors; read only (configuration Ops need
    # monitors:write through their own grants)
    # utils.ket.connect(name) (21 §10, #413): the grant of each peer and the risk of its Op are the handler's; Peering
    # depends on this boundary, so its module is named at run time
    "ket_peers.info" => {"ket_peers:read", {Module.concat(["Ket", "Peering", "Script"]), :info}},
    "ket_peers.op" => {"ket_peers:read", {Module.concat(["Ket", "Peering", "Script"]), :op}},
    "ket_peers.sql" => {"ket_peers:read", {Module.concat(["Ket", "Peering", "Script"]), :sql}},
    # utils.obs (21 §4.4, §5.3); obs.promql is below, under metrics
    "obs.query" => {"obs:read", {:op, "obs.query", "analytics:read"}},
    "obs.sources" => {"obs:read", {:op, "obs.sources", "analytics:read"}},
    "obs.logql" => {"obs:read", {:op, "obs.logql", "analytics:read"}},
    "obs.traceql" => {"obs:read", {:op, "obs.traceql", "analytics:read"}},
    "krm_metrics.query" => {"metrics:read", {:op, "krm_metrics.query", "analytics:read"}},
    "krm_metrics.latest" => {"metrics:read", {:op, "krm_metrics.latest", "analytics:read"}},
    "obs.promql" => {"metrics:read", {:op, "obs.promql", "analytics:read"}},
    "krm_monitors.list" => {"metrics:read", {Ket.Scripts.Bridge.Dispatch, :krm_monitors_list}},
    "krm_monitors.get" => {"metrics:read", {:op, "krm_monitors.get", "monitors:read"}},
    # utils.railway (27 §18.1, #565): status, replicas and scale read Ket.Railway in the invocation's env (its Ops
    # are instance-level, beyond a script actor); the edge log runs its Op; scale.apply only with `railway: "admin"`
    # granted by name
    "railway.status" => {"railway:read", {Module.concat(["Ket", "Railway", "Script"]), :status}},
    "railway.replicas" =>
      {"railway:read", {Module.concat(["Ket", "Railway", "Script"]), :replicas}},
    "railway_edge.http_log" => {"railway:read", {:op, "railway_edge.http_log", "analytics:read"}},
    "railway_scale.get" =>
      {"railway:read", {Module.concat(["Ket", "Railway", "Script"]), :scale_get}},
    "railway_scale.preview" =>
      {"railway:read", {Module.concat(["Ket", "Railway", "Script"]), :scale_preview}},
    "railway_scale.apply" =>
      {"railway:admin", {Module.concat(["Ket", "Railway", "Script"]), :scale_apply}},
    # utils.cloudflare (28 §18.1, #586): the destinations, workers and Logpush jobs of the invocation's env (their Ops
    # are org or instance level); the edge log runs its Op; set_worker_export only with `cloudflare: "admin"`
    "cloudflare.destinations" =>
      {"cloudflare:read", {Module.concat(["Ket", "Cloudflare", "Script"]), :destinations}},
    "cloudflare.workers" =>
      {"cloudflare:read", {Module.concat(["Ket", "Cloudflare", "Script"]), :workers}},
    "cloudflare.logpush_jobs" =>
      {"cloudflare:read", {Module.concat(["Ket", "Cloudflare", "Script"]), :logpush_jobs}},
    "cloudflare_edge.http_log" =>
      {"cloudflare:read", {:op, "cloudflare_edge.http_log", "analytics:read"}},
    "cloudflare.set_worker_export" =>
      {"cloudflare:admin", {Module.concat(["Ket", "Cloudflare", "Script"]), :set_worker_export}},
    # utils.surveys.link (14 §10.4): a user's form link, allowed in every hook class without a capability
    "surveys.link" => {nil, {:op, "surveys.link", "surveys:read"}},
    # utils.cap.verify (12 §8): a visitor's Cap token, allowed in every hook class without a capability
    "cap.verify" => {nil, {:op, "cap.verify", "integrations:read"}}
  }

  @spec fetch(String.t()) :: {:ok, {String.t() | nil, term()}} | :error
  def fetch(op) do
    case Map.fetch(@catalog, op) do
      :error -> Map.fetch(Application.get_env(:ket, :bridge_ops, %{}), op)
      found -> found
    end
  end

  @doc "Every capability an op of this table needs (`kv:read`, `users:write`, ...)."
  def capabilities, do: for({_, {cap, _}} <- @catalog, cap != nil, uniq: true, do: cap)

  @doc "Every op name served by this table."
  def names, do: Map.keys(@catalog)
end
