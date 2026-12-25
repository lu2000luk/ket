defmodule Ket.Ops.PeerGate do
  @moduledoc """
  What another Ket instance may call with its share key (21 §8.1), checked by `Ket.Ops` before every Op of a
  `:peer` actor. The key has no authority of its own: `check/3` returns the actor with the scopes of this one call,
  or why not (`forbidden` with `details.reason` and the setting to change).

  In order: the protocol (`426 peer_upgrade_required`), the pinned identity (`peer_identity_changed`, or
  `precondition_failed` before the first `peering.hello`), then `deny/2`:

    * `not_shareable`: org-level and admin permissions, credentials (`sensitive`, `secret_output`),
      approvals and specials other than `pii:read` / `messaging:send` are never shared
    * `mode`: a `read` share runs only `risk: :read` Ops of a read permission
    * `allow_destructive`: destructive, irreversible and egress Ops, and those marked for confirmation
    * `data_kinds`: every kind the Op reads or writes (`kinds/1`) must be shared
    * `ops`: the Op must match a pattern; without patterns, every read Op of the shared kinds is allowed, except the
      ones that spend AI budget (`@costly`) and those that only compute over the kinds (`@derived`)
    * `sql`: the raw SQL Ops need `sql: true`; they reach every table, so also every kind that has rows
    * `row_filter`: an Op that reads a filtered kind is refused, because Ops do not apply row filters
      (`peering.query`, `peering.obs_query` and `peering.export` do); so is an Op whose kinds nobody declared
      (`known?/1`)

  The Ops of the peering protocol itself (`@own`) skip `deny/2`: they check the share's kinds, `sql` and `push`
  themselves and read as the share's database user (`Ket.Peering.Scopes`). `peering.call` runs its Op through
  `Ket.Ops`, so that one passes here on its own.

  A refusal of the gate or of the share's scope is audited like an allowed call (`note_refusal/4`). An Op that runs
  another one passes its actor on: the inner call is checked against the same share.

  Projects and environments are `Ket.Authz`'s check; `pii: masked` leaves out `pii:read`, so results mask as for a
  member without it.
  """
  alias Ket.{Actor, Audit, Authz, Error, Peering}
  alias Ket.Keys.Grants
  alias Ket.Ops.PeerSchemas
  alias Ket.Peering.{Filters, Share, Shares}

  @handshake ~w(peering.hello peering.ops)
  @own @handshake ++
         ~w(peering.query peering.obs_query peering.export peering.dsr_log peering.dsr_forward peering.alerts_push
           peering.call)
  # raw SQL (and the ES query DSL) can name any table
  @sql_ops ~w(sql obs.es_search)
  # they call an AI provider on this instance's bill: only when a pattern names them
  @costly ~w(insights.ask insights.summarize sql.assist legal_assist.run)

  # ways around the gate, other credentials, a member's own accounts, and decisions a person of this instance takes
  @never ~w(ops.call shares.view shares.export report_runs.view approval_requests.approve
    approval_requests.reject deploy_requests.approve deploy_requests.reject proposals.approve
    proposals.reject agent.proposals_decide agent.proposals_undo
    members.forge_identities_get members.forge_identities_update)

  # Ops that can answer from any table: a definition or a script picks what they read
  @every Share.kinds()

  # data kinds by Op name or resource, the longest first; else by the permission's resource
  @by_name %{
    "events" => ["events"],
    "ingest" => ["events"],
    "event_permissions" => ["events"],
    "findings" => ["insights", "events"],
    "live_metrics" => ["events"],
    "users" => ["users"],
    "users.timeline" => ["users", "events"],
    "users.event_counts" => ["users", "events"],
    "otel_traces" => ["traces"],
    "obs.traceql" => ["traces"],
    "otel_logs" => ["logs"],
    "obs.logql" => ["logs"],
    "otel_metrics" => ["metrics"],
    # the definition names its source: events, revenue, AI requests, crashes ...
    "product_metrics" => @every,
    "product_metrics.sources" => ["metrics"],
    "krm_metrics" => ["metrics"],
    "obs.promql" => ["metrics"],
    "obs" => ["traces", "logs", "metrics"],
    "obs_api" => ["traces", "logs", "metrics"],
    "otel_settings" => ["traces", "logs", "metrics"],
    "tracing_settings" => ["traces"],
    "request_traces" => ["request_traces"],
    "request_trace_settings" => ["request_traces"],
    "railway_edge" => ["request_traces"],
    # the HTTP row, the Worker's spans, firewall events and Workers Trace Events
    "cloudflare_edge" => ["request_traces", "traces", "logs"],
    "ai_requests" => ["ai_requests"],
    "ai_spend" => ["ai_requests"],
    "ai_conversations" => ["ai_requests"],
    "ai_jobs" => ["ai_requests"],
    "ai_batches" => ["ai_requests"],
    "ai_satisfaction" => ["ai_requests"],
    "ai_online_evals" => ["ai_requests"],
    "cohorts.members" => ["cohorts", "users"],
    "cohorts.member_of" => ["cohorts", "users"],
    "cohorts.export" => ["cohorts", "users"],
    "insights.list" => ["insights"],
    "insights.get" => ["insights"],
    "insights.run" => ["insights"],
    "dashboards.variable_values" => ["insights", "events"],
    "dashboards" => ["insights"],
    "annotations" => ["insights"],
    "digests" => ["insights"],
    "reports" => ["insights"],
    "report_runs" => ["insights"],
    # ad hoc queries over events
    "insights" => ["insights", "events"],
    "attribution" => ["insights", "events"],
    "landing_pages" => ["insights", "events"],
    "campaigns" => ["insights", "events"],
    "revenue" => ["insights", "events"]
  }
  @by_permission %{
    "events" => ["events"],
    "users" => ["users"],
    "crashes" => ["crashes"],
    "issues" => ["crashes"],
    "feedback" => ["feedback"],
    "insights" => ["insights"],
    "flags" => ["flags"],
    "cohorts" => ["cohorts"],
    "computed" => ["computed"]
  }

  # Ops of other features that compute over, or show, rows of the kinds: the kinds must be shared too, and only a
  # pattern in `ops` allows them
  @people ["events", "users"]
  @derived %{
    "ad_campaign_maps" => ["insights", "events"],
    "ad_spend" => ["insights", "events"],
    "agent" => @every,
    "ai_budgets" => ["ai_requests"],
    "ai_cache" => ["ai_requests"],
    "ai_decide" => ["ai_requests"],
    "ai_endpoints" => ["ai_requests"],
    "ai_eval_datasets" => ["ai_requests"],
    "ai_eval_results" => ["ai_requests"],
    "ai_eval_runs" => ["ai_requests"],
    "ai_evals" => ["ai_requests"],
    "ai_files" => ["ai_requests"],
    "ai_playground" => ["ai_requests"],
    "ai_virtual_keys" => ["ai_requests"],
    "alert_incidents" => @every,
    "alert_rules.test" => @every,
    "audience_lists" => @people,
    "audiences" => @people,
    "behavior_spaces" => @people,
    "broadcasts" => @people,
    "cloudflare_metrics" => ["metrics"],
    "crash_alert_rules" => ["crashes"],
    "deliveries" => @people,
    "experiments" => @people,
    # shows stored telemetry before and after the rules
    "forward_rules.preview" => ["events", "traces", "logs", "metrics"],
    "forms" => ["feedback" | @people],
    "in_app" => @people,
    "incoming_webhooks.deliveries" => @people,
    "journeys" => @people,
    "krm_monitors" => ["metrics"],
    "links.stats" => @people,
    "messages" => @people,
    "offers" => @people,
    "policies" => @people,
    "railway_metrics" => ["metrics"],
    "referrals" => @people,
    "release_health" => ["events", "sessions", "crashes"],
    "releases" => ["events", "sessions", "crashes"],
    "script_dead_letters" => @every,
    "script_handlers.stats" => @every,
    "script_invocations" => @every,
    "script_logs" => @every,
    # test runs and canaries: the script reads what it wants
    "scripts" => @every,
    "subscriptions" => ["users"],
    "suppressions" => ["users"],
    "surveys" => ["feedback" | @people],
    "templates.render_preview" => @people,
    "ui_kit.props" => @every,
    "ui_kit.stats" => @people,
    "webhooks.deliveries" => @every
  }

  # settings, definitions, code and data of other systems: no row of any kind (a new read Op goes here, or gets its
  # kinds above; `Ket.Peering.UnitsTest` fails for one that is in neither)
  @no_rows MapSet.new(~w(
    ad_spend_settings ad_spend_sources ai_aliases ai_catalog ai_direct_models ai_evaluators ai_guardrails ai_presets
    ai_prompts ai_providers ai_rate_limits ai_routing_rules ai_search_providers ai_settings ai_status alert_rules
    alert_settings approval_requests artifact_sources artifacts cap channels config_vars connector_settings connectors deploy_requests
    cloudflare cloudflare_crons cloudflare_destinations cloudflare_logpush cloudflare_tail cloudflare_usage
    cloudflare_workers cloudflare_zones environments forge_pull_requests forges forward_rules git git_blobs git_branches git_commits git_refs git_remotes git_repos git_source git_trees
    grafana_dashboards incoming_webhooks integration_runs integrations krm krm_config krm_downloads krm_profiles krm_runtimes
    krm_settings layers links mcp_settings messaging_settings metrics orgs projects railway_deployments railway_edge_settings
    railway_replicas railway_services railway_tracing railway_usage registries release_sources revenue_settings revenue_sources
    script_breakers script_cache script_deployments script_egress script_handlers script_runtime script_schedules
    script_settings script_types script_versions scripts.get scripts.hooks_catalog scripts.list scripts.typecheck
    sync_destinations templates topics ui_kit webhooks
  ))

  @doc "The data kinds Op `op` reads or writes; `[]` for configuration and other Ops outside the kinds."
  @spec kinds(Ket.Op.t()) :: [String.t()]
  def kinds(op) do
    case source(op) do
      {_, kinds} -> kinds
      :unknown -> []
    end
  end

  @doc "Whether somebody declared what `op` reads: its kinds, or that it reads no rows."
  @spec known?(Ket.Op.t()) :: boolean()
  def known?(op), do: source(op) != :unknown

  # `{:own | :derived | :none, kinds}`: an entry of the Op itself wins over one of its resource
  defp source(op) do
    [resource, _] = String.split(op.name, ".")
    permission = hd(String.split(op.permission, ":"))

    cond do
      sql?(op) -> {:own, Filters.tables() |> Map.keys() |> Enum.sort()}
      s = declared(op.name) -> s
      s = declared(resource) -> s
      k = @by_permission[permission] -> {:own, k}
      true -> :unknown
    end
  end

  defp declared(name) do
    cond do
      k = @by_name[name] -> {:own, k}
      k = @derived[name] -> {:derived, k}
      name in @no_rows -> {:none, []}
      true -> nil
    end
  end

  defp sql?(op), do: op.name in @sql_ops or hd(String.split(op.name, ".")) in @sql_ops

  @doc """
  The actor allowed to run `op`, or the error. Actors of other kinds pass unchanged, except on the Ops only a share
  key may call.
  """
  @spec check(Actor.t(), Ket.Op.t(), keyword()) :: {:ok, Actor.t()} | {:error, Error.t()}
  def check(%Actor{kind: :peer, share: share} = actor, op, opts) do
    # an Op called by an Op: the outer call proved the instance, and only this gate sets `on_behalf_of`
    peer = opts[:peer] || %{instance_id: actor.on_behalf_of}

    with :ok <- protocol(peer[:protocol]),
         :ok <- identity(op, share.peer_instance_id, peer[:instance_id]),
         :ok <- allowed(share, op) do
      scopes = if share.pii == "raw", do: [op.permission, "pii:read"], else: [op.permission]
      {:ok, %{actor | scopes: scopes, on_behalf_of: share.peer_instance_id || peer[:instance_id]}}
    end
  end

  def check(_actor, %{name: name}, _opts) when name in @own,
    do:
      {:error,
       Error.new(:forbidden, "#{name} takes the share key (ket_shr_…) another Ket instance gave")}

  def check(actor, _op, _opts), do: {:ok, actor}

  @doc "`:ok`, or `peer_upgrade_required` for a protocol older than this instance serves (nil: not named)."
  @spec protocol(integer() | nil) :: :ok | {:error, Error.t()}
  def protocol(nil), do: :ok

  def protocol(v) do
    {oldest, current} = Peering.Instance.protocols()

    if v >= oldest,
      do: :ok,
      else:
        {:error,
         Error.new(
           :peer_upgrade_required,
           "this Ket needs peering protocol #{oldest} or newer, the request speaks #{v}: upgrade the calling instance",
           %{
             min_protocol: oldest,
             protocol: current,
             ket_version: Peering.Instance.version()
           }
         )}
  end

  # hello pins, everything else needs the pinned instance
  defp identity(%{name: "peering.hello"}, _pinned, _instance), do: :ok

  defp identity(_op, nil, _instance),
    do:
      {:error,
       Error.new(
         :precondition_failed,
         "call GET /api/v1/peering/hello first: the share is pinned to the instance that says hello",
         %{reason: "handshake_required"}
       )}

  defp identity(_op, id, id), do: :ok
  defp identity(_op, _pinned, _other), do: {:error, Shares.identity_changed()}

  defp allowed(_share, %{name: name}) when name in @own, do: :ok

  defp allowed(share, op) do
    case deny(share, op) do
      nil ->
        :ok

      {reason, fix} ->
        {:error,
         Error.new(
           :forbidden,
           "the share \"#{share.name}\" does not allow #{op.name}: #{fix} (an admin of the sharing instance changes it with ket_shares.update)",
           %{reason: reason, op: op.name}
         )}
    end
  end

  # in the order they are reported
  @rules ~w(not_shareable mode allow_destructive data_kinds sql ops row_filter)

  @doc "Why `share` does not allow `op`: `{reason, what to change}`, or nil when it does."
  @spec deny(map(), Ket.Op.t()) :: {String.t(), String.t()} | nil
  def deny(share, op) do
    kinds = kinds(op)

    Enum.find_value(@rules, fn rule ->
      with fix when is_binary(fix) <- refuse(rule, share, op, kinds), do: {rule, fix}
    end)
  end

  defp refuse("not_shareable", _share, op, _kinds),
    do: unless_ok(shareable?(op), "this Op is never shared")

  defp refuse("mode", share, op, _kinds),
    do: unless_ok(mode?(share, op), "its mode is read, this Op writes")

  defp refuse("allow_destructive", share, op, _kinds) do
    ok = share.allow_destructive or not risky?(op)
    unless_ok(ok, "this Op is #{op.risk} and allow_destructive is off")
  end

  defp refuse("data_kinds", share, _op, kinds) do
    missing = kinds -- share.data_kinds
    unless_ok(missing == [], "add #{Enum.join(missing, ", ")} to its data_kinds")
  end

  defp refuse("sql", share, op, _kinds),
    do: unless_ok(share.sql or not sql?(op), "its sql setting is off")

  defp refuse("ops", share, op, kinds),
    do: unless_ok(matches?(share, op, kinds), "no pattern in its ops matches")

  defp refuse("row_filter", share, op, kinds) do
    filtered = Enum.filter(Filters.closure(kinds), &is_map_key(share.row_filters, &1))

    cond do
      filtered != [] ->
        "#{Enum.join(filtered, ", ")} has a row filter, which Ops do not apply (peering.query, peering.obs_query and peering.export do)"

      share.row_filters != %{} and not known?(op) ->
        "it has row filters, and Ket cannot tell which data this Op reads; remove the row filters or leave the Op out"

      true ->
        nil
    end
  end

  defp unless_ok(ok, fix), do: if(ok, do: nil, else: fix)

  defp shareable?(op) do
    Authz.shareable?(op.permission) and not op.sensitive and not op.secret_output and
      op.scope != :instance and op.toolset != :peering and
      op.name not in @never
  end

  defp mode?(%{mode: mode}, _op) when mode in ["read_write", :read_write], do: true

  # some read Ops of a write permission run code or call out (a scratch run, a prompt test)
  defp mode?(_share, op), do: op.risk == :read and String.ends_with?(op.permission, ":read")

  defp risky?(op), do: op.risk in [:destructive, :irreversible, :egress] or op.confirm != :never

  defp matches?(%{ops: nil}, op, _kinds),
    do:
      match?({:own, _}, source(op)) and op.risk == :read and
        String.ends_with?(op.permission, ":read") and op.name not in @costly

  defp matches?(%{ops: patterns}, op, _kinds),
    do: Enum.any?(patterns, &Grants.glob?(String.split(&1, "*"), op.name))

  @doc "Every Op `share` (a `Ket.Peering.Share`, an actor's scope or share fields) allows, by name."
  @spec ops(map()) :: [Ket.Op.t()]
  def ops(share) do
    share = gated(share)
    Ket.Ops.all() |> Enum.filter(&(deny(share, &1) == nil)) |> Enum.sort_by(& &1.name)
  end

  @doc "Every Op some share can allow, by name."
  @spec candidates() :: [Ket.Op.t()]
  def candidates,
    do: Ket.Ops.all() |> Enum.filter(&shareable?/1) |> Enum.sort_by(& &1.name)

  @doc "The patterns of `share.ops` that allow nothing under the rest of the share."
  @spec idle_patterns(map()) :: [String.t()]
  def idle_patterns(%{ops: nil}), do: []

  def idle_patterns(%{ops: patterns} = share),
    do: Enum.filter(patterns, &(ops(Map.put(share, :ops, [&1])) == []))

  @doc "Why `pattern` of `share` allows nothing: the first Op it names and what refuses it; nil when it names none."
  @spec why_idle(map(), String.t()) :: {String.t(), String.t()} | nil
  def why_idle(share, pattern) do
    share = gated(Map.put(share, :ops, [pattern]))
    parts = String.split(pattern, "*")

    with %{} = op <-
           Ket.Ops.all() |> Enum.sort_by(& &1.name) |> Enum.find(&Grants.glob?(parts, &1.name)),
         {_, fix} <- deny(share, op),
         do: {op.name, fix}
  end

  # the share fields the gate reads, for scopes that have not got all of them (a pairing request)
  defp gated(share),
    do:
      Map.merge(
        %{allow_destructive: false, row_filters: %{}, sql: true},
        Map.delete(share, :__struct__)
      )

  @doc """
  An input error of a peer whose cached schema (`ket-op-schema`) is not ours: `details.reason` says
  `peer_schema_mismatch`, `details.fields` the paths, `details.schema_hash` the schema to fetch (21 §8.4).
  """
  @spec mismatch({:error, Error.t()} | {:ok, term()}, Actor.t(), Ket.Op.t(), keyword()) ::
          {:error, Error.t()} | {:ok, term()}
  def mismatch({:error, %Error{code: :invalid_input} = e}, %Actor{kind: :peer}, op, opts) do
    sent = (opts[:peer] || %{})[:op_schema]
    ours = PeerSchemas.hash(op)

    if is_binary(sent) and sent != ours do
      details =
        Map.merge(e.details, %{
          reason: "peer_schema_mismatch",
          fields: Enum.map(e.details[:errors] || [], & &1.path),
          schema_hash: ours
        })

      {:error,
       %{
         e
         | details: details,
           message: "#{e.message}: its schema here differs from the one the caller knows"
       }}
    else
      {:error, e}
    end
  end

  def mismatch(result, _actor, _op, _opts), do: result

  @refusals [:forbidden, :peer_identity_changed, :peer_upgrade_required]

  @doc """
  Audits a refused call of a peer (21 §8.1): a key that leaked and is tried out leaves a trace. The row has the
  reason and the instance id the caller claimed.
  """
  @spec note_refusal(term(), Actor.t(), Ket.Op.t(), keyword()) :: :ok
  def note_refusal({:error, %Error{} = e}, %Actor{kind: :peer} = actor, op, opts) do
    reason = e.details[:reason]

    # what `peering.call` was refused inside is the entry of the Op it ran
    if (e.code in @refusals and {op.name, e.code} != {"peering.call", :forbidden}) or
         reason == "handshake_required" do
      {:ok, _} =
        Audit.record(%{
          org_id: actor.org_id,
          actor_kind: "peer",
          actor_id: actor.id,
          on_behalf_of: actor.share.peer_instance_id,
          key_id: actor.key_id,
          op: if(op.risk == :read, do: "read:" <> op.name, else: op.name),
          resource_type: op.name |> String.split(".") |> hd(),
          changes: %{
            refused: [nil, reason || to_string(e.code)],
            caller_instance_id: [nil, claimed((opts[:peer] || %{})[:instance_id])]
          },
          ip: opts[:ip],
          user_agent: opts[:user_agent],
          request_id: actor.request_id
        })
    end

    :ok
  end

  def note_refusal(_result, _actor, _op, _opts), do: :ok

  # a header: any bytes
  defp claimed(id) when is_binary(id), do: if(String.valid?(id), do: String.slice(id, 0, 64))
  defp claimed(_id), do: nil

  @doc "Runs `fun` in one of the share's concurrency slots (`concurrent_queries`); the handshake is not counted."
  def slot(%Actor{kind: :peer, share: share}, %{name: name}, fun) when name not in @handshake,
    do: Peering.slot(share, fun)

  def slot(_actor, _op, fun), do: fun.()
end
