defmodule Ket.Backups.Tables do
  @moduledoc """
  The app-DB table registry of backups (13 §3.3): every table has one class, which says which rows a scoped backup
  (`org`, `project`, `env`) holds. An instance backup holds every row of every table that is not `excluded`.

  | class | rows of a scope |
  |---|---|
  | `:env`, `:project`, `:org` | the table has that scope column (and maybe coarser ones): rows whose `env_id` is an env of the scope, or `project_id` a project of it, or `org_id` its org, by the columns the table has, so an org-level row (`env_id` NULL) is in org backups only |
  | `{:self, level}` | `orgs`, `projects`, `environments`: the row of the scope (by `id`) and the rows below it |
  | `{:via, column, parent, parent_column}` | rows whose `column` is in `parent_column` of the parent's rows of the scope (`script_versions` by `scripts`) |
  | `:instance` | instance-wide rows (settings, the model catalog, OAuth clients): instance backups only |
  | `{:excluded, reason}` | never backed up (13 §3.2: transient, caches, per-node state, the backup catalog) |

  A test lists the tables of the migration set and fails on a table without a class (the DSR store registry
  pattern, 06 §5), so a new table is never silently missing from scoped backups. Analytics tables are scoped by
  `env_id` (`Ket.Backups.Sources.Analytics`).
  """

  @type class ::
          :env
          | :project
          | :org
          | :instance
          | {:self, :org | :project | :env}
          | {:via, String.t(), String.t(), String.t()}
          | {:excluded, String.t()}

  @env ~w(action_proposals ad_campaign_maps ad_spend_runs ad_spend_settings ad_spend_sources adhoc_exports agent_runs alert_incidents alert_rules alert_settings backup_plans
    integration_env_overrides integrations ai_alias_env_mappings ai_batches ai_budgets ai_conversations
    ai_direct_models ai_eval_runs ai_files ai_guardrails ai_jobs ai_online_evals ai_preset_labels
    ai_prompt_labels ai_provider_disables ai_providers ai_rate_limits ai_routing_rules ai_virtual_key_settings
    api_keys approval_requests krm_config_versions krm_monitors krm_profiles audience_lists audit_entries broadcast_runs channel_connections in_app_messages journey_enrollments journeys message_deliveries suppressions user_subscriptions user_unsubscribes behavior_space_models behavior_space_states cohort_materializations cloudflare_destinations cloudflare_logpush_jobs
    cohort_size_history computed_values config_values connector_env_configs cookieless_salts crash_alert_rules
    dashboard_view_opens data_subject_requests deploy_requests dsr_forms dsr_submissions dsr_tasks env_data_keys experiments forward_rules
    export_destinations export_runs feedback feedback_clusters findings flag_env_states flag_revisions
    flag_rollout_plans flag_scheduled_changes flag_target_sets flag_target_uploads git_remotes grafana_dashboards
    issue_fingerprints issues layers pii_findings policies product_metrics referral_codes referral_conversions referral_programs
    release_deploys report_runs reports
    retention_policies revenue_customers revenue_settings revenue_sources script_deployments script_schedules
    secret_values shard_state share_links sql_query_history subject_suppressions dsr_tombstones survey_states tracked_links
    ui_bindings ui_env_versions ui_preview_links user_kv_entries webhook_endpoints webhook_incoming
    webhook_incoming_deliveries sync_destinations audience_syncs audience_sync_members)
  @project ~w(annotation_settings annotations ai_catalog_overrides ai_eval_datasets ai_evaluators ai_model_aliases ai_presets ai_prompts
    ai_satisfaction_models ai_search_providers behavior_spaces clients cohorts computed_definitions config_vars
    connectors dashboards debug_artifact_uploads debug_artifacts digests elixir_hook_versions event_definitions
    flag_code_refs flag_lifecycle_states flags forge_pull_requests forge_sources git_objects git_repos git_sources
    git_migrations group_types insights legal_documents legal_envelopes legal_parties legal_request_pages legal_requests
    legal_settings legal_templates message_templates metrics offers
    project_counters project_grants property_definitions registries releases script_versions scripts secrets
    subprocessor_subscribers subscription_topics surveys ui_items event_permissions)
  @org ~w(alert_deliveries audit_checkpoints audit_sinks ket_shares member_forge_identities memberships oauth_codes oauth_grants sso_connections
    verified_domains)

  @special %{
    "orgs" => {:self, :org},
    "projects" => {:self, :project},
    "environments" => {:self, :env},
    "members" => {:via, "id", "memberships", "member_id"},
    # 2FA recovery codes (08 §2.8) travel with their member
    "member_recovery_codes" => {:via, "member_id", "memberships", "member_id"},
    "agent_events" => {:via, "run_id", "agent_runs", "id"},
    "ai_eval_items" => {:via, "dataset_id", "ai_eval_datasets", "id"},
    "ai_preset_versions" => {:via, "preset_id", "ai_presets", "id"},
    "ai_prompt_versions" => {:via, "prompt_id", "ai_prompts", "id"},
    "api_key_usage" => {:via, "key_id", "api_keys", "id"},
    "experiment_results" => {:via, "experiment_id", "experiments", "id"},
    "git_ref_log" => {:via, "repo_id", "git_repos", "id"},
    "git_forge_writes" => {:via, "source_id", "git_sources", "id"},
    "git_source_refs" => {:via, "source_id", "git_sources", "id"},
    "git_source_pushes" => {:via, "source_id", "git_sources", "id"},
    "git_refs" => {:via, "repo_id", "git_repos", "id"},
    "integration_runs" => {:via, "integration_id", "integrations", "id"},
    "forward_rule_counts" => {:via, "rule_id", "forward_rules", "id"},
    # Railway scale changes (27 §14.1) travel with their railway install
    "railway_scale_changes" => {:via, "integration_id", "integrations", "id"},
    "railway_autoscale_rules" => {:via, "integration_id", "integrations", "id"},
    # the pinned identity of a Ket peer (21 §8.4) travels with its integration
    "ket_peers" => {:via, "integration_id", "integrations", "id"},
    "ket_peer_schemas" =>
      {:excluded, "a cache of the peer's Op schemas; the next handshake reads them"},
    "ket_pairings" => {:excluded, "pairings in progress, 24 h"},
    "peering_requests" => {:excluded, "pairing requests of other instances, 24 h"},
    # the workers whose export Ket turned on (28 §8.4) travel with their cloudflare install
    "cloudflare_worker_exports" => {:via, "integration_id", "integrations", "id"},
    "issue_activities" => {:via, "issue_id", "issues", "id"},
    "release_commits" => {:via, "release_id", "releases", "id"},
    "journey_node_counts" => {:via, "journey_id", "journeys", "id"},
    "journey_versions" => {:via, "journey_id", "journeys", "id"},
    "message_template_versions" => {:via, "template_id", "message_templates", "id"},
    # 22 §12: the versions travel with their template or document; the PDFs are objects
    "legal_template_versions" => {:via, "template_id", "legal_templates", "id"},
    "legal_document_versions" => {:via, "document_id", "legal_documents", "id"},
    "legal_events" => {:via, "envelope_id", "legal_envelopes", "id"},
    "legal_signers" => {:via, "envelope_id", "legal_envelopes", "id"},
    "policy_models" => {:via, "policy_id", "policies", "id"},
    "revenue_subscriptions" => {:via, "source_id", "revenue_sources", "id"},
    "script_hooks" => {:via, "script_version_id", "script_versions", "id"},
    "ui_versions" => {:via, "item_id", "ui_items", "id"},
    "webhook_deliveries" => {:via, "endpoint_id", "webhook_endpoints", "id"},
    "instance_settings" => :instance,
    "ai_catalog_entries" => :instance,
    "oauth_clients" => :instance,
    # UI Kit packages an instance admin vendored (19 §5); their tarballs are objects
    "ui_vendor_packages" => :instance,
    # only available/scheduled/retryable jobs (13 §3.2, `filter/1`)
    "oban_jobs" => :instance,
    "ai_file_parse_cache" => {:excluded, "a cache, rebuilt on use"},
    "script_ctx_links" => {:excluded, "single-use links that live 15 minutes"},
    "docs_bundles" => {:excluded, "a download cache of docs bundles; refresh fetches it again"},
    "analytics_freezes" => {:excluded, "the write freeze of a running migrate or backup"},
    "idempotency_keys" => {:excluded, "replay protection of requests, 24 h"},
    "member_sessions" => {:excluded, "sign-in sessions: members sign in again"},
    "ket_node_heartbeats" => {:excluded, "per-node state"},
    "ket_boot_locks" => {:excluded, "per-node state"},
    "ket_migrate_runs" => {:excluded, "checkpoints of ket migrate and restores"},
    "oban_peers" => {:excluded, "job leadership, per node"},
    "schema_migrations" => {:excluded, "the header records the schema version"},
    "backups" => {:excluded, "the backup catalog of other runs"},
    "restore_runs" => {:excluded, "the restore runs of the target (13 §8.3: kept by a restore)"},
    "storage_gc_holds" => {:excluded, "the object GC hold of a running backup"},
    "storage_deferred_deletes" => {:excluded, "object deletes deferred by a running backup"},
    "repo_fixtures" => {:excluded, "test-only table (test/support/migrations)"}
  }

  @classes [{@env, :env}, {@project, :project}, {@org, :org}]
           |> Enum.flat_map(fn {names, c} -> Enum.map(names, &{&1, c}) end)
           |> Map.new()
           |> Map.merge(@special)

  @filters %{"oban_jobs" => "state IN ('available', 'scheduled', 'retryable')"}

  # rows without the scope column that belong to a parent of the scope: org- and project-level secret values
  # (`env_id` NULL) of the scope's secrets
  @also %{"secret_values" => {"secret_id", "secrets", "id", "env_id"}}

  @doc "Every classified table."
  @spec classes() :: %{String.t() => class}
  def classes, do: @classes

  @doc "The class of `table`, nil when it has none."
  @spec class(String.t()) :: class | nil
  def class(table), do: Map.get(@classes, table)

  @doc "Whether `table` is backed up in a `scope` backup (`:instance`, `:org`, `:project`, `:env`)."
  @spec included?(String.t(), atom) :: boolean
  def included?(table, scope) do
    case class(table) do
      nil -> false
      {:excluded, _} -> false
      :instance -> scope == :instance
      _ -> true
    end
  end

  @doc "The fixed row filter of a table (SQL), nil for most."
  @spec filter(String.t()) :: String.t() | nil
  def filter(table), do: Map.get(@filters, table)

  @doc """
  The SQL condition selecting `table`'s rows of a scope, nil for an instance backup (every row). `sets` holds the
  scope's ids per level (`%{org: [id], project: [id], env: [id]}`, ids as SQL literals from `literal`), `columns`
  maps each table to its column names (for the scope columns a table has and the `via` parents).
  """
  @spec scope_sql(String.t(), map | nil, %{String.t() => [String.t()]}) :: String.t() | nil
  def scope_sql(_table, nil, _columns), do: nil

  def scope_sql(table, sets, columns) do
    case class(table) do
      {:self, level} ->
        any([in_sql("id", sets[level]) | level_terms(table, sets, columns)])

      {:via, col, parent, pcol} ->
        "#{q(col)} IN (SELECT #{q(pcol)} FROM #{q(parent)} WHERE #{scope_sql(parent, sets, columns)})"

      _ ->
        any(level_terms(table, sets, columns) ++ also(table, sets, columns))
    end
  end

  defp also(table, sets, columns) do
    case Map.get(@also, table) do
      nil ->
        []

      {col, parent, pcol, null_col} ->
        [
          "(#{q(null_col)} IS NULL AND #{q(col)} IN (SELECT #{q(pcol)} FROM #{q(parent)} WHERE #{scope_sql(parent, sets, columns)}))"
        ]
    end
  end

  defp level_terms(table, sets, columns) do
    cols = Map.get(columns, table, [])

    for {col, level} <- [{"env_id", :env}, {"project_id", :project}, {"org_id", :org}],
        col in cols,
        do: in_sql(col, sets[level])
  end

  defp in_sql(_col, empty) when empty in [nil, []], do: nil
  defp in_sql(col, ids), do: "#{q(col)} IN (#{Enum.join(ids, ", ")})"

  defp any(terms) do
    case Enum.reject(terms, &is_nil/1) do
      [] -> "1 = 0"
      terms -> "(" <> Enum.join(terms, " OR ") <> ")"
    end
  end

  defp q(name), do: ~s("#{name}")
end
