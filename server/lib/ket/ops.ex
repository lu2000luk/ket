defmodule Ket.Ops do
  @moduledoc """
  Operation registry: the single source for REST, OpenAPI, MCP and agent tools (01 §9.3, R-3). Ops are declared with
  `use Ket.Op` and listed in `@ops`; `all/0` and `fetch/1` introspect the registry, `run/4` calls an Op:

  1. cast `params` to the Op's `input` schema (`invalid_input` with `details.errors [{path, message}]`)
  2. resolve the target from the scope's id field (`org_id`, `project_id`, `env_id`; `not_found` if not live; an
     `:instance` Op has none, a peer's call then belongs to its share's org); an
     `:org` Op whose input also has `env_id` (or `project_id`) set targets that environment (or project) of the org
     instead; while the instance or that environment is in maintenance mode (`Ket.Maintenance`, 13 §8.6) the call
     answers `maintenance` (503) unless the Op is `maintenance_ok`
  3. `Ket.Authz.can?/3` (`forbidden`, nothing audited); an Op's `resource_key` adds the name a key grant's `match`
     is checked against (R-19); a member actor without `org_id` and `key_id` (a dashboard session) acts in the
     target's org
  4. for `:agent`/`:mcp` actors (and a `pat`/`sat` on `/mcp`, `via: :mcp`): Ops whose `exposure` lacks that kind are refused first (`forbidden`, 07 §2.2),
     `sensitive_inputs` are refused (`input_required`, 07 §2.1) and the confirmation
     gate follows the 07 §4.7 matrix (`confirmation_required`; approvals arrive with MCP/agent)
  5. the Op's `run/3` (it gets the resolved target as `opts[:target]`), then one `audit_entries` row with `sensitive_inputs` redacted (none when `run/3` returns `{:ok, result, :unchanged}`)

  Approval gate (01 §4.5, 05 §18, `Ket.Ops.Approvals`): an `approval: true` Op whose target environment lists its
  permission in `settings.require_approval` does not run for a caller other than `system`: after steps 1-3 the
  call is stored as a pending approval request and returns `approval_required` (409) with the request in
  `details.approval_request`; models get the request instead of `confirmation_required`, since a human decides
  it. A second member's `approval_requests.approve` runs the stored call (`opts[:approval_request]`, audited with
  `approval_request` in its changes). Dry runs and `approval_exempt?/1` inputs (the kill switch turning a flag off)
  pass.

  A `:peer` actor (another Ket instance with a share key, 21 §8) passes `Ket.Ops.PeerGate` first, which gives it the
  scopes of this one call; every call of it, reads and refusals included, writes an audit row.

  A `pii_output` Op called by an actor without `pii:read` on the target also gets `opts[:mask_pii]`: the
  project's PII-tagged property keys (a `MapSet`, maybe empty) whose values it must mask (OD-26); `nil` otherwise.

  A write Op with the optional `prepare/3` callback runs it first, outside the transaction, after steps 2-4 (which
  then run again inside it).

  Write Ops run 2-5 in one `Ket.Repo.transact_write/2` transaction (IMMEDIATE on SQLite): the change and its audit
  row commit or roll back together. Called inside an outer transaction, the Op runs in a SAVEPOINT instead, so its
  failure rolls back only its own work. Read Ops (`risk: :read`) run without a transaction and are not audited,
  unless they set `audit_read: true` (06 §5.9 sensitive reads: one row with op `read:<name>`).
  Every error is a `%Ket.Error{}` (01 §9.2). Every call of an actor with a `key_id` is counted for `keys.usage`
  (`Ket.Keys.count_call/4`, #146).
  """
  use Boundary,
    deps: [
      Ket.Accounts,
      Ket.AdSpend,
      Ket.Analytics,
      Ket.Actor,
      Ket.Agent,
      Ket.Annotations,
      Ket.AI,
      Ket.AlertRules,
      Ket.Alerts,
      Ket.Audit,
      Ket.Authz,
      Ket.Backups,
      Ket.Behavior,
      Ket.Cloudflare,
      Ket.Cluster,
      Ket.Cohorts,
      Ket.Computed,
      Ket.Compliance,
      Ket.DataRequests,
      Ket.Config,
      Ket.ConfigVars,
      Ket.Connectors,
      Ket.Crashes,
      Ket.Docs,
      Ket.Error,
      Ket.Events,
      Ket.Experiments,
      Ket.Exports,
      Ket.Feedback,
      Ket.Flags,
      Ket.Forges,
      Ket.Git,
      Ket.GitSource,
      Ket.Grafana,
      Ket.Groups,
      Ket.Growth,
      Ket.Health,
      Ket.ID,
      Ket.Icons,
      Ket.Ingest,
      Ket.Insights,
      Ket.Integrations,
      Ket.Keys,
      Ket.Krm,
      Ket.Legal,
      Ket.Live,
      Ket.Maintenance,
      Ket.Messaging,
      Ket.Messaging.Sync,
      Ket.OAuth,
      Ket.Obs,
      Ket.Obs.Federation,
      Ket.Obs.Query,
      Ket.Obs.Tiles,
      Ket.Op,
      Ket.Otel,
      Ket.Peering,
      Ket.Pipelines,
      Ket.Policies,
      Ket.Proxy,
      Ket.Query,
      Ket.Railway,
      Ket.Repo,
      Ket.Roles,
      Ket.Scripts,
      Ket.Secrets,
      Ket.Revenue,
      Ket.Storage,
      Ket.Telemetry,
      Ket.Tenancy,
      Ket.Trace,
      Ket.Traces,
      Ket.Types.Icon,
      Ket.UiKit,
      Ket.UserKV,
      Ket.Users,
      Ket.Vault,
      Ket.Webhooks
    ],
    exports: [Catalog, Proposals, Reports.Runner]

  require Logger

  alias Ket.{Actor, Error, Op, Repo, Tenancy}
  alias Ket.Ops.{Approvals, PeerGate}
  alias Ket.Ops.Peering.PeersOp

  @ops [
    Ket.Ops.AdCampaignMaps.Create,
    Ket.Ops.AdCampaignMaps.Delete,
    Ket.Ops.AdCampaignMaps.List,
    Ket.Ops.AdCampaignMaps.Preview,
    Ket.Ops.AdCampaignMaps.Suggest,
    Ket.Ops.AdCampaignMaps.Update,
    Ket.Ops.AdSpend.Audit,
    Ket.Ops.AdSpend.DeleteRange,
    Ket.Ops.AdSpend.Diagnose,
    Ket.Ops.AdSpend.Query,
    Ket.Ops.AdSpend.RecomputeFx,
    Ket.Ops.AdSpend.Report,
    Ket.Ops.AdSpendSettings.Get,
    Ket.Ops.AdSpendSettings.Update,
    Ket.Ops.AdSpend.Upload,
    Ket.Ops.AdSpend.Upsert,
    Ket.Ops.AdSpendSources.Backfill,
    Ket.Ops.AdSpendSources.Create,
    Ket.Ops.AdSpendSources.Delete,
    Ket.Ops.AdSpendSources.Get,
    Ket.Ops.AdSpendSources.GetState,
    Ket.Ops.AdSpendSources.List,
    Ket.Ops.AdSpendSources.Presets,
    Ket.Ops.AdSpendSources.Repin,
    Ket.Ops.AdSpendSources.Runs,
    Ket.Ops.AdSpendSources.SetState,
    Ket.Ops.AdSpendSources.Sync,
    Ket.Ops.AdSpendSources.Templates,
    Ket.Ops.AdSpendSources.TestMapping,
    Ket.Ops.AdSpendSources.Update,
    Ket.Ops.AdSpendSources.Versions,
    Ket.Ops.AI.Aliases.Create,
    Ket.Ops.AI.Aliases.Delete,
    Ket.Ops.AI.Aliases.Get,
    Ket.Ops.AI.Aliases.List,
    Ket.Ops.AI.Aliases.Resolve,
    Ket.Ops.AI.Aliases.SetTargets,
    Ket.Ops.AI.Aliases.Update,
    Ket.Ops.AI.Batches.Cancel,
    Ket.Ops.AI.Batches.Create,
    Ket.Ops.AI.Batches.Get,
    Ket.Ops.AI.Batches.List,
    Ket.Ops.AI.Budgets.Create,
    Ket.Ops.AI.Budgets.Delete,
    Ket.Ops.AI.Budgets.Get,
    Ket.Ops.AI.Budgets.List,
    Ket.Ops.AI.Budgets.Status,
    Ket.Ops.AI.Budgets.Update,
    Ket.Ops.AI.Cache.Purge,
    Ket.Ops.AI.Cache.Stats,
    Ket.Ops.AI.Catalog.Get,
    Ket.Ops.AI.Catalog.Import,
    Ket.Ops.AI.Catalog.ImportSources,
    Ket.Ops.AI.Catalog.List,
    Ket.Ops.AI.Catalog.Override,
    Ket.Ops.AI.Catalog.Sync,
    Ket.Ops.AI.Conversations.ClearOverride,
    Ket.Ops.AI.Conversations.Get,
    Ket.Ops.AI.Conversations.GetStorage,
    Ket.Ops.AI.Conversations.List,
    Ket.Ops.AI.Conversations.SetOverride,
    Ket.Ops.AI.Conversations.SetStorage,
    Ket.Ops.AI.Decide.Run,
    Ket.Ops.AI.DirectModels.List,
    Ket.Ops.AI.DirectModels.Set,
    Ket.Ops.AI.DirectModels.GetDefault,
    Ket.Ops.AI.DirectModels.SetDefault,
    Ket.Ops.AI.Endpoints.List,
    Ket.Ops.AI.EvalDatasets.AddItems,
    Ket.Ops.AI.EvalDatasets.Create,
    Ket.Ops.AI.EvalDatasets.Delete,
    Ket.Ops.AI.EvalDatasets.DeleteItems,
    Ket.Ops.AI.EvalDatasets.Export,
    Ket.Ops.AI.EvalDatasets.Get,
    Ket.Ops.AI.EvalDatasets.HfImport,
    Ket.Ops.AI.EvalDatasets.HfPreview,
    Ket.Ops.AI.EvalDatasets.Import,
    Ket.Ops.AI.EvalDatasets.List,
    Ket.Ops.AI.EvalDatasets.ListItems,
    Ket.Ops.AI.EvalDatasets.Preprocess,
    Ket.Ops.AI.EvalDatasets.Update,
    Ket.Ops.AI.EvalResults.List,
    Ket.Ops.AI.EvalRuns.Cancel,
    Ket.Ops.AI.EvalRuns.Create,
    Ket.Ops.AI.EvalRuns.Get,
    Ket.Ops.AI.EvalRuns.List,
    Ket.Ops.AI.Evals.Score,
    Ket.Ops.AI.Evaluators.Create,
    Ket.Ops.AI.Evaluators.Delete,
    Ket.Ops.AI.Evaluators.Get,
    Ket.Ops.AI.Evaluators.List,
    Ket.Ops.AI.Evaluators.Update,
    Ket.Ops.AI.Files.Create,
    Ket.Ops.AI.Files.Delete,
    Ket.Ops.AI.Files.Get,
    Ket.Ops.AI.Files.List,
    Ket.Ops.AI.Guardrails.Create,
    Ket.Ops.AI.Guardrails.Delete,
    Ket.Ops.AI.Guardrails.Get,
    Ket.Ops.AI.Guardrails.List,
    Ket.Ops.AI.Guardrails.Reorder,
    Ket.Ops.AI.Guardrails.Update,
    Ket.Ops.AI.Jobs.Cancel,
    Ket.Ops.AI.Jobs.Get,
    Ket.Ops.AI.Jobs.List,
    Ket.Ops.AI.OnlineEvals.Create,
    Ket.Ops.AI.OnlineEvals.Delete,
    Ket.Ops.AI.OnlineEvals.Get,
    Ket.Ops.AI.OnlineEvals.List,
    Ket.Ops.AI.OnlineEvals.Update,
    Ket.Ops.AI.Playground.Run,
    Ket.Ops.AI.Playground.Stream,
    Ket.Ops.AI.Prompts.Create,
    Ket.Ops.AI.Prompts.CreateVersion,
    Ket.Ops.AI.Prompts.Delete,
    Ket.Ops.AI.Prompts.DeleteLabel,
    Ket.Ops.AI.Prompts.Get,
    Ket.Ops.AI.Prompts.GetTemplating,
    Ket.Ops.AI.Prompts.List,
    Ket.Ops.AI.Prompts.ListVersions,
    Ket.Ops.AI.Prompts.Render,
    Ket.Ops.AI.Prompts.RollbackLabel,
    Ket.Ops.AI.Prompts.SetLabel,
    Ket.Ops.AI.Prompts.SetTemplating,
    Ket.Ops.AI.Prompts.Update,
    Ket.Ops.AI.Providers.Create,
    Ket.Ops.AI.Providers.Delete,
    Ket.Ops.AI.Providers.Get,
    Ket.Ops.AI.Providers.List,
    Ket.Ops.AI.Providers.Presets,
    Ket.Ops.AI.Providers.Resolve,
    Ket.Ops.AI.Providers.SimulateConvert,
    Ket.Ops.AI.Providers.Templates,
    Ket.Ops.AI.Providers.Test,
    Ket.Ops.AI.Providers.UndoCorrection,
    Ket.Ops.AI.Providers.Update,
    Ket.Ops.AI.RateLimits.Create,
    Ket.Ops.AI.RateLimits.Delete,
    Ket.Ops.AI.RateLimits.Get,
    Ket.Ops.AI.RateLimits.List,
    Ket.Ops.AI.RateLimits.Update,
    Ket.Ops.Admin.AnalyticsInfo,
    Ket.Ops.Admin.Config,
    Ket.Ops.Admin.Health,
    Ket.Ops.Railway.ReplicasList,
    Ket.Ops.Admin.ProxyGet,
    Ket.Ops.Admin.ProxyRefresh,
    Ket.Ops.Admin.ProxyUpdate,
    Ket.Ops.Admin.Restart,
    Ket.Ops.Admin.SettingsGet,
    Ket.Ops.Admin.SettingsUpdate,
    Ket.Ops.Admin.Telemetry,
    Ket.Ops.Railway.AutoscaleCreate,
    Ket.Ops.Railway.AutoscaleDelete,
    Ket.Ops.Railway.AutoscaleEvaluate,
    Ket.Ops.Railway.AutoscaleGet,
    Ket.Ops.Railway.AutoscaleList,
    Ket.Ops.Railway.AutoscaleUpdate,
    Ket.Ops.Railway.ClusterDiagnose,
    Ket.Ops.Railway.Connect,
    Ket.Ops.Railway.DeploymentsList,
    Ket.Ops.Railway.EventsRegister,
    Ket.Ops.Railway.LimitsUpdate,
    Ket.Ops.Railway.MetricsBackfill,
    Ket.Ops.Railway.MetricsStreams,
    Ket.Ops.Railway.OAuthComplete,
    Ket.Ops.Railway.OAuthGet,
    Ket.Ops.Railway.OAuthStart,
    Ket.Ops.Railway.OAuthUpdate,
    Ket.Ops.Railway.RolesGet,
    Ket.Ops.Railway.RolesUpdate,
    Ket.Ops.Railway.ScaleApply,
    Ket.Ops.Railway.ScaleChanges,
    Ket.Ops.Railway.ScaleGet,
    Ket.Ops.Railway.ScalePreview,
    Ket.Ops.Railway.ScaleRollback,
    Ket.Ops.Railway.ServicesList,
    Ket.Ops.Railway.ServicesTrack,
    Ket.Ops.Railway.ServicesUntrack,
    Ket.Ops.Railway.ServicesUpdate,
    Ket.Ops.Railway.Status,
    Ket.Ops.Railway.TokenCheck,
    Ket.Ops.RailwayEdge.HttpLog,
    Ket.Ops.RailwayEdge.HttpLogInstance,
    Ket.Ops.RailwayEdge.List,
    Ket.Ops.RailwayEdge.ListInstance,
    Ket.Ops.RailwayEdge.SettingsGet,
    Ket.Ops.RailwayEdge.SettingsUpdate,
    Ket.Ops.Railway.SettingsApply,
    Ket.Ops.Railway.SettingsCheck,
    Ket.Ops.Railway.TracingPreset,
    Ket.Ops.Railway.UsageGet,
    Ket.Ops.Agent.ChangesGet,
    Ket.Ops.Agent.EventsList,
    Ket.Ops.Agent.MessagesSend,
    Ket.Ops.Agent.ProposalsDecide,
    Ket.Ops.Agent.ProposalsUndo,
    Ket.Ops.Agent.ResultsGet,
    Ket.Ops.Agent.RunsCancel,
    Ket.Ops.Agent.RunsCreate,
    Ket.Ops.Agent.RunsGet,
    Ket.Ops.Agent.RunsList,
    Ket.Ops.Agent.RunsUpdate,
    Ket.Ops.Agent.SettingsGet,
    Ket.Ops.Agent.SettingsUpdate,
    Ket.Ops.AlertIncidents.Ack,
    Ket.Ops.AlertIncidents.Get,
    Ket.Ops.AlertIncidents.List,
    Ket.Ops.AlertIncidents.NotifyTest,
    Ket.Ops.AlertIncidents.Resolve,
    Ket.Ops.AlertRules.Create,
    Ket.Ops.AlertRules.Delete,
    Ket.Ops.AlertRules.Get,
    Ket.Ops.AlertRules.List,
    Ket.Ops.AlertRules.Metrics,
    Ket.Ops.AlertRules.Mute,
    Ket.Ops.AlertRules.Test,
    Ket.Ops.AlertRules.Update,
    Ket.Ops.AlertSettings.Get,
    Ket.Ops.AlertSettings.Update,
    Ket.Ops.Analytics.Freeze,
    Ket.Ops.Analytics.FreezeStatus,
    Ket.Ops.Analytics.Unfreeze,
    Ket.Ops.ApprovalRequests.Approve,
    Ket.Ops.ApprovalRequests.Get,
    Ket.Ops.ApprovalRequests.List,
    Ket.Ops.ApprovalRequests.Reject,
    Ket.Ops.Audit.Checkpoints,
    Ket.Ops.Audit.Export,
    Ket.Ops.Audit.List,
    Ket.Ops.Audit.Verify,
    Ket.Ops.AuditSinks.Create,
    Ket.Ops.AuditSinks.Delete,
    Ket.Ops.AuditSinks.Get,
    Ket.Ops.AuditSinks.List,
    Ket.Ops.AuditSinks.Test,
    Ket.Ops.AuditSinks.Update,
    Ket.Ops.Backups.Create,
    Ket.Ops.Backups.Delete,
    Ket.Ops.Backups.Download,
    Ket.Ops.Backups.Get,
    Ket.Ops.Backups.Inspect,
    Ket.Ops.Backups.List,
    Ket.Ops.Backups.UploadUrl,
    Ket.Ops.Backups.Verify,
    Ket.Ops.BackupPlans.Create,
    Ket.Ops.BackupPlans.Delete,
    Ket.Ops.BackupPlans.Get,
    Ket.Ops.BackupPlans.List,
    Ket.Ops.BackupPlans.Rescan,
    Ket.Ops.BackupPlans.RunNow,
    Ket.Ops.BackupPlans.Update,
    Ket.Ops.Restores.Cancel,
    Ket.Ops.Restores.Create,
    Ket.Ops.Restores.Get,
    Ket.Ops.Restores.List,
    Ket.Ops.Maintenance.Get,
    Ket.Ops.Maintenance.Set,
    Ket.Ops.AI.Requests.Get,
    Ket.Ops.AI.Requests.GetBody,
    Ket.Ops.AI.Requests.List,
    Ket.Ops.AI.Settings.Get,
    Ket.Ops.AI.Settings.Update,
    Ket.Ops.AI.Spend.Cache,
    Ket.Ops.AI.Spend.Current,
    Ket.Ops.AI.Spend.Query,
    Ket.Ops.AI.RequestPresets.Create,
    Ket.Ops.AI.RequestPresets.Delete,
    Ket.Ops.AI.RequestPresets.DeleteLabel,
    Ket.Ops.AI.RequestPresets.Get,
    Ket.Ops.AI.RequestPresets.List,
    Ket.Ops.AI.RequestPresets.Render,
    Ket.Ops.AI.RequestPresets.SetLabel,
    Ket.Ops.AI.RequestPresets.Update,
    Ket.Ops.AI.RequestPresets.Versions,
    Ket.Ops.AI.RoutingRules.Create,
    Ket.Ops.AI.RoutingRules.Delete,
    Ket.Ops.AI.RoutingRules.Get,
    Ket.Ops.AI.RoutingRules.List,
    Ket.Ops.AI.RoutingRules.Reorder,
    Ket.Ops.AI.RoutingRules.Update,
    Ket.Ops.AI.Status.Get,
    Ket.Ops.AI.VirtualKeys.Create,
    Ket.Ops.AI.VirtualKeys.Get,
    Ket.Ops.AI.VirtualKeys.List,
    Ket.Ops.AI.VirtualKeys.Revoke,
    Ket.Ops.AI.VirtualKeys.Update,
    Ket.Ops.AI.SearchProviders.Create,
    Ket.Ops.AI.SearchProviders.Delete,
    Ket.Ops.AI.SearchProviders.Get,
    Ket.Ops.AI.SearchProviders.List,
    Ket.Ops.AI.SearchProviders.Test,
    Ket.Ops.AI.SearchProviders.Update,
    Ket.Ops.AI.Satisfaction.Evaluate,
    Ket.Ops.AI.Satisfaction.GetEstimates,
    Ket.Ops.AI.Satisfaction.GetSettings,
    Ket.Ops.AI.Satisfaction.ModelStatus,
    Ket.Ops.AI.Satisfaction.Retrain,
    Ket.Ops.AI.Satisfaction.Summary,
    Ket.Ops.AI.Satisfaction.UpdateSettings,
    Ket.Ops.Behavior.VectorGet,
    Ket.Ops.BehaviorSpaces.Clusters,
    Ket.Ops.BehaviorSpaces.Create,
    Ket.Ops.BehaviorSpaces.Delete,
    Ket.Ops.BehaviorSpaces.Get,
    Ket.Ops.BehaviorSpaces.List,
    Ket.Ops.BehaviorSpaces.Models,
    Ket.Ops.BehaviorSpaces.Recompute,
    Ket.Ops.BehaviorSpaces.Status,
    Ket.Ops.BehaviorSpaces.Update,
    Ket.Ops.BehaviorSpaces.Vectors,
    Ket.Ops.CrmSync.DestinationsCreate,
    Ket.Ops.CrmSync.DestinationsGet,
    Ket.Ops.CrmSync.DestinationsList,
    Ket.Ops.CrmSync.DestinationsRemove,
    Ket.Ops.CrmSync.DestinationsTest,
    Ket.Ops.CrmSync.DestinationsUpdate,
    Ket.Ops.CrmSync.SyncsCreate,
    Ket.Ops.CrmSync.SyncsDelete,
    Ket.Ops.CrmSync.SyncsGet,
    Ket.Ops.CrmSync.SyncsList,
    Ket.Ops.CrmSync.SyncsMembers,
    Ket.Ops.CrmSync.SyncsPause,
    Ket.Ops.CrmSync.SyncsPreview,
    Ket.Ops.CrmSync.SyncsResume,
    Ket.Ops.CrmSync.SyncsRun,
    Ket.Ops.CrmSync.SyncsUpdate,
    Ket.Ops.Cloudflare.Connect,
    Ket.Ops.Cloudflare.Remove,
    Ket.Ops.Cloudflare.Status,
    Ket.Ops.Cloudflare.TokenCheck,
    Ket.Ops.CloudflareCrons.List,
    Ket.Ops.CloudflareDestinations.Adopt,
    Ket.Ops.CloudflareDestinations.Create,
    Ket.Ops.CloudflareDestinations.Delete,
    Ket.Ops.CloudflareDestinations.Get,
    Ket.Ops.CloudflareDestinations.Guide,
    Ket.Ops.CloudflareDestinations.List,
    Ket.Ops.CloudflareDestinations.RotateKey,
    Ket.Ops.CloudflareDestinations.Update,
    Ket.Ops.CloudflareEdge.HttpLog,
    Ket.Ops.CloudflareEdge.HttpLogInstance,
    Ket.Ops.CloudflareLogpush.Adopt,
    Ket.Ops.CloudflareLogpush.Create,
    Ket.Ops.CloudflareLogpush.Delete,
    Ket.Ops.CloudflareLogpush.Get,
    Ket.Ops.CloudflareLogpush.Guide,
    Ket.Ops.CloudflareLogpush.List,
    Ket.Ops.CloudflareLogpush.RotateKey,
    Ket.Ops.CloudflareLogpush.Update,
    Ket.Ops.CloudflareMetrics.Backfill,
    Ket.Ops.CloudflareMetrics.Streams,
    Ket.Ops.CloudflareTail.Attach,
    Ket.Ops.CloudflareTail.Create,
    Ket.Ops.CloudflareTail.Detach,
    Ket.Ops.CloudflareTail.Guide,
    Ket.Ops.CloudflareUsage.Get,
    Ket.Ops.CloudflareWorkers.Disable,
    Ket.Ops.CloudflareWorkers.Enable,
    Ket.Ops.CloudflareWorkers.List,
    Ket.Ops.CloudflareWorkers.Track,
    Ket.Ops.CloudflareWorkers.Untrack,
    Ket.Ops.CloudflareZones.List,
    Ket.Ops.CloudflareZones.SetTracing,
    Ket.Ops.CloudflareZones.Tracing,
    Ket.Ops.Cohorts.Create,
    Ket.Ops.Cohorts.CreateFromInsight,
    Ket.Ops.Cohorts.Delete,
    Ket.Ops.Cohorts.Duplicate,
    Ket.Ops.Cohorts.Export,
    Ket.Ops.Cohorts.Get,
    Ket.Ops.Cohorts.ImportCsv,
    Ket.Ops.Cohorts.List,
    Ket.Ops.Cohorts.Materialize,
    Ket.Ops.Cohorts.MemberOf,
    Ket.Ops.Cohorts.Members,
    Ket.Ops.Cohorts.SizeHistory,
    Ket.Ops.Cohorts.Update,
    Ket.Ops.Computed.Define,
    Ket.Ops.Computed.Delete,
    Ket.Ops.Computed.Get,
    Ket.Ops.Computed.List,
    Ket.Ops.Computed.Set,
    Ket.Ops.ConfigVars.Create,
    Ket.Ops.ConfigVars.Delete,
    Ket.Ops.ConfigVars.Get,
    Ket.Ops.ConfigVars.List,
    Ket.Ops.ConfigVars.Resolve,
    Ket.Ops.ConfigVars.SetValue,
    Ket.Ops.ConfigVars.UnsetValue,
    Ket.Ops.ConfigVars.Update,
    Ket.Ops.ConnectorSettings.Get,
    Ket.Ops.ConnectorSettings.Update,
    Ket.Ops.Connectors.Configure,
    Ket.Ops.Connectors.Create,
    Ket.Ops.Connectors.Delete,
    Ket.Ops.Connectors.Get,
    Ket.Ops.Connectors.List,
    Ket.Ops.Connectors.Query,
    Ket.Ops.Connectors.Test,
    Ket.Ops.Connectors.Unconfigure,
    Ket.Ops.Connectors.Update,
    Ket.Ops.ConsentConfigs.Get,
    Ket.Ops.CrashSettings.Get,
    Ket.Ops.CrashSettings.Update,
    Ket.Ops.Obs.ApiSettingsGet,
    Ket.Ops.Obs.ApiSettingsUpdate,
    Ket.Ops.Obs.ConnectSnippet,
    Ket.Ops.Obs.PromQL,
    Ket.Ops.Obs.TraceQL,
    Ket.Ops.Peering.SharesList,
    Ket.Ops.Peering.SharesGet,
    Ket.Ops.Peering.SharesCreate,
    Ket.Ops.Peering.SharesUpdate,
    Ket.Ops.Peering.SharesRevoke,
    Ket.Ops.Peering.SharesRotateKey,
    Ket.Ops.Peering.SharesUsage,
    Ket.Ops.Peering.SharesPreview,
    Ket.Ops.Peering.RequestsList,
    Ket.Ops.Peering.RequestsGet,
    Ket.Ops.Peering.RequestsApprove,
    Ket.Ops.Peering.RequestsReject,
    Ket.Ops.Peering.SettingsGet,
    Ket.Ops.Peering.SettingsUpdate,
    Ket.Ops.Peering.RequestCreate,
    Ket.Ops.Peering.RequestStatus,
    Ket.Ops.Peering.Hello,
    Ket.Ops.Peering.PeeringOps,
    Ket.Ops.Peering.Call,
    Ket.Ops.Peering.Query,
    Ket.Ops.Peering.ObsQuery,
    Ket.Ops.Peering.Export,
    Ket.Ops.Peering.DsrLog,
    Ket.Ops.Peering.DsrForward,
    Ket.Ops.Peering.AlertsPush,
    Ket.Ops.Peering.PeersPair,
    Ket.Ops.Peering.PeersPairStatus,
    Ket.Ops.Peering.PeersPairings,
    Ket.Ops.Peering.PeersHandshake,
    Ket.Ops.Peering.PeersOps,
    Ket.Ops.Peering.PeersOp,
    Ket.Ops.Peering.PeersSQL,
    Ket.Ops.Peering.PeersQuery,
    Ket.Ops.Krm.MonitorsList,
    Ket.Ops.Krm.MonitorsGet,
    Ket.Ops.Krm.MonitorsStatus,
    Ket.Ops.Krm.MonitorsCreate,
    Ket.Ops.Krm.MonitorsUpdate,
    Ket.Ops.Krm.MonitorsDelete,
    Ket.Ops.Krm.MonitorsEnable,
    Ket.Ops.Krm.MonitorsDisable,
    Ket.Ops.Krm.MonitorsInstallCommands,
    Ket.Ops.Krm.MonitorsTokens,
    Ket.Ops.Krm.MonitorsRotateToken,
    Ket.Ops.Krm.MonitorsRevokeToken,
    Ket.Ops.Krm.ProfilesList,
    Ket.Ops.Krm.ProfilesGet,
    Ket.Ops.Krm.ProfilesCreate,
    Ket.Ops.Krm.ProfilesUpdate,
    Ket.Ops.Krm.ProfilesDelete,
    Ket.Ops.Krm.ProfilesReorder,
    Ket.Ops.Krm.ConfigGet,
    Ket.Ops.Krm.ConfigUpdate,
    Ket.Ops.Krm.ConfigValidate,
    Ket.Ops.Krm.ConfigVersions,
    Ket.Ops.Krm.ConfigDiff,
    Ket.Ops.Krm.ConfigRollback,
    Ket.Ops.Krm.ConfigSchema,
    Ket.Ops.Krm.SettingsGet,
    Ket.Ops.Krm.SettingsUpdate,
    Ket.Ops.Krm.EnrollmentList,
    Ket.Ops.Krm.EnrollmentCreate,
    Ket.Ops.Krm.EnrollmentRevoke,
    Ket.Ops.Krm.RuntimesDetected,
    Ket.Ops.Krm.SelfGet,
    Ket.Ops.Krm.SelfEnable,
    Ket.Ops.Krm.SelfDisable,
    Ket.Ops.Krm.InstanceSettingsGet,
    Ket.Ops.Krm.InstanceSettingsUpdate,
    Ket.Ops.Krm.DownloadsList,
    Ket.Ops.Krm.Hello,
    Ket.Ops.Krm.ConfigPoll,
    Ket.Ops.Krm.ConfigAck,
    Ket.Ops.Krm.StatusReport,
    Ket.Ops.Obs.PushGuide,
    Ket.Ops.Obs.LogQL,
    Ket.Ops.Obs.EsSearch,
    Ket.Ops.ProductMetrics.Create,
    Ket.Ops.ProductMetrics.Delete,
    Ket.Ops.ProductMetrics.Get,
    Ket.Ops.ProductMetrics.List,
    Ket.Ops.ProductMetrics.Preview,
    Ket.Ops.ProductMetrics.Sources,
    Ket.Ops.ProductMetrics.Update,
    Ket.Ops.ProductMetrics.Values,
    Ket.Ops.Obs.ImportTrace,
    Ket.Ops.Obs.Query,
    Ket.Ops.Obs.Sources,
    Ket.Ops.Krm.Ingest,
    Ket.Ops.Krm.MetricsCatalog,
    Ket.Ops.Krm.MetricsNames,
    Ket.Ops.Krm.MetricsLabels,
    Ket.Ops.Krm.MetricsSeries,
    Ket.Ops.Krm.MetricsQuery,
    Ket.Ops.Krm.MetricsLatest,
    Ket.Ops.Krm.MetricsProcesses,
    Ket.Ops.Krm.MetricsContainers,
    Ket.Ops.Krm.MetricsRuntimes,
    Ket.Ops.Krm.MetricsChecks,
    Ket.Ops.Krm.MetricsPreset,
    Ket.Ops.GrafanaDashboards.List,
    Ket.Ops.GrafanaDashboards.Get,
    Ket.Ops.GrafanaDashboards.Preview,
    Ket.Ops.GrafanaDashboards.Generate,
    Ket.Ops.GrafanaDashboards.Sync,
    Ket.Ops.GrafanaDashboards.Update,
    Ket.Ops.GrafanaDashboards.Detach,
    Ket.Ops.GrafanaDashboards.Delete,
    Ket.Ops.GrafanaDashboards.ProvisionDatasources,
    Ket.Ops.Obs.Tile,
    Ket.Ops.ForwardRules.List,
    Ket.Ops.ForwardRules.Get,
    Ket.Ops.ForwardRules.Create,
    Ket.Ops.ForwardRules.Update,
    Ket.Ops.ForwardRules.Delete,
    Ket.Ops.ForwardRules.Reorder,
    Ket.Ops.ForwardRules.Preview,
    Ket.Ops.ForwardRules.Stats,
    Ket.Ops.OtelSettings.Get,
    Ket.Ops.OtelSettings.Update,
    Ket.Ops.TracingSettings.Get,
    Ket.Ops.TracingSettings.Update,
    Ket.Ops.Otel.LogsSearch,
    Ket.Ops.Otel.MetricsNames,
    Ket.Ops.Otel.MetricsQuery,
    Ket.Ops.Otel.TracesGet,
    Ket.Ops.Otel.TracesList,
    Ket.Ops.CrashAlertRules.Create,
    Ket.Ops.CrashAlertRules.Delete,
    Ket.Ops.CrashAlertRules.Deliveries,
    Ket.Ops.CrashAlertRules.Get,
    Ket.Ops.CrashAlertRules.List,
    Ket.Ops.CrashAlertRules.Test,
    Ket.Ops.CrashAlertRules.Update,
    Ket.Ops.Crashes.Context,
    Ket.Ops.Crashes.Get,
    Ket.Ops.Crashes.List,
    Ket.Ops.Attachments.Get,
    Ket.Ops.Crashes.SpoolStatus,
    Ket.Ops.Crashes.Symbolicate,
    Ket.Ops.Crashes.SymbolizerStatus,
    Ket.Ops.Docs.Activate,
    Ket.Ops.Docs.BundlesDelete,
    Ket.Ops.Docs.BundlesList,
    Ket.Ops.Docs.McpTest,
    Ket.Ops.Docs.Read,
    Ket.Ops.Docs.Refresh,
    Ket.Ops.Docs.ScriptApi,
    Ket.Ops.Docs.Search,
    Ket.Ops.Docs.Sections,
    Ket.Ops.Docs.Status,
    Ket.Ops.Dashboards.AddTile,
    Ket.Ops.Dashboards.Create,
    Ket.Ops.Dashboards.CreateFromTemplate,
    Ket.Ops.Dashboards.Delete,
    Ket.Ops.Dashboards.Export,
    Ket.Ops.Dashboards.ExportGrafana,
    Ket.Ops.Dashboards.Get,
    Ket.Ops.Dashboards.ImportGrafana,
    Ket.Ops.Dashboards.ImportGrafanaPreview,
    Ket.Ops.Dashboards.LayoutUpdate,
    Ket.Ops.Dashboards.List,
    Ket.Ops.Dashboards.RemoveTile,
    Ket.Ops.Dashboards.Run,
    Ket.Ops.Dashboards.RunAction,
    Ket.Ops.Dashboards.Templates,
    Ket.Ops.Dashboards.Update,
    Ket.Ops.Dashboards.VariablesUpdate,
    Ket.Ops.Dashboards.SetLive,
    Ket.Ops.Dashboards.View,
    Ket.Ops.Dashboards.ViewReset,
    Ket.Ops.Dashboards.Views,
    Ket.Ops.Dashboards.ViewSave,
    Ket.Ops.Dashboards.Widgets,
    Ket.Ops.RequestTraces.Export,
    Ket.Ops.RequestTraces.Get,
    Ket.Ops.RequestTraces.GetInstance,
    Ket.Ops.RequestTraces.InstanceGet,
    Ket.Ops.RequestTraces.InstanceUpdate,
    Ket.Ops.RequestTraces.List,
    Ket.Ops.RequestTraces.ListInstance,
    Ket.Ops.RequestTraces.SettingsGet,
    Ket.Ops.RequestTraces.SettingsUpdate,
    Ket.Ops.RequestTraces.Test,
    Ket.Ops.RequestTraces.Variables,
    Ket.Ops.Reports.Create,
    Ket.Ops.Reports.Delete,
    Ket.Ops.Reports.Export,
    Ket.Ops.Reports.Get,
    Ket.Ops.Reports.List,
    Ket.Ops.Reports.RunNow,
    Ket.Ops.Reports.Runs.Get,
    Ket.Ops.Reports.Runs.List,
    Ket.Ops.Reports.Runs.Share,
    Ket.Ops.Reports.Runs.Shared,
    Ket.Ops.Reports.Runs.Unshare,
    Ket.Ops.Reports.Update,
    Ket.Ops.Artifacts.CreateUpload,
    Ket.Ops.Artifacts.Delete,
    Ket.Ops.Artifacts.Finalize,
    Ket.Ops.Artifacts.Get,
    Ket.Ops.Artifacts.GetUpload,
    Ket.Ops.Artifacts.List,
    Ket.Ops.Artifacts.ListUploads,
    Ket.Ops.Issues.List,
    Ket.Ops.Issues.Get,
    Ket.Ops.Issues.Update,
    Ket.Ops.Issues.BulkUpdate,
    Ket.Ops.Issues.Merge,
    Ket.Ops.Issues.Comment,
    Ket.Ops.Issues.Activities,
    Ket.Ops.Issues.Link,
    Ket.Ops.Issues.Trends,
    Ket.Ops.Issues.Tags,
    Ket.Ops.OAuthGrants.List,
    Ket.Ops.OAuthGrants.Revoke,
    Ket.Ops.Proposals.Approve,
    Ket.Ops.Proposals.Get,
    Ket.Ops.Proposals.List,
    Ket.Ops.Proposals.Reject,
    Ket.Ops.Releases.Create,
    Ket.Ops.Releases.List,
    Ket.Ops.Releases.Deploy,
    Ket.Ops.Releases.Deploys,
    Ket.Ops.Releases.Health,
    Ket.Ops.Releases.Commits,
    Ket.Ops.ReleaseSources.Get,
    Ket.Ops.ReleaseSources.Update,
    Ket.Ops.ReleaseSources.SyncNow,
    Ket.Ops.ArtifactSources.Get,
    Ket.Ops.ArtifactSources.Update,
    Ket.Ops.ArtifactSources.SyncNow,
    Ket.Ops.Forges.PreviewRules,
    Ket.Ops.GroupingRules.Get,
    Ket.Ops.GroupingRules.Update,
    Ket.Ops.GroupingRules.OwnershipGet,
    Ket.Ops.GroupingRules.OwnershipUpdate,
    Ket.Ops.Feedback.BulkUpdate,
    Ket.Ops.Feedback.Create,
    Ket.Ops.Feedback.Get,
    Ket.Ops.Feedback.List,
    Ket.Ops.Feedback.SuggestTriage,
    Ket.Ops.Feedback.Triage,
    Ket.Ops.Feedback.Update,
    Ket.Ops.FeedbackClusters.Get,
    Ket.Ops.FeedbackClusters.LinkIssue,
    Ket.Ops.FeedbackClusters.List,
    Ket.Ops.FeedbackClusters.Update,
    Ket.Ops.FeedbackSettings.Get,
    Ket.Ops.FeedbackSettings.Update,
    Ket.Ops.Findings.Get,
    Ket.Ops.Findings.List,
    Ket.Ops.Findings.Scan,
    Ket.Ops.Findings.SettingsGet,
    Ket.Ops.Findings.SettingsUpdate,
    Ket.Ops.Findings.Update,
    Ket.Ops.Digests.Generate,
    Ket.Ops.Digests.Get,
    Ket.Ops.Digests.List,
    Ket.Ops.Digests.SettingsGet,
    Ket.Ops.Digests.SettingsUpdate,
    # 22 §18 (#424): legal documents
    Ket.Ops.Legal.AssistRun,
    Ket.Ops.Legal.TemplatesList,
    Ket.Ops.Legal.TemplatesGet,
    Ket.Ops.Legal.TemplatesVersions,
    Ket.Ops.Legal.TemplatesDiff,
    Ket.Ops.Legal.TemplatesCreate,
    Ket.Ops.Legal.TemplatesUpdate,
    Ket.Ops.Legal.TemplatesPublish,
    Ket.Ops.Legal.TemplatesDuplicate,
    Ket.Ops.Legal.TemplatesDelete,
    Ket.Ops.Legal.TemplatesPreview,
    Ket.Ops.Legal.PartiesList,
    Ket.Ops.Legal.PartiesGet,
    Ket.Ops.Legal.PartiesCreate,
    Ket.Ops.Legal.PartiesUpdate,
    Ket.Ops.Legal.PartiesDelete,
    Ket.Ops.Legal.DocumentsList,
    Ket.Ops.Legal.DocumentsGet,
    Ket.Ops.Legal.DocumentsVersions,
    Ket.Ops.Legal.DocumentsDiff,
    Ket.Ops.Legal.DocumentsDownload,
    Ket.Ops.Legal.DocumentsCreate,
    Ket.Ops.Legal.DocumentsUpdate,
    Ket.Ops.Legal.DocumentsRender,
    Ket.Ops.Legal.DocumentsCreateFromPdf,
    Ket.Ops.Legal.DocumentsArchive,
    Ket.Ops.Legal.FactsGet,
    Ket.Ops.Legal.FactsDiff,
    Ket.Ops.Legal.SettingsGet,
    Ket.Ops.Legal.SettingsUpdate,
    # 22 §13 (#425): public documents, sub-processors and their notices, the record of processing
    Ket.Ops.Legal.DocumentsPublish,
    Ket.Ops.Legal.DocumentsUnpublish,
    Ket.Ops.Legal.DocumentsVoid,
    Ket.Ops.Legal.DocumentsPublicUrl,
    Ket.Ops.Legal.SubprocessorsList,
    Ket.Ops.Legal.SubprocessorsUpdateEntry,
    Ket.Ops.Legal.SubprocessorsPublishNotice,
    Ket.Ops.Legal.SubscribersList,
    Ket.Ops.Legal.SubscribersRemove,
    Ket.Ops.Legal.RopaGet,
    Ket.Ops.Legal.RopaExport,
    Ket.Ops.Legal.RopaUpdateManual,
    Ket.Ops.Legal.RequestsList,
    Ket.Ops.Legal.RequestsGet,
    Ket.Ops.Legal.RequestsApprove,
    Ket.Ops.Legal.RequestsReject,
    Ket.Ops.Legal.RequestsMarkSpam,
    Ket.Ops.Legal.RequestsResendVerification,
    Ket.Ops.Legal.RequestPagesList,
    Ket.Ops.Legal.RequestPagesGet,
    Ket.Ops.Legal.RequestPagesCreate,
    Ket.Ops.Legal.RequestPagesUpdate,
    Ket.Ops.Legal.RequestPagesPublish,
    Ket.Ops.Legal.RequestPagesClose,
    Ket.Ops.Legal.RequestPagesDelete,
    Ket.Ops.Legal.RequestPagesPreview,
    Ket.Ops.Legal.RequestPagesEmbedCode,
    # 22 §14 (#426): built-in e-signature
    Ket.Ops.Legal.EnvelopesList,
    Ket.Ops.Legal.EnvelopesGet,
    Ket.Ops.Legal.EnvelopesTrail,
    Ket.Ops.Legal.EnvelopesVerify,
    Ket.Ops.Legal.EnvelopesDownload,
    Ket.Ops.Legal.EnvelopesCreate,
    Ket.Ops.Legal.EnvelopesUpdate,
    Ket.Ops.Legal.EnvelopesSend,
    Ket.Ops.Legal.EnvelopesRemind,
    Ket.Ops.Legal.EnvelopesVoid,
    Ket.Ops.Legal.EnvelopesCountersign,
    Ket.Ops.Legal.EnvelopesRequest,
    Ket.Ops.Legal.EnvelopesSigningUrl,
    Ket.Ops.Legal.SettingsSetSignature,
    Ket.Ops.Legal.SettingsDeleteSignature,
    Ket.Ops.Legal.SettingsSetSeal,
    Ket.Ops.Legal.SettingsDeleteSeal,
    Ket.Ops.Legal.VerifyHash,
    # 22 §19-§20 (#431): chart annotations
    Ket.Ops.Annotations.List,
    Ket.Ops.Annotations.Get,
    Ket.Ops.Annotations.Create,
    Ket.Ops.Annotations.Update,
    Ket.Ops.Annotations.Delete,
    Ket.Ops.Annotations.Hide,
    Ket.Ops.Annotations.Unhide,
    Ket.Ops.Annotations.SettingsGet,
    Ket.Ops.Annotations.SettingsUpdate,
    Ket.Ops.Surveys.Create,
    Ket.Ops.Surveys.Delete,
    Ket.Ops.Surveys.Evaluate,
    Ket.Ops.Surveys.Get,
    Ket.Ops.Surveys.List,
    Ket.Ops.Surveys.Results,
    Ket.Ops.Surveys.SetState,
    Ket.Ops.Surveys.SubmitTest,
    Ket.Ops.Surveys.Update,
    Ket.Ops.Surveys.LinkForm,
    Ket.Ops.Surveys.UpdateMapping,
    Ket.Ops.Surveys.UnlinkForm,
    Ket.Ops.Surveys.ImportNow,
    Ket.Ops.Surveys.ImportRuns,
    Ket.Ops.Surveys.Link,
    Ket.Ops.Forms.List,
    Ket.Ops.Forms.Preview,
    Ket.Ops.ConsentConfigs.Update,
    Ket.Ops.ConsentRecords.List,
    Ket.Ops.ElixirHooks.Create,
    Ket.Ops.ElixirHooks.Delete,
    Ket.Ops.ElixirHooks.Get,
    Ket.Ops.ElixirHooks.List,
    Ket.Ops.ElixirHooks.Load,
    Ket.Ops.ElixirHooks.Test,
    Ket.Ops.ElixirHooks.Unload,
    Ket.Ops.DeployRequests.Approve,
    Ket.Ops.DeployRequests.Get,
    Ket.Ops.DeployRequests.List,
    Ket.Ops.DeployRequests.Reject,
    Ket.Ops.EnvDataKeys.List,
    Ket.Ops.EnvDataKeys.Rotate,
    Ket.Ops.Environments.Create,
    Ket.Ops.Environments.Get,
    Ket.Ops.Environments.IdentityGet,
    Ket.Ops.Environments.IdentityRotate,
    Ket.Ops.Environments.IdentityUpdate,
    Ket.Ops.Environments.List,
    Ket.Ops.Environments.ProtectionUpdate,
    Ket.Ops.Environments.SetIdentityLink,
    Ket.Ops.Environments.Update,
    Ket.Ops.EventPermissions.Delete,
    Ket.Ops.EventPermissions.List,
    Ket.Ops.EventPermissions.Set,
    Ket.Ops.Events.Capture,
    Ket.Ops.Events.GetDefinition,
    Ket.Ops.Events.ListDefinitions,
    Ket.Ops.Events.List,
    Ket.Ops.Events.ListProperties,
    Ket.Ops.Events.Tail,
    Ket.Ops.Events.UpdateDefinition,
    Ket.Ops.Events.UpdateProperty,
    Ket.Ops.Events.Volume,
    Ket.Ops.Flags.AdvanceRollout,
    Ket.Ops.Flags.Archive,
    Ket.Ops.Flags.CancelRollout,
    Ket.Ops.Flags.CancelScheduledChange,
    Ket.Ops.Flags.CheckLifecycle,
    Ket.Ops.Flags.CheckRolloutGuards,
    Ket.Ops.Flags.ClearFlagOverrides,
    Ket.Ops.Flags.ClearUserOverride,
    Ket.Ops.Flags.CodeRefs,
    Ket.Ops.Flags.CopyState,
    Ket.Ops.Flags.Create,
    Ket.Ops.Flags.Diff,
    Ket.Ops.Flags.DryRun,
    Ket.Ops.Flags.Evaluate,
    Ket.Ops.Flags.Explain,
    Ket.Ops.Flags.Exposures,
    Ket.Ops.Flags.Get,
    Ket.Ops.Flags.GetRolloutPlan,
    Ket.Ops.Flags.GetScheduledChange,
    Ket.Ops.Flags.List,
    Ket.Ops.Flags.ListFlagOverrides,
    Ket.Ops.Flags.ListOverrideHistory,
    Ket.Ops.Flags.ListRevisions,
    Ket.Ops.Flags.ListRolloutPlans,
    Ket.Ops.Flags.ListScheduledChanges,
    Ket.Ops.Flags.ListUserOverrides,
    Ket.Ops.Flags.PauseRollout,
    Ket.Ops.Flags.Restore,
    Ket.Ops.Flags.RestoreRevision,
    Ket.Ops.Flags.ResumeRollout,
    Ket.Ops.Flags.ScheduleChange,
    Ket.Ops.Flags.SetRolloutPlan,
    Ket.Ops.Flags.SetState,
    Ket.Ops.Flags.SetUserOverride,
    Ket.Ops.Flags.StaleReport,
    Ket.Ops.Flags.Toggle,
    Ket.Ops.Flags.Update,
    Ket.Ops.Flags.UpdateDefinition,
    Ket.Ops.Flags.UpdateScheduledChange,
    Ket.Ops.Flags.UploadCodeRefs,
    Ket.Ops.Flags.UploadTargets,
    Ket.Ops.Git.Blame,
    Ket.Ops.Git.BlobsGet,
    Ket.Ops.Git.BranchesCreate,
    Ket.Ops.Git.BranchesDelete,
    Ket.Ops.Git.BranchesPromote,
    Ket.Ops.Git.CommitsCreate,
    Ket.Ops.Git.CommitsGet,
    Ket.Ops.Git.LastCommits,
    Ket.Ops.Git.Log,
    Ket.Ops.Git.RefsList,
    Ket.Ops.Git.RefsUpdate,
    Ket.Ops.Git.ReposGet,
    Ket.Ops.Git.SettingsUpdate,
    Ket.Ops.Git.TreesGet,
    Ket.Ops.GitRemotes.Create,
    Ket.Ops.GitRemotes.Delete,
    Ket.Ops.GitRemotes.Get,
    Ket.Ops.GitRemotes.List,
    Ket.Ops.GitRemotes.Sync,
    Ket.Ops.GitRemotes.Update,
    Ket.Ops.GitSource.Get,
    Ket.Ops.GitSource.MigrateToForge,
    Ket.Ops.GitSource.MigrateToKet,
    Ket.Ops.GitSource.MigrationStatus,
    Ket.Ops.GitSource.Sync,
    Ket.Ops.GitSource.Update,
    Ket.Ops.Experiments.Analyze,
    Ket.Ops.Experiments.Archive,
    Ket.Ops.Experiments.Compute,
    Ket.Ops.Experiments.Conclude,
    Ket.Ops.Experiments.Create,
    Ket.Ops.Experiments.Get,
    Ket.Ops.Experiments.List,
    Ket.Ops.Experiments.Power,
    Ket.Ops.Experiments.Readout,
    Ket.Ops.Experiments.Restart,
    Ket.Ops.Experiments.Results,
    Ket.Ops.Experiments.Start,
    Ket.Ops.Experiments.Stop,
    Ket.Ops.Experiments.Update,
    Ket.Ops.ExportDestinations.Create,
    Ket.Ops.ExportDestinations.Delete,
    Ket.Ops.ExportDestinations.Get,
    Ket.Ops.ExportDestinations.List,
    Ket.Ops.ExportDestinations.Pause,
    Ket.Ops.ExportDestinations.Resume,
    Ket.Ops.ExportDestinations.Test,
    Ket.Ops.ExportDestinations.Update,
    Ket.Ops.Exports.Backfill,
    Ket.Ops.Exports.CancelAdhoc,
    Ket.Ops.Exports.Create,
    Ket.Ops.Exports.Download,
    Ket.Ops.Exports.GetAdhoc,
    Ket.Ops.Exports.ListAdhoc,
    Ket.Ops.Exports.Cancel,
    Ket.Ops.Exports.Get,
    Ket.Ops.Exports.List,
    Ket.Ops.Exports.Retry,
    Ket.Ops.Flags.ValidateExpression,
    Ket.Ops.Groups.Get,
    Ket.Ops.Groups.List,
    Ket.Ops.Groups.ListTypes,
    Ket.Ops.Groups.OfUser,
    Ket.Ops.Groups.PropertyDefinitions,
    Ket.Ops.Groups.UpdateType,
    Ket.Ops.Groups.Users,
    Ket.Ops.Ingest.GetSettings,
    Ket.Ops.Ingest.ListWarnings,
    Ket.Ops.Ingest.UpdateSettings,
    Ket.Ops.IncomingWebhooks.Create,
    Ket.Ops.IncomingWebhooks.Delete,
    Ket.Ops.IncomingWebhooks.Deliveries,
    Ket.Ops.IncomingWebhooks.Get,
    Ket.Ops.IncomingWebhooks.List,
    Ket.Ops.IncomingWebhooks.Replay,
    Ket.Ops.IncomingWebhooks.Update,
    Ket.Ops.Insights.Query,
    Ket.Ops.Insights.Ask,
    Ket.Ops.Insights.Summarize,
    Ket.Ops.Insights.ReleaseAdoption,
    Ket.Ops.Insights.QueryCancel,
    Ket.Ops.Insights.QueryResult,
    Ket.Ops.Insights.CacheClear,
    Ket.Ops.Insights.CacheStats,
    Ket.Ops.Insights.Create,
    Ket.Ops.Insights.Delete,
    Ket.Ops.Insights.Export,
    Ket.Ops.Insights.Frame,
    Ket.Ops.Insights.Get,
    Ket.Ops.Insights.List,
    Ket.Ops.Insights.Run,
    Ket.Ops.Insights.Update,
    Ket.Ops.Insights.Sources,
    Ket.Ops.Insights.Web,
    Ket.Ops.Insights.WebLive,
    Ket.Ops.Cap.Verify,
    Ket.Ops.ImportedMetrics.Query,
    Ket.Ops.Integrations.Backfill,
    Ket.Ops.Integrations.CancelRun,
    Ket.Ops.Integrations.CheckNow,
    Ket.Ops.Integrations.Create,
    Ket.Ops.Integrations.Delete,
    Ket.Ops.Integrations.Get,
    Ket.Ops.Integrations.Health,
    Ket.Ops.Integrations.Kinds,
    Ket.Ops.Integrations.List,
    Ket.Ops.Integrations.Notify,
    Ket.Ops.Integrations.OauthFinish,
    Ket.Ops.Integrations.OauthStart,
    Ket.Ops.Integrations.Query,
    Ket.Ops.Integrations.RotateInboundSecret,
    Ket.Ops.Integrations.Runs,
    Ket.Ops.Integrations.SyncNow,
    Ket.Ops.Integrations.Test,
    Ket.Ops.Integrations.Update,
    Ket.Ops.Integrations.GithubAppComplete,
    Ket.Ops.Integrations.GithubAppManifest,
    Ket.Ops.Forges.Branches,
    Ket.Ops.Forges.Repos,
    Ket.Ops.ForgePullRequests.Close,
    Ket.Ops.ForgePullRequests.Get,
    Ket.Ops.ForgePullRequests.List,
    Ket.Ops.ForgePullRequests.Merge,
    Ket.Ops.Keys.Audit,
    Ket.Ops.Keys.Check,
    Ket.Ops.Keys.Create,
    Ket.Ops.Keys.Get,
    Ket.Ops.Keys.List,
    Ket.Ops.Keys.Revoke,
    Ket.Ops.Keys.Rotate,
    Ket.Ops.Keys.Update,
    Ket.Ops.Keys.Usage,
    Ket.Ops.Layers.Create,
    Ket.Ops.Layers.Delete,
    Ket.Ops.Layers.Get,
    Ket.Ops.Layers.List,
    Ket.Ops.Layers.Update,
    Ket.Ops.MCPSettings.Get,
    Ket.Ops.MCPSettings.Update,
    Ket.Ops.OrgSecurity.Get,
    Ket.Ops.OrgSecurity.Update,
    Ket.Ops.SSOConnections.Create,
    Ket.Ops.SSOConnections.Delete,
    Ket.Ops.SSOConnections.Get,
    Ket.Ops.SSOConnections.List,
    Ket.Ops.SSOConnections.Test,
    Ket.Ops.SSOConnections.Update,
    Ket.Ops.VerifiedDomains.Create,
    Ket.Ops.VerifiedDomains.Delete,
    Ket.Ops.VerifiedDomains.List,
    Ket.Ops.VerifiedDomains.Verify,
    Ket.Ops.Messaging.AudienceListsCreate,
    Ket.Ops.Messaging.AudienceListsDelete,
    Ket.Ops.Messaging.AudienceListsGet,
    Ket.Ops.Messaging.AudienceListsList,
    Ket.Ops.Messaging.AudienceListsMembers,
    Ket.Ops.Messaging.AudienceListsPreview,
    Ket.Ops.Messaging.AudienceListsRefresh,
    Ket.Ops.Messaging.AudienceListsUnmatched,
    Ket.Ops.Messaging.AudienceListsUpdate,
    Ket.Ops.Messaging.AudienceListsUpload,
    Ket.Ops.Messaging.BroadcastsCancel,
    Ket.Ops.Messaging.BroadcastsCreate,
    Ket.Ops.Messaging.BroadcastsDuplicate,
    Ket.Ops.Messaging.BroadcastsEstimate,
    Ket.Ops.Messaging.BroadcastsExportStats,
    Ket.Ops.Messaging.BroadcastsGet,
    Ket.Ops.Messaging.BroadcastsList,
    Ket.Ops.Messaging.BroadcastsPause,
    Ket.Ops.Messaging.BroadcastsPreview,
    Ket.Ops.Messaging.BroadcastsRecipients,
    Ket.Ops.Messaging.BroadcastsResume,
    Ket.Ops.Messaging.BroadcastsRuns,
    Ket.Ops.Messaging.BroadcastsSchedule,
    Ket.Ops.Messaging.BroadcastsSelectWinner,
    Ket.Ops.Messaging.BroadcastsSendTest,
    Ket.Ops.Messaging.BroadcastsStats,
    Ket.Ops.Messaging.BroadcastsUpdate,
    Ket.Ops.Messaging.ChannelsConnect,
    Ket.Ops.Messaging.ChannelsList,
    Ket.Ops.Messaging.ChannelsProviders,
    Ket.Ops.Messaging.ChannelsRemove,
    Ket.Ops.Messaging.ChannelsTest,
    Ket.Ops.Messaging.ChannelsUpdate,
    Ket.Ops.Messaging.DeliveriesGet,
    Ket.Ops.Messaging.DeliveriesList,
    Ket.Ops.Messaging.InAppArchive,
    Ket.Ops.Messaging.InAppCreate,
    Ket.Ops.Messaging.InAppEvaluate,
    Ket.Ops.Messaging.InAppGet,
    Ket.Ops.Messaging.InAppInboxAdd,
    Ket.Ops.Messaging.InAppInboxGet,
    Ket.Ops.Messaging.InAppList,
    Ket.Ops.Messaging.InAppPause,
    Ket.Ops.Messaging.InAppPublish,
    Ket.Ops.Messaging.InAppUpdate,
    Ket.Ops.Messaging.JourneysArchive,
    Ket.Ops.Messaging.JourneysCreate,
    Ket.Ops.Messaging.JourneysEnroll,
    Ket.Ops.Messaging.JourneysEnrollments,
    Ket.Ops.Messaging.JourneysEstimateAudience,
    Ket.Ops.Messaging.JourneysGet,
    Ket.Ops.Messaging.JourneysList,
    Ket.Ops.Messaging.JourneysNodeTypes,
    Ket.Ops.Messaging.JourneysPause,
    Ket.Ops.Messaging.JourneysPublish,
    Ket.Ops.Messaging.JourneysResume,
    Ket.Ops.Messaging.JourneysStats,
    Ket.Ops.Messaging.JourneysTest,
    Ket.Ops.Messaging.JourneysTestRun,
    Ket.Ops.Messaging.JourneysUpdateDraft,
    Ket.Ops.Messaging.JourneysValidate,
    Ket.Ops.Messaging.JourneysVersions,
    Ket.Ops.Messaging.MessagesSend,
    Ket.Ops.Messaging.SettingsGet,
    Ket.Ops.Messaging.SettingsUpdate,
    Ket.Ops.Messaging.SubscriptionsGetUser,
    Ket.Ops.Messaging.SubscriptionsSetUser,
    Ket.Ops.Messaging.SuppressionsAdd,
    Ket.Ops.Messaging.SuppressionsList,
    Ket.Ops.Messaging.SuppressionsRemove,
    Ket.Ops.Messaging.TemplatesArchive,
    Ket.Ops.Messaging.TemplatesCapabilities,
    Ket.Ops.Messaging.TemplatesCreate,
    Ket.Ops.Messaging.TemplatesGet,
    Ket.Ops.Messaging.TemplatesList,
    Ket.Ops.Messaging.TemplatesRenderPreview,
    Ket.Ops.Messaging.TemplatesSendTest,
    Ket.Ops.Messaging.TemplatesUpdate,
    Ket.Ops.Messaging.TemplatesValidate,
    Ket.Ops.Messaging.TemplatesVersions,
    Ket.Ops.Messaging.TopicsCreate,
    Ket.Ops.Messaging.TopicsDelete,
    Ket.Ops.Messaging.TopicsList,
    Ket.Ops.Messaging.TopicsUpdate,
    Ket.Ops.Meta.Call,
    Ket.Ops.Meta.Describe,
    Ket.Ops.Meta.Search,
    Ket.Ops.Metrics.Create,
    Ket.Ops.Metrics.Delete,
    Ket.Ops.Metrics.Get,
    Ket.Ops.Metrics.List,
    Ket.Ops.Metrics.Update,
    Ket.Ops.PiiFindings.List,
    Ket.Ops.PiiRules.List,
    Ket.Ops.PiiRules.Test,
    Ket.Ops.PiiRules.Update,
    Ket.Ops.Policies.Assign,
    Ket.Ops.Policies.Assignment,
    Ket.Ops.Policies.Check,
    Ket.Ops.Policies.Create,
    Ket.Ops.Policies.Delete,
    Ket.Ops.Policies.Explain,
    Ket.Ops.Policies.Fit,
    Ket.Ops.Policies.Get,
    Ket.Ops.Policies.Halt,
    Ket.Ops.Policies.List,
    Ket.Ops.Policies.ModelGet,
    Ket.Ops.Policies.Models,
    Ket.Ops.Policies.Pause,
    Ket.Ops.Policies.Preview,
    Ket.Ops.Policies.Results,
    Ket.Ops.Policies.Resume,
    Ket.Ops.Policies.Start,
    Ket.Ops.Policies.Update,
    Ket.Ops.PrivacySettings.Get,
    Ket.Ops.PrivacySettings.Update,
    Ket.Ops.RetentionPolicies.List,
    Ket.Ops.RetentionPolicies.Update,
    Ket.Ops.Dsr.Create,
    Ket.Ops.Dsr.Get,
    Ket.Ops.Dsr.List,
    Ket.Ops.Dsr.Cancel,
    Ket.Ops.Dsr.UpdateStatus,
    Ket.Ops.DsrForms.List,
    Ket.Ops.DsrForms.Get,
    Ket.Ops.DsrForms.Create,
    Ket.Ops.DsrForms.Update,
    Ket.Ops.DsrForms.Delete,
    Ket.Ops.DsrForms.Publish,
    Ket.Ops.DsrForms.Close,
    Ket.Ops.DsrForms.Duplicate,
    Ket.Ops.DsrForms.Preview,
    Ket.Ops.DsrForms.EmbedCode,
    Ket.Ops.DsrSubmissions.List,
    Ket.Ops.DsrSubmissions.Get,
    Ket.Ops.DsrSubmissions.Create,
    Ket.Ops.DsrSubmissions.Accept,
    Ket.Ops.DsrSubmissions.Reject,
    Ket.Ops.DsrSubmissions.RequestInfo,
    Ket.Ops.DsrSubmissions.MarkSpam,
    Ket.Ops.DsrSubmissions.ResendVerification,
    Ket.Ops.Dsr.Download,
    Ket.Ops.Compliance.ReapplyErasures,
    Ket.Ops.Compliance.Controls,
    Ket.Ops.Compliance.EvidenceExport,
    Ket.Ops.Compliance.Subprocessors,
    Ket.Ops.Compliance.PrivacyNotice,
    Ket.Ops.Revenue.CustomersList,
    Ket.Ops.Revenue.CustomersMap,
    Ket.Ops.Revenue.Query,
    Ket.Ops.Revenue.SettingsGet,
    Ket.Ops.Revenue.SettingsUpdate,
    Ket.Ops.Revenue.SourcesBackfill,
    Ket.Ops.Revenue.SourcesCreate,
    Ket.Ops.Revenue.SourcesDelete,
    Ket.Ops.Revenue.SourcesGet,
    Ket.Ops.Revenue.SourcesList,
    Ket.Ops.Revenue.SourcesUpdate,
    Ket.Ops.Registries.List,
    Ket.Ops.Registries.Upsert,
    Ket.Ops.Registries.Archive,
    Ket.Ops.PluginFiles.Delete,
    Ket.Ops.PluginFiles.Get,
    Ket.Ops.PluginFiles.List,
    Ket.Ops.PluginFiles.Put,
    Ket.Ops.PluginFiles.Rename,
    Ket.Ops.Plugins.List,
    Ket.Ops.Plugins.Reload,
    Ket.Ops.Members.ForgeIdentitiesGet,
    Ket.Ops.Members.ForgeIdentitiesUpdate,
    Ket.Ops.Members.List,
    Ket.Ops.Members.Remove,
    Ket.Ops.Members.Update,
    Ket.Ops.Orgs.Get,
    Ket.Ops.Orgs.Update,
    Ket.Ops.Projects.Create,
    Ket.Ops.Projects.Get,
    Ket.Ops.Projects.List,
    Ket.Ops.Projects.Update,
    Ket.Ops.ScriptBreakers.List,
    Ket.Ops.ScriptBreakers.Reset,
    Ket.Ops.ScriptCache.Clear,
    Ket.Ops.ScriptDeadLetters.Discard,
    Ket.Ops.ScriptDeadLetters.List,
    Ket.Ops.ScriptDeadLetters.Retry,
    Ket.Ops.ScriptEgress.Get,
    Ket.Ops.ScriptEgress.Update,
    Ket.Ops.ScriptHandlers.List,
    Ket.Ops.ScriptHandlers.Reload,
    Ket.Ops.ScriptDeployments.List,
    Ket.Ops.ScriptHandlers.Stats,
    Ket.Ops.ScriptInvocations.Get,
    Ket.Ops.ScriptInvocations.List,
    Ket.Ops.ScriptLogs.Query,
    Ket.Ops.ScriptRuntime.Get,
    Ket.Ops.ScriptSchedules.List,
    Ket.Ops.ScriptSchedules.Run,
    Ket.Ops.ScriptSchedules.Update,
    Ket.Ops.ScriptSettings.Get,
    Ket.Ops.ScriptSettings.Update,
    Ket.Ops.ScriptTypes.Generate,
    Ket.Ops.ScriptVersions.Create,
    Ket.Ops.ScriptVersions.Diff,
    Ket.Ops.ScriptVersions.Files,
    Ket.Ops.ScriptVersions.Get,
    Ket.Ops.ScriptVersions.List,
    Ket.Ops.ScriptVersions.NpmTypes,
    Ket.Ops.Scripts.CanaryStatus,
    Ket.Ops.Scripts.Create,
    Ket.Ops.Scripts.Delete,
    Ket.Ops.Scripts.DevBridge,
    Ket.Ops.Scripts.Deploy,
    Ket.Ops.Scripts.GenerateTestInput,
    Ket.Ops.Scripts.Get,
    Ket.Ops.Scripts.HooksCatalog,
    Ket.Ops.Scripts.List,
    Ket.Ops.Scripts.Pause,
    Ket.Ops.Scripts.Promote,
    Ket.Ops.Scripts.Resume,
    Ket.Ops.Scripts.Rollback,
    Ket.Ops.Scripts.ScratchCancel,
    Ket.Ops.Scripts.ScratchPromote,
    Ket.Ops.Scripts.ScratchRun,
    Ket.Ops.Scripts.ScratchStream,
    Ket.Ops.Scripts.Test,
    Ket.Ops.Scripts.TestCases,
    Ket.Ops.Scripts.Typecheck,
    Ket.Ops.Scripts.Update,
    Ket.Ops.Secrets.Create,
    Ket.Ops.Secrets.Delete,
    Ket.Ops.Secrets.List,
    Ket.Ops.Secrets.Reveal,
    Ket.Ops.Secrets.Rotate,
    Ket.Ops.SocketTokens.Create,
    Ket.Ops.Shares.Create,
    Ket.Ops.Shares.Export,
    Ket.Ops.Shares.List,
    Ket.Ops.Shares.Revoke,
    Ket.Ops.Shares.View,
    Ket.Ops.Vault.Rewrap,
    Ket.Ops.Vault.Status,
    Ket.Ops.SQL.Query,
    Ket.Ops.SQL.QueryCancel,
    Ket.Ops.SQL.Assist,
    Ket.Ops.SQL.Build,
    Ket.Ops.SQL.Unbuild,
    Ket.Ops.SQL.QueryResult,
    Ket.Ops.SQL.ColumnValues,
    Ket.Ops.SQL.Download,
    Ket.Ops.SQL.Estimate,
    Ket.Ops.SQL.History,
    Ket.Ops.SQL.Schema,
    Ket.Ops.SQL.Translate,
    Ket.Ops.UiKit.Bind,
    Ket.Ops.UiKit.Bindings,
    Ket.Ops.UiKit.Compile,
    Ket.Ops.UiKit.Create,
    Ket.Ops.UiKit.Delete,
    Ket.Ops.UiKit.Diff,
    Ket.Ops.UiKit.Duplicate,
    Ket.Ops.UiKit.Files,
    Ket.Ops.UiKit.Get,
    Ket.Ops.UiKit.History,
    Ket.Ops.UiKit.List,
    Ket.Ops.UiKit.PreviewFiles,
    Ket.Ops.UiKit.PreviewLink,
    Ket.Ops.UiKit.PreviewLinks,
    Ket.Ops.UiKit.Props,
    Ket.Ops.UiKit.RevokePreviewLink,
    Ket.Ops.UiKit.Starters,
    Ket.Ops.UiKit.Stats,
    Ket.Ops.UiKit.Translate,
    Ket.Ops.UiKit.Unbind,
    Ket.Ops.UiKit.UpdateFiles,
    Ket.Ops.UiKit.VendorAdd,
    Ket.Ops.UiKit.VendorList,
    Ket.Ops.Users.Devices,
    Ket.Ops.Users.EventCounts,
    Ket.Ops.Users.Get,
    Ket.Ops.Users.KvDelete,
    Ket.Ops.Users.KvGet,
    Ket.Ops.Users.KvIncr,
    Ket.Ops.Users.KvList,
    Ket.Ops.Users.KvSet,
    Ket.Ops.Users.LinkedGet,
    Ket.Ops.Users.List,
    Ket.Ops.Users.Merge,
    Ket.Ops.Users.SetProperties,
    Ket.Ops.Users.Timeline,
    Ket.Ops.Users.Unmerge,
    Ket.Ops.Webhooks.Create,
    Ket.Ops.Webhooks.Delete,
    Ket.Ops.Webhooks.Deliveries,
    Ket.Ops.Webhooks.EventTypes,
    Ket.Ops.Webhooks.Get,
    Ket.Ops.Webhooks.List,
    Ket.Ops.Webhooks.Preview,
    Ket.Ops.Webhooks.Redeliver,
    Ket.Ops.Webhooks.RotateSecret,
    Ket.Ops.Webhooks.Test,
    Ket.Ops.Webhooks.Update,
    Ket.Ops.Attribution.Report,
    Ket.Ops.Attribution.Campaigns,
    Ket.Ops.Attribution.Compare,
    Ket.Ops.Attribution.Paths,
    Ket.Ops.Attribution.LandingPages,
    Ket.Ops.Links.Archive,
    Ket.Ops.Links.Create,
    Ket.Ops.Links.FilterPresets,
    Ket.Ops.Links.FilterTest,
    Ket.Ops.Links.Get,
    Ket.Ops.Links.List,
    Ket.Ops.Links.SettingsGet,
    Ket.Ops.Links.SettingsUpdate,
    Ket.Ops.Links.Stats,
    Ket.Ops.Links.Update,
    Ket.Ops.LiveMetrics.Stream,
    Ket.Ops.LiveMetrics.VariableValues,
    Ket.Ops.Offers.Archive,
    Ket.Ops.Offers.Create,
    Ket.Ops.Offers.Get,
    Ket.Ops.Offers.GrantOffer,
    Ket.Ops.Offers.List,
    Ket.Ops.Offers.ListActive,
    Ket.Ops.Offers.Redeem,
    Ket.Ops.Offers.Revoke,
    Ket.Ops.Offers.Stats,
    Ket.Ops.Offers.Update,
    Ket.Ops.Redirects.Resolve,
    Ket.Ops.Referrals.Code,
    Ket.Ops.Referrals.CreateProgram,
    Ket.Ops.Referrals.GetProgram,
    Ket.Ops.Referrals.ListPrograms,
    Ket.Ops.Referrals.Stats,
    Ket.Ops.Referrals.UpdateProgram
  ]

  @by_name Enum.reduce(@ops, %{}, fn mod, acc ->
             op = mod.__op__()
             if Map.has_key?(acc, op.name), do: raise("duplicate op #{op.name}")
             Map.put(acc, op.name, op)
           end)

  # deterministic order (07 §2.3)
  @all @by_name |> Map.values() |> Enum.sort_by(&{&1.toolset, &1.name})

  @doc "Every registered Op, sorted by toolset then name."
  @spec all() :: [Op.t()]
  def all, do: @all

  @spec fetch(String.t()) :: {:ok, Op.t()} | :error
  def fetch(name), do: Map.fetch(@by_name, name)

  @doc """
  Calls the registered Op named `name` as `actor` (in the test env also a `Ket.Op` module, for unregistered test Ops).
  Opts: `:ip`, `:user_agent` (audit), the rest is passed to the Op's `run/3`.
  """
  @spec run(String.t() | module(), Actor.t(), map(), keyword()) ::
          {:ok, term()} | {:error, Error.t()}
  def run(name, actor, params, opts \\ [])

  def run(name, %Actor{} = actor, params, opts) when is_binary(name) do
    case fetch(name) do
      {:ok, op} -> execute(op, actor, params, opts)
      :error -> {:error, Error.new(:not_found, "unknown op #{inspect(name)}")}
    end
  end

  if Mix.env() == :test do
    def run(module, %Actor{} = actor, params, opts) when is_atom(module),
      do: execute(module.__op__(), actor, params, opts)
  end

  def run(name, %Actor{}, _params, _opts),
    do: {:error, Error.new(:not_found, "unknown op #{inspect(name)}")}

  defp execute(op, actor, params, opts) do
    # the request trace's variables (13 §16.2): the first Op of a request names it
    Ket.Trace.actor(actor, op.name)
    Ket.Trace.vars(%{"request.route" => elem(op.http, 1)}, put_new: true)

    :telemetry.span([:ket, :op], %{op: op.name, actor_kind: actor.kind}, fn ->
      result =
        with :ok <- check_exposure(actor, op),
             {:ok, actor} <- PeerGate.check(actor, op, opts),
             {:ok, input} <- op |> cast(params) |> PeerGate.mismatch(actor, op, opts),
             :ok <- check_sensitive(actor, op, input),
             :ok <- Approvals.gate(op, actor, params, input, opts) do
          opts = Keyword.put(opts, :nulls, nulls(params, input))
          in_slot(op, actor, input, opts)
        end

      PeerGate.note_refusal(result, actor, op, opts)
      ok = match?({:ok, _}, result)
      if ok, do: trace_env(params)

      # #146 keys.usage: every call over a key, allowed or not (the Op `peering.call` ran counted itself)
      if op.name != "peering.call", do: Ket.Keys.count_call(actor, op.name, opts[:ip], ok)
      {result, %{op: op.name, actor_kind: actor.kind, ok: ok}}
    end)
  end

  defp in_slot(op, actor, input, opts),
    do: PeerGate.slot(actor, op, fn -> dispatch(op, actor, input, opts) end)

  # an authorized call names the request's env (a session or an org key has no env of its own)
  defp trace_env(%{"env_id" => env}), do: Ket.Trace.env(env)
  defp trace_env(%{env_id: env}), do: Ket.Trace.env(env)
  defp trace_env(_), do: :ok

  defp dispatch(%{risk: :read} = op, actor, input, opts), do: call(op, actor, input, opts)

  defp dispatch(op, actor, input, opts) do
    if Repo.in_transaction?(),
      do: Repo.savepoint(fn -> call(op, actor, input, opts) end),
      else: transact(op, actor, input, opts)
  end

  defp transact(op, actor, input, opts) do
    with {:ok, opts} <- prepare(op, actor, input, opts),
         do: Repo.transact_write(fn -> call(op, actor, input, opts) end)
  end

  # `Ket.Op` `prepare/3`: outside the transaction, after the same target, authz and confirm checks `call/4` repeats
  defp prepare(op, actor, input, opts) do
    if Code.ensure_loaded?(op.module) and function_exported?(op.module, :prepare, 3),
      do: run_prepare(op, actor, input, opts),
      else: {:ok, opts}
  end

  defp run_prepare(op, actor, input, opts) do
    with {:ok, target} <- resolve(op.scope, input),
         target = peer_org(target, actor),
         actor = in_org(actor, target),
         :ok <- authorize(actor, op, target, input),
         :ok <- confirm(actor, op, target, input, opts),
         {:ok, opts} <- op.module.prepare(actor, input, Keyword.put(opts, :target, target)),
         do: {:ok, Keyword.delete(opts, :target)}
  end

  @krm_agent_ops ~w(krm.hello krm.config_poll krm.config_ack krm.status_report krm.ingest)

  # models: agent and MCP tokens, and a `pat`/`sat` used on `/mcp` (07 §4.10: the same gate as `:mcp` actors)
  defguardp model?(kind, via) when kind in [:agent, :mcp] or via == :mcp

  # 07 §2.2: human-only Ops (`exposure` without `:agent`/`:mcp`) are refused to models whatever the surface
  defp check_exposure(%Actor{kind: kind, via: via}, op) when model?(kind, via) do
    surface = if kind == :agent, do: :agent, else: :mcp

    if surface in op.exposure,
      do: :ok,
      else: {:error, Error.new(:forbidden, "#{op.name} is not available to #{surface} actors")}
  end

  # 08 §2.14, 15 §6.9: a share token is a credential for its public view and exports only, never for any other Op
  defp check_exposure(%Actor{kind: :share}, %{name: name})
       when name not in ["shares.view", "shares.export"],
       do: {:error, Error.new(:forbidden, "#{name} is not available to share links")}

  # 26 §9.2: a KRM token is a credential for its monitor's agent API Ops only
  defp check_exposure(%Actor{kind: :krm}, %{name: name}) when name not in @krm_agent_ops,
    do: {:error, Error.new(:forbidden, "#{name} is not available to KRM tokens")}

  defp check_exposure(_actor, _op), do: :ok

  # 07 §2.1: a model never passes secrets
  defp check_sensitive(%Actor{kind: kind, via: via}, op, input) when model?(kind, via) do
    params = Op.params(input)

    case Enum.filter(op.sensitive_inputs, &Map.has_key?(params, &1)) do
      [] ->
        :ok

      fields ->
        {:error,
         Error.new(:input_required, "#{op.name}: sensitive inputs must be entered by a human", %{
           fields: fields
         })}
    end
  end

  defp check_sensitive(_actor, _op, _input), do: :ok

  @doc false
  # step 1 for `Ket.Ops.Approvals` (re-reading a stored call)
  def cast_input(op, params), do: cast(op, params)

  # input fields sent as an explicit null (the cast struct cannot tell them from omitted ones): see `Ket.Op.nulls/2`
  defp nulls(params, %_{} = input) when is_map(params) do
    for k <- Map.keys(Map.from_struct(input)),
        Map.get(params, k, Map.get(params, Atom.to_string(k), :absent)) == nil,
        do: k
  end

  defp nulls(_params, _input), do: []

  defp cast(op, params) do
    case OpenApiSpex.cast_value(params, op.input.schema()) do
      {:ok, input} ->
        {:ok, input}

      {:error, errors} ->
        errors =
          for e <- errors,
              do: %{
                path: OpenApiSpex.Cast.Error.path_to_string(e),
                message: OpenApiSpex.Cast.Error.message(e)
              }

        {:error, Error.new(:invalid_input, "invalid input for #{op.name}", %{errors: errors})}
    end
  end

  # 13 §15.2: `ops.authz` (target, permission, confirmation), `ops.run <op>` (app-DB queries inside as `db.query`)
  # and `audit.write`
  defp call(op, actor, input, opts) do
    with {:ok, target, actor} <-
           Ket.Trace.span("ops.authz", fn -> authz(op, actor, input, opts) end),
         opts = Keyword.merge(opts, target: target, mask_pii: pii_mask(op, actor, target)),
         {:ok, result, changes} <-
           Ket.Trace.span("ops.run " <> op.name, fn -> run_op(op, actor, input, opts) end),
         :ok <-
           Ket.Trace.span("audit.write", fn -> audit(op, actor, target, result, changes, opts) end) do
      {:ok, result}
    end
  end

  defp authz(op, actor, input, opts) do
    with {:ok, target} <- resolve(op.scope, input),
         target = peer_org(target, actor),
         :ok <- maintenance(op, target),
         actor = in_org(actor, target),
         :ok <- authorize(actor, op, target, input),
         :ok <- confirm(actor, op, target, input, opts),
         do: {:ok, target, actor}
  end

  # 13 §8.6: an Op whose instance or target environment is in maintenance answers 503, unless it is maintenance_ok
  defp maintenance(%{maintenance_ok: true}, _target), do: :ok
  defp maintenance(_op, target), do: Ket.Maintenance.check([target.env_id])

  # a dashboard session (a member actor with no org and no key, `KetWeb.OpsRouter`) acts in the target's org; its
  # roles there decide (`Ket.Authz` reads them per call)
  defp in_org(%Actor{kind: :member, org_id: nil, key_id: nil} = actor, target),
    do: %{actor | org_id: target.org_id}

  defp in_org(actor, _target), do: actor

  # an `:instance` Op names no target: a peer's call (`peering.hello`) is its share's org's
  defp peer_org(%{org_id: nil} = target, %Actor{kind: :peer, org_id: org}),
    do: %{target | org_id: org}

  defp peer_org(target, _actor), do: target

  # OD-26: without pii:read, a pii_output Op masks the values of PII-tagged keys (read fresh: a new tag applies now)
  defp pii_mask(%{pii_output: true}, actor, target) do
    # 07 §5.14 control 4: the agent always sees PII masked until org setting `agent.allow_pii_read` exists
    if target.project_id &&
         (actor.kind == :agent or not Ket.Authz.can?(actor, "pii:read", target)),
       do: target.project_id |> Ket.Events.pii_properties() |> Map.keys() |> MapSet.new()
  end

  defp pii_mask(_op, _actor, _target), do: nil

  @doc false
  # the target of an Op's input (step 2); `Ket.Ops.Approvals` uses it
  def resolve(scope, input)

  # the public and share-key Ops of `/api/v1/peering` (21 §8.3-§8.4)
  def resolve(:instance, _input),
    do: {:ok, %{org_id: nil, project_id: nil, env_id: nil, env: nil}}

  # an org-scoped Op whose input also carries `env_id` targets that environment (`webhooks.*`, OD-84)
  def resolve(:org, %{org_id: org_id, env_id: env_id} = input) when is_binary(env_id) do
    # a `project_id` given with it must be the environment's project
    project_id = Map.get(input, :project_id)

    case resolve(:environment, %{env_id: env_id}) do
      {:ok, %{org_id: ^org_id, project_id: pid}} = ok when project_id in [nil, pid] -> ok
      _ -> {:error, Error.new(:not_found, "not found")}
    end
  end

  # an org-scoped Op whose input also carries `project_id` targets that project (`ai_providers.*`, 04 §4.1)
  def resolve(:org, %{org_id: org_id, project_id: project_id}) when is_binary(project_id) do
    case resolve(:project, %{project_id: project_id}) do
      {:ok, %{org_id: ^org_id}} = ok -> ok
      _ -> {:error, Error.new(:not_found, "not found")}
    end
  end

  def resolve(:org, %{org_id: id}),
    do: found(Tenancy.get_org(id), &%{org_id: &1.id, project_id: nil, env_id: nil, env: nil})

  def resolve(:project, %{project_id: id}),
    do:
      found(
        Tenancy.get_project(id),
        &%{org_id: &1.org_id, project_id: &1.id, env_id: nil, env: nil}
      )

  def resolve(:environment, %{env_id: id}) do
    with {:ok, env} <- found(Tenancy.get_environment(id), & &1),
         {:ok, target} <- resolve(:project, %{project_id: env.project_id}) do
      {:ok, %{target | env_id: env.id, env: env}}
    end
  end

  defp found(nil, _fun), do: {:error, Error.new(:not_found, "not found")}
  defp found(record, fun), do: {:ok, fun.(record)}

  @doc false
  def authorize(actor, op, target, input) do
    if Ket.Authz.can?(actor, op.permission, keyed(actor, op.resource_key, target, input)) or
         self_service?(actor, op, target, input),
       do: :ok,
       else: {:error, denied(actor, op)}
  end

  # the gate already allowed the Op, so what is left is the project and environment
  defp denied(%Actor{kind: :peer}, _op),
    do:
      Error.new(:forbidden, "the share does not reach this project or environment", %{
        reason: "scope"
      })

  defp denied(_actor, op),
    do: Error.new(:forbidden, "missing permission #{op.permission}", %{permission: op.permission})

  # `Ket.Op` `self_service?/3`: an Op that lets an actor act on its own records without the permission
  defp self_service?(actor, op, target, input) do
    Code.ensure_loaded?(op.module) and function_exported?(op.module, :self_service?, 3) and
      op.module.self_service?(actor, input, target)
  end

  # R-19: the name a key grant's `match` is checked against (01 §4.5); actors without key grants skip the lookup
  defp keyed(%Actor{grants: :all}, _rk, target, _input), do: target
  defp keyed(_actor, nil, target, _input), do: target
  defp keyed(_actor, {m, :list}, target, _input), do: Map.put(target, :key, {"#{m}", :any})

  defp keyed(_actor, {m, {mod, fun}}, target, input),
    do: Map.put(target, :key, {"#{m}", apply(mod, fun, [input, target])})

  defp keyed(_actor, {m, field}, target, input),
    do: Map.put(target, :key, {"#{m}", Map.get(input, field)})

  # 01 §9.3 confirm gate, 07 §4.7 matrix. Ops not scoped to an environment have no env kind: treated as production,
  # unless the Op is `inert` (its change runs nowhere until an env-scoped, gated Op deploys it).
  # A dry run of an Op that supports one changes nothing; `opts[:proposal]` is a proposal a human approved for this
  # Op (`Ket.Ops.Proposals.claim/3` took it for this very call).
  defp confirm(%Actor{kind: kind, via: via}, op, target, input, opts) when model?(kind, via) do
    cond do
      not confirm_needed?(op, target, input) -> :ok
      op.dry_run and Map.get(input, :dry_run) == true -> :ok
      approved?(opts[:proposal], op.name) -> :ok
      true -> {:error, confirmation(op, target)}
    end
  end

  defp confirm(_actor, _op, _target, _input, _opts), do: :ok

  defp confirm_needed?(op, target, input) do
    production =
      if is_nil(target.env),
        do: not op.inert,
        else: Ket.Tenancy.env_behaviour?(target.env, "confirm_changes")

    writing_read?(op, target, input) or op.confirm == :always or
      op.risk in [:destructive, :egress, :irreversible] or
      (production and (op.risk == :write or op.confirm == :production))
  end

  # a scratch run is a read Op, but with allow_writes its script may change anything the member may (08 §13)
  defp writing_read?(%{name: "scripts.scratch_run"}, _target, input),
    do: Map.get(input, :allow_writes) == true

  # the legal helper only reads, unless it saves its draft (22 §17)
  defp writing_read?(%{name: "legal_assist.run"}, _target, input),
    do: Map.get(input, :save) == true

  # the peer's Op it calls has a risk of its own (21 §9.3)
  defp writing_read?(%{name: "ket_peers.op"}, target, input), do: PeersOp.writes?(target, input)
  defp writing_read?(_op, _target, _input), do: false

  defp approved?(%{op: name}, name), do: true
  defp approved?(_proposal, _name), do: false

  # 07 §4.7: form for reversible changes, url (approve on Ket's own page) for egress and irreversible ones or in an
  # org with `settings.mcp.confirmation = "strict"`, a second member on a protected production environment
  defp confirmation(op, target) do
    env = target.env

    protected =
      env != nil and Ket.Tenancy.env_behaviour?(env, "confirm_changes") and
        List.wrap((env.settings || %{})["require_approval"]) != []

    policy =
      cond do
        protected -> "second_member"
        op.risk in [:egress, :irreversible] or strict?(target.org_id) -> "url"
        true -> "form"
      end

    Error.new(:confirmation_required, "#{op.name} needs a human approval", %{
      confirm: %{
        policy: policy,
        op: op.name,
        risk: to_string(op.risk),
        org_id: target.org_id,
        project_id: target.project_id,
        env_id: target.env_id
      }
    })
  end

  defp strict?(org_id) do
    match?(%{settings: %{"mcp" => %{"confirmation" => "strict"}}}, Tenancy.get_org(org_id))
  end

  defp run_op(op, actor, input, opts) do
    case op.module.run(actor, input, opts) do
      {:ok, result} -> {:ok, result, Map.new(Op.params(input), fn {k, v} -> {k, [nil, v]} end)}
      {:ok, _result, _changes} = ok -> ok
      {:error, %Ecto.Changeset{} = cs} -> {:error, Error.from_changeset(cs)}
      {:error, %Error{}} = error -> error
      other -> internal(op, "unexpected result #{inspect(other, limit: 3, printable_limit: 80)}")
    end
  rescue
    # the exception can carry SQL or secrets: it goes to the log, never to the caller (params are not logged)
    e -> internal(op, Exception.format(:error, e, __STACKTRACE__))
  end

  defp internal(op, detail) do
    Logger.error("op #{op.name} failed: #{detail}")
    {:error, Error.new(:internal, "internal error")}
  end

  # 06 §5.9: an agent's or MCP client's read of PII-classified data is audited like a sensitive read
  defp audit(
         %{risk: :read, audit_read: false, pii_output: true} = op,
         %{kind: kind, via: via} = actor,
         target,
         result,
         changes,
         opts
       )
       when model?(kind, via),
       do: audit(%{op | audit_read: true}, actor, target, result, changes, opts)

  # the Op it ran has its own entry
  defp audit(%{name: "peering.call"}, _actor, _target, _result, _changes, _opts), do: :ok

  # 21 §8.1: every call through a Ket share is an audit entry, reads and no-op writes too
  defp audit(%{risk: :read, audit_read: false} = op, %{kind: :peer} = actor, t, result, ch, opts),
    do: audit(%{op | audit_read: true}, actor, t, result, ch, opts)

  defp audit(op, %{kind: :peer} = actor, target, result, :unchanged, opts),
    do: audit(op, actor, target, result, %{}, opts)

  defp audit(%{risk: :read, audit_read: false}, _actor, _target, _result, _changes, _opts),
    do: :ok

  # a write Op that changed nothing returns `{:ok, result, :unchanged}`: no audit row
  defp audit(_op, _actor, _target, _result, :unchanged, _opts), do: :ok

  defp audit(op, actor, target, result, changes, opts) do
    # a failing audit insert is a bug (e.g. an actor without id): the error rolls the Op back
    changes =
      if opts[:approval_request],
        do: Map.put(changes, :approval_request, [nil, opts[:approval_request]]),
        else: changes

    changes =
      if opts[:proposal],
        do: Map.put(changes, :proposal, [nil, opts[:proposal].id]),
        else: changes

    attrs = %{
      org_id: target.org_id,
      project_id: target.project_id,
      env_id: target.env_id,
      actor_kind: Atom.to_string(actor.kind),
      actor_id: actor.id,
      on_behalf_of: actor.on_behalf_of,
      key_id: actor.key_id,
      via: actor.via && Atom.to_string(actor.via),
      op: if(op.risk == :read, do: "read:" <> op.name, else: op.name),
      resource_type: op.name |> String.split(".") |> hd(),
      resource_id: resource_id(result),
      changes: redact(changes, op.sensitive_inputs),
      request_id: actor.request_id,
      ip: opts[:ip],
      user_agent: opts[:user_agent]
    }

    case Ket.Audit.record(attrs) do
      {:ok, _} -> :ok
      {:error, _} -> internal(op, "audit insert failed")
    end
  end

  defp resource_id(%{id: id}) when is_binary(id), do: id
  defp resource_id(_result), do: nil

  defp redact(%{__struct__: _} = struct, _fields), do: struct

  defp redact(map, fields) when is_map(map) do
    Map.new(map, fn {k, v} ->
      if Enum.any?(fields, &(&1 == k or Atom.to_string(&1) == k)),
        do: {k, "[redacted]"},
        else: {k, redact(v, fields)}
    end)
  end

  defp redact(list, fields) when is_list(list), do: Enum.map(list, &redact(&1, fields))
  defp redact(other, _fields), do: other
end
