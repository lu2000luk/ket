defmodule Ket.AlertRules do
  @moduledoc """
  Ops alert rules, incidents and their routing (12 §4, R-30). `Ket.Alerts` keeps the channel senders; this context
  adds the second rule kind on top of them and the incident list every source shares:

    * rules (`Ket.AlertRules.Rule`) at org (the instance rules of `/admin/alerts`), project or env level: a
      threshold over a metric of `Ket.AlertRules.Metrics` (evaluated every minute by
      `Ket.AlertRules.Jobs.Evaluate`, all three analytics backends), or an event of the internal bus
      (`on_event/1`);
    * incidents (`Ket.AlertRules.Incident`): one open per (org, dedup key), `pending → firing → resolved`
      (`Ket.AlertRules.State`), reopened when they fire again within 5 min of resolving, flapping after more than
      4 transitions in an hour (notified once, then again only when stable for 30 min); crash rules record theirs
      through `open_external/1` and `resolve_external/3`;
    * routing (`Ket.AlertRules.Routing`): a rule's routes, else the default routes of its env, project or org
      (`Ket.AlertRules.Settings`); each route names a `notification_channel` integration, a minimum severity,
      whether resolves are sent, and quiet hours (`suppress` records the notification as suppressed, `defer`
      sends one summary per route when the window ends; `except_severity`, default critical, goes through);
      `repeat_interval_s` re-notifies a firing incident that nobody acked; Alertmanager routes are re-posted
      every 2 min while firing (Alertmanager resolves alerts that stop arriving);
    * delivery (`Ket.AlertRules.Delivery` + `Ket.AlertRules.Jobs.Notify`, queue `webhooks`): through
      `Ket.Integrations.deliver/3`, honouring 429 `Retry-After`, retries capped at 1 h (an older alert is stale).

  `target` is `%{org_id, project_id, env_id}` as `Ket.Ops` resolves it. An org target sees the org's rules; a
  project target its project's rules and those of its environments; an env target its own and the project's.
  Defaults (12 §4.2) are seeded once per org, enabled and without routes (they show on `/admin/alerts` and notify
  nobody until a channel is picked).

  As built (#232): one analytics statement per rule and minute (not one per table and env: rule counts are small;
  batch them when they are not); Oban (not Pro) has no partitions, so deliveries to one integration may overlap
  instead of running one at a time.
  """
  use Boundary,
    deps: [
      Ket.Actor,
      Ket.AdSpend,
      Ket.Alerts,
      Ket.Analytics,
      Ket.Backups,
      Ket.Cloudflare,
      Ket.Connectors,
      Ket.Error,
      Ket.Health,
      Ket.ID,
      Ket.Ingest,
      Ket.Integrations,
      Ket.Krm,
      Ket.Otel,
      Ket.Query,
      Ket.Railway,
      Ket.Repo,
      Ket.Scripts,
      Ket.Telemetry,
      Ket.Tenancy,
      Ket.Types.JSON,
      Ket.Webhooks
    ],
    exports: [
      Cloudflare,
      CloudflareDelivery,
      Delivery,
      Imported,
      Incident,
      Krm,
      Metrics,
      NodeMetrics,
      Railway,
      Routing,
      Rule,
      Settings,
      State,
      Jobs.Evaluate,
      Jobs.Notify
    ]

  import Ecto.Query, only: [from: 2]

  require Logger

  alias Ket.AlertRules.{
    Delivery,
    Incident,
    Krm,
    Metrics,
    NodeMetrics,
    Routing,
    Rule,
    Settings,
    State
  }

  alias Ket.AlertRules.Jobs.{Evaluate, Notify}
  alias Ket.{Error, Repo, Tenancy}
  alias Ket.Otel.Forward

  @reopen_s 300
  @am_repeat_s 120

  @type target :: %{
          required(:org_id) => String.t(),
          optional(:project_id) => String.t() | nil,
          optional(:env_id) => String.t() | nil
        }

  @doc "Oban: the minute evaluator on the default queue (deliveries use `webhooks`)."
  def jobs, do: [crontab: [Evaluate.cron()]]

  @doc "Children of every node: the node metrics publisher and store."
  def child_specs, do: [NodeMetrics]

  @doc "The metric catalog (`Ket.AlertRules.Metrics.catalog/0`)."
  defdelegate metrics(), to: Metrics, as: :catalog

  # --- rules --------------------------------------------------------------------------------------------------------

  @doc "The rules visible from `target`, oldest first, paged (`limit`, `after`); `q` searches the name and metric."
  @spec list_rules(target(), keyword()) ::
          {:ok, {[Rule.t()], String.t() | nil}} | {:error, Error.t()}
  def list_rules(target, opts) do
    target
    |> visible_rules()
    |> Repo.Page.search([:name, :metric], opts[:q])
    |> Repo.Page.query([asc: :inserted_at, asc: :id], opts[:limit], opts[:after])
  end

  @doc "One rule visible from `target`, or `not_found`."
  @spec get_rule(target(), String.t()) :: {:ok, Rule.t()} | {:error, Error.t()}
  def get_rule(target, id) do
    with {:ok, _} <- id_of(id, "alr"),
         %Rule{} = r <- Repo.one(from r in visible_rules(target), where: r.id == ^id) do
      {:ok, r}
    else
      _ -> {:error, Error.new(:not_found, "alert rule not found")}
    end
  end

  @doc "Creates a rule at `target`'s level. `{:ok, rule}` or a validation error."
  @spec create_rule(target(), map(), String.t()) ::
          {:ok, Rule.t()} | {:error, Error.t() | Ecto.Changeset.t()}
  def create_rule(target, attrs, created_by) do
    rule = %Rule{
      org_id: target.org_id,
      project_id: target[:project_id],
      env_id: target[:project_id] && target[:env_id],
      created_by: created_by
    }

    with {:ok, cs} <- validated(rule, attrs), do: Repo.insert(cs)
  end

  @doc "Changes the given fields of a rule (lists replaced whole). `{:ok, rule, changes}`."
  @spec update_rule(target(), String.t(), map()) ::
          {:ok, Rule.t(), map()} | {:error, Error.t() | Ecto.Changeset.t()}
  def update_rule(target, id, attrs) do
    with {:ok, r} <- get_rule(target, id),
         {:ok, cs} <- validated(r, attrs),
         {:ok, r2} <- Repo.update(cs) do
      if cs.changes[:enabled] == false, do: close_silently(r2)
      {:ok, r2, cs.changes}
    end
  end

  @doc "Deletes a rule; its open incidents resolve without notifications."
  @spec delete_rule(target(), String.t()) :: {:ok, Rule.t()} | {:error, Error.t()}
  def delete_rule(target, id) do
    with {:ok, r} <- get_rule(target, id) do
      now = DateTime.utc_now()

      Repo.update_all(
        from(i in Incident, where: i.rule_id == ^r.id and i.state != :resolved),
        set: [state: :resolved, resolved_at: now, updated_at: now]
      )

      Repo.delete(r)
    end
  end

  @doc "Enables or disables a rule; disabling resolves its open incidents silently."
  @spec set_enabled(target(), String.t(), boolean()) :: {:ok, Rule.t()} | {:error, Error.t()}
  def set_enabled(target, id, enabled) do
    with {:ok, r} <- get_rule(target, id),
         {:ok, r} <- r |> Ecto.Changeset.change(enabled: enabled) |> Repo.update() do
      unless enabled, do: close_silently(r)
      {:ok, r}
    end
  end

  @doc "Mutes a rule's notifications until `until` (nil unmutes); evaluation and incidents go on."
  @spec mute(target(), String.t(), DateTime.t() | nil) :: {:ok, Rule.t()} | {:error, Error.t()}
  def mute(target, id, until) do
    with {:ok, r} <- get_rule(target, id),
         do: r |> Ecto.Changeset.change(muted_until: until) |> Repo.update()
  end

  defp close_silently(rule) do
    now = DateTime.utc_now()

    Repo.update_all(
      from(i in Incident, where: i.rule_id == ^rule.id and i.state != :resolved),
      set: [state: :resolved, resolved_at: now, updated_at: now]
    )
  end

  defp validated(rule, attrs) do
    attrs = stringify(attrs)
    cs = Rule.changeset(rule, Map.drop(attrs, ["routes"]))

    with :ok <- valid?(cs),
         {:ok, routes} <- Routing.routes(Map.get(attrs, "routes", rule.routes), "routes") |> err(),
         r = Ecto.Changeset.apply_changes(cs),
         {:ok, agg} <- Metrics.validate(r, Rule.level(r)) |> err(),
         :ok <- event_shape(r),
         :ok <- connector_kind(r) do
      d = Metrics.absence_default(r, agg)

      {:ok,
       cs
       |> krm_no_data(rule, attrs)
       |> Ecto.Changeset.put_change(:routes, routes)
       |> Ecto.Changeset.put_change(:aggregation, agg)
       |> Ecto.Changeset.put_change(:op, d.op)
       |> Ecto.Changeset.put_change(:threshold, d.threshold)
       |> normalize_group()}
    end
  end

  # 26 §14: a new krm.metric rule alerts when its metric stops on a reachable monitor (`Ket.AlertRules.Krm`)
  defp krm_no_data(cs, %Rule{id: nil}, attrs) do
    if Ecto.Changeset.get_field(cs, :metric) == "krm.metric" and
         not Map.has_key?(attrs, "no_data"),
       do: Ecto.Changeset.put_change(cs, :no_data, :alert),
       else: cs
  end

  defp krm_no_data(cs, _rule, _attrs), do: cs

  defp valid?(%Ecto.Changeset{valid?: true}), do: :ok
  defp valid?(cs), do: {:error, cs}

  defp err({:error, msg}) when is_binary(msg), do: {:error, Error.new(:invalid_input, msg)}
  defp err(ok), do: ok

  defp event_shape(%Rule{kind: :event, group_by: g}) when g not in [nil, []],
    do: {:error, Error.new(:invalid_input, "event rules have no group_by")}

  defp event_shape(_r), do: :ok

  # connector_query reads Prometheus-shaped series: only prometheus, or loki (metric queries), connectors
  defp connector_kind(%Rule{
         metric: "connector_query",
         project_id: p,
         filters: %{"connector" => ref}
       })
       when is_binary(p) do
    case Ket.Connectors.get(%{project_id: p}, ref) do
      {:ok, %{kind: k}} when k in [:prometheus, :loki] ->
        :ok

      {:ok, %{kind: k}} ->
        {:error,
         Error.new(
           :invalid_input,
           "connector_query needs a prometheus or loki connector, not #{k}"
         )}

      {:error, _} = err ->
        err
    end
  end

  defp connector_kind(_r), do: :ok

  defp normalize_group(cs) do
    case Ecto.Changeset.get_change(cs, :group_by) do
      nil -> cs
      g -> Ecto.Changeset.put_change(cs, :group_by, Enum.map(g, &to_string/1))
    end
  end

  defp visible_rules(%{project_id: p, env_id: e} = t) when is_binary(p) and is_binary(e),
    do:
      from(r in Rule,
        where:
          r.org_id == ^t.org_id and r.project_id == ^p and (is_nil(r.env_id) or r.env_id == ^e)
      )

  defp visible_rules(%{project_id: p} = t) when is_binary(p),
    do: from(r in Rule, where: r.org_id == ^t.org_id and r.project_id == ^p)

  defp visible_rules(t),
    do: from(r in Rule, where: r.org_id == ^t.org_id and is_nil(r.project_id))

  # --- test (preview) -----------------------------------------------------------------------------------------------

  @doc """
  Evaluates a rule now without saving it (`attrs` as for create, or `id` of a saved rule plus changed fields):
  `%{groups: [%{labels, value, condition, state}], series: [%{at, groups: [%{labels, value}]}]}`; `points`
  (0..24, default 0) earlier windows for a preview chart, one window apart.
  """
  @spec test_rule(target(), map(), keyword()) ::
          {:ok, map()} | {:error, Error.t() | Ecto.Changeset.t()}
  def test_rule(target, attrs, opts \\ []) do
    {id, attrs} = Map.pop(stringify(attrs), "id")
    now = opts[:now] || DateTime.utc_now()

    with {:ok, r0} <- preview_base(target, id),
         {:ok, cs} <- validated(r0, attrs),
         rule = Ecto.Changeset.apply_changes(cs),
         :ok <- threshold_only(rule),
         envs = envs(rule),
         {:ok, rows} <- Metrics.values(rule, envs, now, opts) |> analytics_error() do
      rows = valued(rows)
      open = if rule.id, do: open_incidents(rule), else: %{}
      groups = Enum.map(rows, &preview_group(rule, open, &1, now))

      series =
        for k <- min(opts[:points] || 0, 24)..1//-1 do
          at = DateTime.add(now, -k * rule.window_s)
          %{at: at, groups: preview_window(Metrics.values(rule, envs, at, opts))}
        end

      {:ok,
       %{
         metric: rule.metric,
         aggregation: rule.aggregation,
         groups: groups,
         series: series ++ [%{at: now, groups: preview_window({:ok, rows})}]
       }}
    end
  end

  defp preview_base(target, nil),
    do:
      {:ok,
       %Rule{
         org_id: target.org_id,
         project_id: target[:project_id],
         env_id: target[:project_id] && target[:env_id]
       }}

  defp preview_base(target, id), do: get_rule(target, id)

  defp preview_group(rule, open, {labels, v}, now) do
    inc = rule.id && open[dedup_key(rule, labels)]

    %{
      labels: labels,
      value: v,
      condition: State.condition(rule, {:value, v}),
      state: would_be(State.step(rule, inc, {:value, v}, now), inc)
    }
  end

  defp preview_window({:ok, rows}),
    do: rows |> valued() |> Enum.map(fn {l, v} -> %{labels: l, value: v} end)

  defp preview_window(_), do: []

  # a krm.metric group whose series stopped has no value (`Ket.AlertRules.Krm.values/4`)
  defp valued(rows), do: Enum.reject(rows, &is_nil(elem(&1, 1)))

  defp threshold_only(%Rule{kind: :threshold}), do: :ok

  defp threshold_only(_r),
    do:
      {:error,
       Error.new(:invalid_input, "event rules fire on events; only threshold rules can be tested")}

  defp analytics_error({:error, %Error{} = e}), do: {:error, e}

  defp analytics_error({:error, e}),
    do: {:error, Error.new(:unavailable, "the metric could not be read: #{short(e)}")}

  defp analytics_error(ok), do: ok

  defp would_be(:none, _inc), do: "ok"
  defp would_be({:open, s}, _inc), do: to_string(s)
  defp would_be(:fire, _inc), do: "firing"
  defp would_be(:clear, _inc), do: "ok"
  defp would_be(:resolve, _inc), do: "resolved"
  defp would_be({:stay, _}, inc), do: to_string(inc.state)

  @doc """
  The KRM pickers of the rule editor at `target` (26 §14): the metric names its environments' monitors sent and,
  with `metric`, that metric's label keys with their values (plus `monitor` with the monitor names).
  """
  @spec krm_catalog(target(), String.t() | nil, keyword()) :: {:ok, map()} | {:error, Error.t()}
  def krm_catalog(target, metric, opts \\ []) do
    %Rule{
      org_id: target.org_id,
      project_id: target[:project_id],
      env_id: target[:project_id] && target[:env_id]
    }
    |> envs()
    |> Krm.catalog(metric, opts)
    |> analytics_error()
  end

  # --- settings -----------------------------------------------------------------------------------------------------

  @doc "The settings row of exactly `target`'s scope (defaults when none is stored)."
  @spec get_settings(target()) :: Settings.t()
  def get_settings(target) do
    Repo.one(settings_query(target)) ||
      %Settings{
        org_id: target.org_id,
        project_id: target[:project_id],
        env_id: target[:project_id] && target[:env_id],
        default_routes: [],
        quiet_hours: nil
      }
  end

  @doc "Sets `default_routes` and/or `quiet_hours` (null removes them) of `target`'s scope."
  @spec update_settings(target(), map()) :: {:ok, Settings.t()} | {:error, Error.t()}
  def update_settings(target, attrs) do
    attrs = stringify(attrs)
    s = get_settings(target)

    with {:ok, routes} <-
           Routing.routes(Map.get(attrs, "default_routes", s.default_routes), "default_routes")
           |> err(),
         {:ok, qh} <- Routing.quiet_hours(Map.get(attrs, "quiet_hours", s.quiet_hours)) |> err() do
      s
      |> Ecto.Changeset.change(default_routes: routes, quiet_hours: qh)
      |> Repo.insert_or_update()
    end
  end

  defp settings_query(%{project_id: p, env_id: e} = t) when is_binary(p) and is_binary(e),
    do: from(s in Settings, where: s.org_id == ^t.org_id and s.env_id == ^e)

  defp settings_query(%{project_id: p} = t) when is_binary(p),
    do:
      from(s in Settings,
        where: s.org_id == ^t.org_id and s.project_id == ^p and is_nil(s.env_id)
      )

  defp settings_query(t),
    do: from(s in Settings, where: s.org_id == ^t.org_id and is_nil(s.project_id))

  # the chain env → project → org: the most specific non-empty value of each field
  defp effective_settings(org_id, project_id, env_id) do
    rows =
      [
        env_id &&
          Repo.one(settings_query(%{org_id: org_id, project_id: project_id, env_id: env_id})),
        project_id && Repo.one(settings_query(%{org_id: org_id, project_id: project_id})),
        Repo.one(settings_query(%{org_id: org_id}))
      ]
      |> Enum.reject(&is_nil/1)

    %{
      routes:
        Enum.find_value(rows, [], &if(&1.default_routes not in [nil, []], do: &1.default_routes)),
      quiet: Enum.find_value(rows, & &1.quiet_hours)
    }
  end

  # --- incidents ----------------------------------------------------------------------------------------------------

  @doc """
  Incidents visible from `target`, newest first, paged; filters `state`, `severity`, `source`, `rule_id`,
  `q` (title).
  """
  @spec list_incidents(target(), keyword()) ::
          {:ok, {[Incident.t()], String.t() | nil}} | {:error, Error.t()}
  def list_incidents(target, opts) do
    q =
      Enum.reduce([:state, :severity, :source, :rule_id], visible_incidents(target), fn k, q ->
        case opts[k] do
          nil -> q
          v when k == :state -> from(i in q, where: i.state == ^String.to_existing_atom(v))
          v -> from(i in q, where: field(i, ^k) == ^v)
        end
      end)

    q
    |> Repo.Page.search([:title], opts[:q])
    |> Repo.Page.query([desc: :started_at, desc: :id], opts[:limit], opts[:after])
  end

  @doc "One incident visible from `target` with its last 50 deliveries."
  @spec get_incident(target(), String.t()) ::
          {:ok, Incident.t(), [Delivery.t()]} | {:error, Error.t()}
  def get_incident(target, id) do
    with {:ok, _} <- id_of(id, "inc"),
         %Incident{} = i <- Repo.one(from i in visible_incidents(target), where: i.id == ^id) do
      ds =
        Repo.all(
          from d in Delivery,
            where: d.incident_id == ^i.id,
            order_by: [desc: d.inserted_at, desc: d.id],
            limit: 50
        )

      {:ok, i, ds}
    else
      _ -> {:error, Error.new(:not_found, "incident not found")}
    end
  end

  @doc "Acknowledges an open incident: repeats stop, resolve notices still go out."
  @spec ack(target(), String.t(), String.t()) :: {:ok, Incident.t()} | {:error, Error.t()}
  def ack(target, id, by) do
    with {:ok, i, _} <- get_incident(target, id),
         :ok <- open?(i),
         do:
           i |> Ecto.Changeset.change(acked_by: by, acked_at: DateTime.utc_now()) |> Repo.update()
  end

  @doc "Resolves an open incident by hand (routes that send resolves are told); a rule that still holds reopens it."
  @spec resolve_incident(target(), String.t(), String.t()) ::
          {:ok, Incident.t()} | {:error, Error.t()}
  def resolve_incident(target, id, by) do
    with {:ok, i, _} <- get_incident(target, id),
         :ok <- open?(i) do
      now = DateTime.utc_now()
      was_firing? = i.state == :firing
      i = update!(i, state: :resolved, resolved_at: now, acked_by: i.acked_by || by)

      if was_firing? do
        notify(i, rule_of(i), :resolved, now)
        annotate(i, :resolved)
      end

      {:ok, i}
    end
  end

  defp open?(%Incident{state: s}) when s in [:pending, :firing], do: :ok
  defp open?(_i), do: {:error, Error.new(:conflict, "the incident is resolved")}

  @doc """
  Sends a test notification of incident `id` through `integration` (a name), or through every route of the
  incident's rule when nil, ignoring quiet hours. Returns the deliveries queued.
  """
  @spec notify_test(target(), String.t(), String.t() | nil) ::
          {:ok, [Delivery.t()]} | {:error, Error.t()}
  def notify_test(target, id, integration) do
    with {:ok, i, _} <- get_incident(target, id) do
      routes =
        case integration do
          nil -> routes_for(i, rule_of(i))
          name -> [%{"integration" => name, "min_severity" => "info"}]
        end

      case routes do
        [] ->
          {:error, Error.new(:invalid_input, "the incident has no routes: name an integration")}

        routes ->
          {:ok, Enum.map(routes, &queue(i, &1, :test, :pending))}
      end
    end
  end

  defp visible_incidents(%{project_id: p, env_id: e} = t) when is_binary(p) and is_binary(e),
    do:
      from(i in Incident,
        where:
          i.org_id == ^t.org_id and i.project_id == ^p and (is_nil(i.env_id) or i.env_id == ^e)
      )

  defp visible_incidents(%{project_id: p} = t) when is_binary(p),
    do: from(i in Incident, where: i.org_id == ^t.org_id and i.project_id == ^p)

  defp visible_incidents(t),
    do: from(i in Incident, where: i.org_id == ^t.org_id and is_nil(i.project_id))

  # --- evaluation ---------------------------------------------------------------------------------------------------

  @doc """
  One evaluation tick at `now` (the cron job): seeds defaults of new orgs, evaluates every enabled threshold rule,
  resolves quiet event incidents, sends repeats and flapping-stable notices, and the quiet-hours summaries.
  Opts go to `Ket.AlertRules.Metrics.values/4` (`conn`, `database`, `nodes`).
  """
  @spec evaluate(DateTime.t(), keyword()) :: :ok
  def evaluate(now \\ DateTime.utc_now(), opts \\ []) do
    now = usec(now)
    seed_all()

    for rule <- Repo.all(from r in Rule, where: r.enabled and r.kind == :threshold),
        do: guarded(fn -> evaluate_rule(rule, now, opts) end, rule)

    guarded(fn -> quiet_events(now) end, nil)
    guarded(fn -> repeats(now) end, nil)
    guarded(fn -> stable_flaps(now) end, nil)
    guarded(fn -> summaries(now) end, nil)
    :ok
  end

  defp guarded(fun, rule) do
    fun.()
  rescue
    e ->
      Logger.warning(
        "alert evaluation#{rule && " of " <> rule.id} failed: #{Exception.message(e)}"
      )

      :error
  end

  @doc "Evaluates one threshold rule at `now` (the cron's step; tests call it directly)."
  @spec evaluate_rule(Rule.t(), DateTime.t(), keyword()) :: :ok | {:error, term()}
  def evaluate_rule(%Rule{} = rule, now, opts \\ []) do
    now = usec(now)
    envs = envs(rule)

    case Metrics.values(rule, envs, now, opts) do
      {:ok, rows} ->
        apply_rows(rule, rows, envs, now)

      {:error, e} ->
        Logger.warning("alert rule #{rule.id}: the metric could not be read: #{short(e)}")
        {:error, e}
    end
  end

  defp apply_rows(rule, rows, envs, now) do
    open = open_incidents(rule)
    keep? = Krm.no_data_keep(rule, envs)

    missing_obs =
      if Metrics.zero?(rule.metric, rule.aggregation), do: {:value, 0.0}, else: :no_data

    # no data on a KRM group whose monitor is unreachable keeps the state: krm.offline pages for that outage
    observe = fn labels, obs ->
      r = if obs == :no_data and keep?.(labels), do: %{rule | no_data: :keep}, else: rule
      step(r, open[dedup_key(rule, labels)], labels, obs, now)
    end

    seen =
      for {labels, v} <- rows do
        observe.(labels, if(is_nil(v), do: :no_data, else: {:value, v}))
        dedup_key(rule, labels)
      end

    # open groups without a row, and (no group_by) the base groups that never had one
    base =
      if rule.group_by in [nil, []] and rule.kind == :threshold,
        do: base_labels(rule, envs),
        else: []

    candidates =
      Map.new(base, &{dedup_key(rule, &1), &1})
      |> Map.merge(Map.new(open, fn {k, i} -> {k, i.labels} end))

    for {key, labels} <- candidates,
        key not in seen,
        do: observe.(labels, missing_obs)

    :ok
  end

  defp base_labels(rule, envs) do
    if Metrics.by_env?(rule) and env_metric?(rule),
      do: Enum.map(envs, &%{"env" => &1.id}),
      else: [%{}]
  end

  defp env_metric?(rule) do
    case Metrics.fetch(rule.metric) do
      {:ok, %{scope: "env"}} -> true
      _ -> false
    end
  end

  defp obs_value({:value, v}), do: v
  defp obs_value(:no_data), do: nil

  defp step(rule, inc, labels, obs, now) do
    value = obs_value(obs)

    case State.step(rule, inc, obs, now) do
      :none -> :ok
      {:open, state} -> open(rule, labels, value, state, now)
      :fire -> fire(update!(inc, value: value, last_eval_at: now), rule, now)
      :clear -> update!(inc, state: :resolved, resolved_at: now, last_eval_at: now)
      :resolve -> resolve(update!(inc, value: value, last_eval_at: now, ok_count: 0), rule, now)
      {:stay, n} -> update!(inc, ok_count: n, value: value || inc.value, last_eval_at: now)
    end
  end

  defp open(rule, labels, value, state, now) do
    key = dedup_key(rule, labels)

    case recent(rule, key, now) do
      %Incident{} = i ->
        # fired again within 5 min of resolving: the same incident, firing again
        i =
          update!(i,
            state: :firing,
            resolved_at: nil,
            value: value,
            ok_count: 0,
            last_eval_at: now
          )

        transitioned(i, rule, :firing, now)

      nil ->
        i =
          Repo.insert!(%Incident{
            rule_id: rule.id,
            source: "ket_rule",
            org_id: rule.org_id,
            project_id: rule.project_id,
            env_id: rule.env_id || labels["env"],
            dedup_key: key,
            state: state,
            severity: rule.severity,
            title: title(rule, labels),
            summary: summary(rule, value),
            labels: labels,
            value: value,
            transitions: [],
            started_at: now,
            firing_at: if(state == :firing, do: now),
            last_eval_at: now
          })

        if state == :firing, do: transitioned(i, rule, :firing, now), else: i
    end
  end

  defp recent(rule, key, now) do
    since = DateTime.add(now, -@reopen_s)

    Repo.one(
      from i in Incident,
        where:
          i.rule_id == ^rule.id and i.dedup_key == ^key and i.state == :resolved and
            not is_nil(i.firing_at) and i.resolved_at >= ^since,
        order_by: [desc: i.resolved_at],
        limit: 1
    )
  end

  defp fire(inc, rule, now) do
    inc = update!(inc, state: :firing, firing_at: now, summary: summary(rule, inc.value))
    transitioned(inc, rule, :firing, now)
  end

  defp resolve(inc, rule, now) do
    inc = update!(inc, state: :resolved, resolved_at: now)
    transitioned(inc, rule, :resolved, now)
  end

  # a transition: recorded for flapping; a flapping incident notifies once, then waits until it is stable
  defp transitioned(inc, rule, transition, now) do
    trans = State.push(inc.transitions, now)
    flapping? = State.flapping?(trans, now)
    was = inc.flapping
    inc = update!(inc, transitions: trans, flapping: was or flapping?)

    unless was do
      notify(inc, rule, transition, now)
      annotate(inc, transition)
      bus(inc, transition)
    end

    inc
  end

  # a transition reaches the peers (21 §9.4) and Grafana
  defp annotate(inc, transition) do
    forward(inc, transition)
    grafana(inc, transition)
  end

  # peers with an `alerts` forward rule hear of it (21 §9.4), except of what a peer told us: they would echo
  defp forward(%{source: "ket_peer"}, _transition), do: :ok

  defp forward(inc, transition) do
    alert = %{
      "id" => inc.id,
      "title" => inc.title,
      "status" => Atom.to_string(transition),
      "severity" => inc.severity,
      "summary" => inc.summary,
      "labels" => inc.labels || %{},
      "source" => inc.source
    }

    scope = Map.take(inc, [:org_id, :project_id, :env_id])
    Repo.after_commit(fn -> Forward.alert(Map.put(scope, :alert, alert)) end)
    :ok
  end

  # an env incident is a chart annotation (`bus/2`, 22 §19) and reaches Grafana as one; an incident outside an
  # environment has no chart: a one-off Grafana annotation (12 §7.4), a point firing, the region it fired over resolved
  defp grafana(%{env_id: env}, _transition) when is_binary(env), do: :ok

  defp grafana(inc, transition) do
    at = inc.firing_at || inc.started_at

    {text, until} =
      if transition == :resolved,
        do: {"Resolved: " <> inc.title, inc.resolved_at || DateTime.utc_now()},
        else: {"Firing: " <> inc.title, nil}

    Ket.Integrations.annotate(
      %{org_id: inc.org_id, project_id: inc.project_id, env_id: nil},
      "incident",
      %{text: text, at: at, until: until, tags: [inc.source, inc.severity]}
    )
  end

  # the env events `incident.firing` / `incident.resolved` (automatic `incident` annotations, 22 §19); event
  # alert rules cannot listen to them (`Metrics` lists their types), so an incident never opens another
  defp bus(%Incident{env_id: env} = inc, transition) when is_binary(env) do
    :ok =
      Ket.Webhooks.enqueue(
        "incident.#{transition}",
        env,
        %Ket.Actor{kind: :system, id: "system"},
        %{
          id: inc.id,
          rule_id: inc.rule_id,
          title: inc.title,
          severity: inc.severity,
          state: Atom.to_string(inc.state),
          started_at: inc.started_at,
          firing_at: inc.firing_at,
          resolved_at: inc.resolved_at
        }
      )
  end

  defp bus(_inc, _transition), do: :ok

  defp stable_flaps(now) do
    for i <- Repo.all(from i in Incident, where: i.flapping and i.source == "ket_rule"),
        State.stable?(i.transitions, now) do
      i = update!(i, flapping: false)
      notify(i, rule_of(i), if(i.state == :resolved, do: :resolved, else: :firing), now)
    end
  end

  defp open_incidents(rule) do
    from(i in Incident, where: i.rule_id == ^rule.id and i.state in [:pending, :firing])
    |> Repo.all()
    |> Map.new(&{&1.dedup_key, &1})
  end

  @doc "The dedup key of a rule's group: the rule id and its labels."
  @spec dedup_key(Rule.t(), map()) :: String.t()
  def dedup_key(rule, labels) when map_size(labels) == 0, do: rule.id

  def dedup_key(rule, labels),
    do: rule.id <> "|" <> Enum.map_join(Enum.sort(labels), ",", fn {k, v} -> "#{k}=#{v}" end)

  defp title(rule, labels) when map_size(labels) == 0, do: rule.name

  defp title(rule, labels),
    do: rule.name <> " · " <> Enum.map_join(Enum.sort(labels), " ", fn {k, v} -> "#{k}=#{v}" end)

  defp summary(%Rule{kind: :event} = rule, _v), do: "#{rule.metric} event"
  defp summary(_rule, nil), do: "no data"

  defp summary(rule, v) do
    unit =
      case Metrics.fetch(rule.metric) do
        {:ok, %{unit: u}} when u in ["", "count", "ratio"] -> ""
        {:ok, %{unit: u}} -> " " <> u
        _ -> ""
      end

    "#{rule.aggregation} #{rule.metric} = #{fmt(v)}#{unit} (#{rule.op} #{fmt(rule.threshold)}) over #{span(rule.window_s)}"
  end

  defp fmt(v) when is_float(v),
    do: v |> Float.round(3) |> :erlang.float_to_binary([:compact, decimals: 3])

  defp fmt(v), do: to_string(v)

  defp span(s) when rem(s, 3600) == 0, do: "#{div(s, 3600)} h"
  defp span(s) when rem(s, 60) == 0, do: "#{div(s, 60)} min"
  defp span(s), do: "#{s} s"

  # the environments a rule covers
  defp envs(%Rule{env_id: e, project_id: p}) when is_binary(e), do: [%{id: e, project_id: p}]

  defp envs(%Rule{project_id: p}) when is_binary(p),
    do: for(e <- Tenancy.list_environments(p), do: %{id: e.id, project_id: p})

  defp envs(%Rule{org_id: o}) do
    for p <- Tenancy.list_projects(o),
        e <- Tenancy.list_environments(p.id),
        do: %{id: e.id, project_id: p.id}
  end

  # --- event rules --------------------------------------------------------------------------------------------------

  @doc false
  # the telemetry handler of `[:ket, :webhooks, :event]` (`Ket.Webhooks.Dispatch`)
  def handle_event(_event, _measurements, meta, _config) do
    on_event(meta)
  rescue
    e -> Logger.warning("alert event rules failed: #{Exception.message(e)}")
  end

  @doc """
  One internal bus event (`%{type, org_id, project_id, env_id, object}`): fires the event rules of its type in
  scope (one incident per rule and subject, the object's id) and resolves the open incidents its recovery type
  ends (`connector.recovered` ends `connector.failing`, …).
  """
  @spec on_event(map()) :: :ok
  def on_event(%{type: type, org_id: org_id} = ev) when is_binary(org_id) do
    now = DateTime.utc_now()
    subject = subject(ev[:object])

    for rule <- event_rules(org_id, ev, [type]) do
      labels = put_env(%{"subject" => subject}, ev[:env_id])
      key = dedup_key(rule, labels)

      case Repo.one(
             from i in Incident,
               where: i.rule_id == ^rule.id and i.dedup_key == ^key and i.state == :firing
           ) do
        %Incident{} = i -> update!(i, value: (i.value || 1) + 1, last_eval_at: now)
        nil -> open(rule, labels, 1.0, :firing, now)
      end
    end

    for rule <- event_rules(org_id, ev, Metrics.recovering(type)),
        i <- Repo.all(from i in Incident, where: i.rule_id == ^rule.id and i.state == :firing),
        i.labels["subject"] == subject,
        do: resolve(update!(i, last_eval_at: now), rule, now)

    :ok
  end

  def on_event(_ev), do: :ok

  defp put_env(labels, nil), do: labels
  defp put_env(labels, env), do: Map.put(labels, "env", env)

  defp subject(%{} = o), do: to_string(o["id"] || o[:id] || o["name"] || o[:name] || "")
  defp subject(_o), do: ""

  defp event_rules(_org, _ev, []), do: []

  defp event_rules(org_id, ev, types) do
    p = ev[:project_id]
    e = ev[:env_id]

    from(r in Rule,
      where: r.org_id == ^org_id and r.enabled and r.kind == :event and r.metric in ^types
    )
    |> Repo.all()
    |> Enum.filter(fn r ->
      (is_nil(r.project_id) or r.project_id == p) and (is_nil(r.env_id) or r.env_id == e)
    end)
  end

  # event incidents without a recovery type resolve after `window_s` without another event
  defp quiet_events(now) do
    from(i in Incident,
      join: r in Rule,
      on: r.id == i.rule_id,
      where: i.state == :firing and r.kind == :event,
      select: {i, r}
    )
    |> Repo.all()
    |> Enum.filter(fn {i, r} ->
      is_nil(Metrics.recovery(r.metric)) and
        DateTime.diff(now, i.last_eval_at || i.started_at) >= r.window_s
    end)
    |> Enum.each(fn {i, r} -> resolve(i, r, now) end)
  end

  # --- external incidents (crash rules, alert sources) --------------------------------------------------------------

  @doc """
  Records an incident of another source (`crash_rule`, `grafana`, …): `attrs` `source`, `org_id`, `project_id`,
  `env_id`, `dedup_key`, `title`, optional `rule_id`, `integration_id`, `severity`, `summary`, `labels`. An open
  incident with the key counts one more occurrence instead. Its source notifies on its own.
  """
  @spec open_external(map()) :: {:ok, Incident.t()} | {:error, term()}
  def open_external(attrs) do
    now = DateTime.utc_now()

    case Repo.one(
           from i in Incident,
             where:
               i.org_id == ^attrs.org_id and i.dedup_key == ^attrs.dedup_key and
                 i.state == :firing,
             limit: 1
         ) do
      %Incident{} = i ->
        {:ok, update!(i, value: (i.value || 1) + 1, last_eval_at: now)}

      nil ->
        %Incident{
          rule_id: attrs[:rule_id],
          source: attrs.source,
          integration_id: attrs[:integration_id],
          org_id: attrs.org_id,
          project_id: attrs[:project_id],
          env_id: attrs[:env_id],
          dedup_key: attrs.dedup_key,
          state: :firing,
          severity: attrs[:severity] || "error",
          title: String.slice(attrs.title || "", 0, 500),
          summary: attrs[:summary],
          labels: attrs[:labels] || %{},
          value: 1.0,
          transitions: [DateTime.to_unix(now)],
          started_at: now,
          firing_at: now,
          last_eval_at: now
        }
        |> Repo.insert()
        |> annotated(:firing)
    end
  end

  defp annotated({:ok, i} = ok, transition) do
    annotate(i, transition)
    ok
  end

  defp annotated(error, _transition), do: error

  @doc "Resolves the open incidents of `source` with `dedup_key` in org `org_id`; how many."
  @spec resolve_external(String.t(), String.t(), String.t()) :: non_neg_integer()
  def resolve_external(org_id, source, dedup_key),
    do: length(close_external(org_id, source, dedup_key))

  @doc "`resolve_external/3` returning the incidents it resolved (an alert source forwards them, 12 §4.7)."
  @spec close_external(String.t(), String.t(), String.t()) :: [Incident.t()]
  def close_external(org_id, source, dedup_key) do
    from(i in Incident,
      where:
        i.org_id == ^org_id and i.source == ^source and i.dedup_key == ^dedup_key and
          i.state != :resolved
    )
    |> Repo.all()
    |> close()
  end

  @doc """
  Resolves the open incidents of integration `integration_id` for which `done?` is true and returns them: a source
  whose own API says an alert is over, or an alert that never sends its end (12 §10.1, §8).
  """
  @spec settle_external(String.t(), (Incident.t() -> boolean())) :: [Incident.t()]
  def settle_external(integration_id, done?) do
    from(i in Incident,
      where: i.integration_id == ^integration_id and i.state != :resolved
    )
    |> Repo.all()
    |> Enum.filter(done?)
    |> close()
  end

  defp close(incidents) do
    now = DateTime.utc_now()

    for i <- incidents do
      i = update!(i, state: :resolved, resolved_at: now)
      annotate(i, :resolved)
      i
    end
  end

  @doc """
  Notifies an external incident (`transition` `:firing` or `:resolved`) through its scope's default routes: an
  alert source with `forward: true` (12 §4.7). The queued deliveries.
  """
  @spec forward_external(Incident.t(), :firing | :resolved) :: [Delivery.t()]
  def forward_external(%Incident{} = inc, transition) do
    now = DateTime.utc_now()
    s = effective_settings(inc.org_id, inc.project_id, inc.env_id)
    routes = Routing.effective([], s.routes, s.quiet, true)

    ds =
      for r <- routes,
          takes?(r, inc, transition, nil),
          do: queue(inc, r, transition, hold_status(r["quiet_hours"], inc.severity, now))

    if ds != [], do: update!(inc, last_notified_at: now)
    ds
  end

  # --- notifications ------------------------------------------------------------------------------------------------

  defp rule_of(%Incident{rule_id: nil}), do: nil
  defp rule_of(%Incident{rule_id: id}), do: Repo.get(Rule, id)

  defp routes_for(_inc, nil), do: []

  defp routes_for(inc, rule) do
    s = effective_settings(inc.org_id, inc.project_id, inc.env_id)
    Routing.effective(rule.routes, s.routes, s.quiet, true)
  end

  @doc false
  # queues the notifications of `transition` for every route that takes it; muted rules notify nobody
  def notify(inc, rule, transition, now, only \\ nil)

  def notify(_inc, nil, _transition, _now, _only), do: []

  def notify(inc, rule, transition, now, only) do
    if muted?(rule, now) do
      []
    else
      routes = Enum.filter(routes_for(inc, rule), &takes?(&1, inc, transition, only))

      ds =
        for r <- routes,
            do: queue(inc, r, transition, hold_status(r["quiet_hours"], inc.severity, now))

      if routes != [], do: update!(inc, last_notified_at: now)
      ds
    end
  end

  defp muted?(rule, now), do: rule.muted_until && DateTime.compare(rule.muted_until, now) == :gt

  defp takes?(r, inc, transition, only),
    do:
      (is_nil(only) or r["integration"] == only) and Routing.passes?(r, inc.severity) and
        (transition != :resolved or r["notify_resolved"] == true)

  defp hold_status(qh, severity, now) do
    case Routing.held(qh, severity, now) do
      nil -> :pending
      "defer" -> :deferred
      _ -> :suppressed
    end
  end

  defp queue(inc, route, transition, status) do
    d =
      Repo.insert!(%Delivery{
        incident_id: inc.id,
        org_id: inc.org_id,
        integration: route["integration"],
        route: route,
        transition: transition,
        status: status
      })

    if status == :pending, do: {:ok, _} = Oban.insert(Notify.new(%{"delivery_id" => d.id}))
    d
  end

  # firing, unacked incidents re-notify every repeat_interval_s; Alertmanager routes every 2 min
  defp repeats(now) do
    from(i in Incident,
      join: r in Rule,
      on: r.id == i.rule_id,
      where: i.state == :firing and i.source == "ket_rule" and not i.flapping,
      select: {i, r}
    )
    |> Repo.all()
    |> Enum.each(fn {i, r} -> repeat(i, r, now) end)
  end

  defp repeat(i, r, now) do
    last = i.last_notified_at || i.firing_at || i.started_at
    age = DateTime.diff(now, last)

    cond do
      is_nil(i.acked_at) and r.repeat_interval_s > 0 and age >= r.repeat_interval_s ->
        notify(i, r, :repeat, now)

      age >= @am_repeat_s ->
        for route <- routes_for(i, r),
            alertmanager?(i, route["integration"]),
            do: notify(i, r, :repeat, now, route["integration"])

      true ->
        :ok
    end
  end

  defp alertmanager?(i, name) do
    match?(
      {:ok, %{kind: "alertmanager"}},
      Ket.Integrations.get(%{org_id: i.org_id, project_id: i.project_id, env_id: i.env_id}, name)
    )
  end

  # deferred notifications: one summary per (org, integration) once that route's quiet hours are over
  defp summaries(now) do
    from(d in Delivery, where: d.status == :deferred)
    |> Repo.all()
    |> Enum.group_by(&{&1.org_id, &1.integration})
    |> Enum.each(fn {_k, ds} ->
      d0 = hd(ds)

      unless Routing.inside?(d0.route["quiet_hours"] || %{}, now) and d0.route["quiet_hours"] do
        ids = Enum.map(ds, & &1.id)
        incidents = ds |> Enum.map(& &1.incident_id) |> Enum.uniq()
        Repo.update_all(from(d in Delivery, where: d.id in ^ids), set: [status: :summarized])

        s =
          Repo.insert!(%Delivery{
            incident_id: List.last(incidents),
            org_id: d0.org_id,
            integration: d0.integration,
            route: Map.delete(d0.route, "quiet_hours"),
            transition: :summary,
            status: :pending
          })

        {:ok, _} = Oban.insert(Notify.new(%{"delivery_id" => s.id, "incidents" => incidents}))
      end
    end)
  end

  @doc false
  # the channel message of delivery `d` (the Notify job)
  def message(%Delivery{transition: :summary} = d, incident_ids) do
    incidents = Repo.all(from i in Incident, where: i.id in ^incident_ids, order_by: i.started_at)

    lines =
      Enum.map_join(incidents, "\n", fn i -> "#{i.state} · #{i.severity} · #{i.title}" end)

    %{
      title:
        "Quiet hours summary: #{length(incidents)} alert#{if length(incidents) == 1, do: "", else: "s"}",
      text: lines,
      severity:
        incidents |> Enum.map(& &1.severity) |> Enum.max_by(&Rule.rank/1, fn -> "info" end),
      url: nil,
      dedup_key: "ket-summary-" <> d.id,
      action: :trigger,
      delivery_id: d.id,
      data: %{
        "type" => "alert.summary",
        "incidents" => Enum.map(incidents, &incident_data/1)
      }
    }
  end

  def message(%Delivery{} = d, _ids) do
    inc = Repo.get!(Incident, d.incident_id)
    rule = rule_of(inc)
    resolved? = d.transition == :resolved
    status = if resolved?, do: "resolved", else: "firing"

    prefix =
      %{resolved: "Resolved: ", test: "Test: ", repeat: "Still firing: "}[d.transition] || ""

    %{
      title: prefix <> inc.title,
      text: inc.summary || "",
      severity: inc.severity,
      url: link(inc),
      dedup_key: inc.dedup_key,
      action: if(resolved?, do: :resolve, else: :trigger),
      notify_resolved: true,
      labels: message_labels(inc, rule),
      started_at: inc.firing_at || inc.started_at,
      delivery_id: d.id,
      data: %{
        "type" => "alert." <> status,
        "status" => status,
        "transition" => to_string(d.transition),
        "incident" => incident_data(inc),
        "rule" => rule_data(rule),
        "labels" => inc.labels || %{}
      }
    }
  end

  defp message_labels(inc, rule) do
    Map.merge(inc.labels || %{}, %{
      "alertname" => (rule && rule.name) || inc.title,
      "ket_rule" => inc.rule_id || "",
      "ket_incident" => inc.id,
      "severity" => inc.severity
    })
    |> Map.merge(scope_labels(inc))
  end

  defp rule_data(nil), do: nil
  defp rule_data(rule), do: %{"id" => rule.id, "name" => rule.name, "metric" => rule.metric}

  defp scope_labels(inc) do
    %{"org" => inc.org_id, "project" => inc.project_id, "env" => inc.env_id}
    |> Map.reject(fn {_k, v} -> is_nil(v) end)
  end

  defp incident_data(i),
    do: %{
      "id" => i.id,
      "state" => to_string(i.state),
      "severity" => i.severity,
      "title" => i.title,
      "summary" => i.summary,
      "value" => i.value,
      "source" => i.source,
      "started_at" => i.started_at,
      "resolved_at" => i.resolved_at
    }

  # the incident on the dashboard (`KET_PUBLIC_URL`), nil without one
  defp link(inc) do
    case Keyword.get(Application.get_env(:ket, :boot, []), :public_url) do
      base when is_binary(base) -> String.trim_trailing(base, "/") <> path(inc)
      _ -> nil
    end
  end

  defp path(%Incident{env_id: e} = inc) when is_binary(e) do
    with %{} = env <- Tenancy.get_environment(e),
         %{} = p <- Tenancy.get_project(env.project_id),
         %{} = org <- Tenancy.get_org(p.org_id) do
      "/#{org.slug}/#{p.slug}/#{env.slug}/alerts?tab=incidents&incident=#{inc.id}"
    else
      _ -> "/admin/alerts"
    end
  end

  defp path(inc), do: "/admin/alerts?incident=#{inc.id}"

  @doc false
  # the Notify job's outcome on its delivery row
  def delivered(%Delivery{} = d, :ok) do
    now = DateTime.utc_now()

    d
    |> Ecto.Changeset.change(status: :sent, sent_at: now, error: nil, attempts: d.attempts + 1)
    |> Repo.update!()
  end

  def delivered(%Delivery{} = d, {:error, msg}) do
    d
    |> Ecto.Changeset.change(
      status: :failed,
      error: String.slice(msg, 0, 500),
      attempts: d.attempts + 1
    )
    |> Repo.update!()
  end

  # --- defaults -----------------------------------------------------------------------------------------------------

  @defaults [
    %{
      "name" => "WAL filling",
      "metric" => "ingest.wal_fill",
      "aggregation" => "avg",
      "op" => ">",
      "threshold" => 0.6,
      "for_s" => 300,
      "group_by" => ["node"],
      "severity" => "critical"
    },
    %{
      "name" => "Analytics inserts failing",
      "metric" => "analytics.errors",
      "aggregation" => "sum",
      "op" => ">",
      "threshold" => 0,
      "group_by" => ["node"],
      "severity" => "error"
    },
    %{
      "name" => "Job backlog",
      "metric" => "jobs.oldest_age",
      "op" => ">",
      "threshold" => 60,
      "for_s" => 300,
      "group_by" => ["queue"],
      "severity" => "warning"
    },
    %{
      "name" => "Script runtime restarts",
      "metric" => "scripts.restarts",
      "aggregation" => "sum",
      "op" => ">",
      "threshold" => 3,
      "window_s" => 900,
      "group_by" => ["node"],
      "severity" => "warning"
    },
    %{
      "name" => "Disk low",
      "metric" => "disk.free_ratio",
      "aggregation" => "min",
      "op" => "<",
      "threshold" => 0.15,
      "group_by" => ["node", "volume"],
      "severity" => "critical"
    },
    %{
      "name" => "Node not ready",
      "metric" => "health.unready",
      "aggregation" => "max",
      "op" => ">",
      "threshold" => 0,
      "for_s" => 120,
      "group_by" => ["node"],
      "severity" => "error"
    },
    %{
      "name" => "Script error rate",
      "metric" => "script.error_rate",
      "op" => ">",
      "threshold" => 10,
      "severity" => "warning"
    },
    %{
      "name" => "AI error rate",
      "metric" => "ai.error_rate",
      "op" => ">",
      "threshold" => 5,
      "severity" => "warning"
    },
    %{
      "name" => "Integration failing",
      "metric" => "integration.failing",
      "op" => ">",
      "threshold" => 0,
      "group_by" => ["name"],
      "severity" => "warning"
    },
    %{
      "name" => "Backup stale",
      "metric" => "backup.age",
      "op" => ">",
      "threshold" => 26,
      "group_by" => ["plan"],
      "severity" => "error"
    }
    # the shipped "Railway deploy failed" rule is the railway.deploy threshold of @railway_defaults (27 §8.3)
  ]

  # 26 §14: the KRM rules, seeded disabled (orgs seeded before #556 get them once, marked in the org settings)
  @krm_defaults [
    %{
      "name" => "Monitor offline",
      "metric" => "krm.offline",
      "op" => ">",
      "threshold" => 0,
      "for_s" => 120,
      "resolve_after" => 1,
      "group_by" => ["monitor"],
      "severity" => "error"
    },
    %{
      "name" => "Node disk almost full",
      "metric" => "krm.metric",
      "filters" => %{"metric" => "system.filesystem.utilization"},
      "aggregation" => "max",
      "op" => ">",
      "threshold" => 0.9,
      "for_s" => 600,
      "group_by" => ["monitor", "mountpoint"],
      "severity" => "critical"
    },
    %{
      "name" => "Node memory almost exhausted",
      "metric" => "krm.metric",
      "filters" => %{"metric" => "system.memory.utilization"},
      "aggregation" => "min",
      "op" => ">",
      "threshold" => 0.95,
      "for_s" => 300,
      "group_by" => ["monitor"],
      "severity" => "critical"
    },
    %{
      "name" => "Node CPU steal",
      "metric" => "krm.metric",
      "filters" => %{"metric" => "system.cpu.utilization", "state" => "steal"},
      "aggregation" => "avg",
      "op" => ">",
      "threshold" => 0.2,
      "window_s" => 600,
      "group_by" => ["monitor"],
      "severity" => "warning"
    },
    %{
      "name" => "TLS certificate expiring",
      "metric" => "krm.metric",
      "filters" => %{"metric" => "krm.check.tls.days_left"},
      "aggregation" => "min",
      "op" => "<",
      "threshold" => 14,
      "window_s" => 3600,
      "no_data" => "keep",
      "group_by" => ["monitor", "check"],
      "severity" => "warning"
    },
    %{
      "name" => "Monitor buffer dropping",
      "metric" => "krm.buffer",
      "op" => ">",
      "threshold" => 0,
      "group_by" => ["monitor"],
      "severity" => "warning"
    }
  ]

  # 26 §4.4 (#547): every process watch with alert_if_absent, seeded disabled the same way (its own marker)
  @watch_defaults [
    %{
      "name" => "Watched process down",
      "metric" => "krm.metric",
      "filters" => %{"metric" => "krm.watch.up", "alert_if_absent" => "true"},
      "aggregation" => "max",
      "op" => "<",
      "threshold" => 1,
      "for_s" => 120,
      # a watch removed from the config is not a process that is down
      "no_data" => "keep",
      "group_by" => ["monitor", "watch"],
      "severity" => "error"
    }
  ]

  # 27 §8.3 (#565): the Railway rules, seeded disabled the same way (their own marker)
  @railway_defaults [
    %{
      "name" => "Railway replica not clustered",
      "metric" => "railway.cluster",
      "op" => ">",
      "threshold" => 0,
      "for_s" => 120,
      "group_by" => ["replica"],
      "severity" => "error"
    },
    %{
      "name" => "Railway deploy failed",
      "metric" => "railway.deploy",
      "op" => ">",
      "threshold" => 0,
      "group_by" => ["service"],
      "severity" => "error"
    },
    %{
      "name" => "Railway volume almost full",
      "metric" => "krm.metric",
      "filters" => %{"metric" => "railway.volume.utilization"},
      "aggregation" => "max",
      "op" => ">",
      "threshold" => 0.85,
      "window_s" => 900,
      "no_data" => "keep",
      "group_by" => ["monitor", "railway.volume"],
      "severity" => "warning"
    },
    %{
      "name" => "Railway memory near the limit",
      "metric" => "krm.metric",
      "filters" => %{"metric" => "railway.memory.utilization"},
      "aggregation" => "avg",
      "op" => ">",
      "threshold" => 0.9,
      "for_s" => 600,
      "no_data" => "keep",
      "group_by" => ["monitor"],
      "severity" => "warning"
    },
    %{
      "name" => "Railway API budget throttled",
      "metric" => "railway.budget",
      "op" => ">",
      "threshold" => 0,
      "for_s" => 900,
      "group_by" => ["name"],
      "severity" => "warning"
    }
  ]

  # 28 §15.4 (#581): the Cloudflare delivery rule, seeded disabled the same way (its own marker)
  @cloudflare_delivery_defaults [
    %{
      "name" => "Cloudflare delivery silent or failing",
      "metric" => "cloudflare.delivery",
      "op" => ">",
      "threshold" => 0,
      "group_by" => ["name"],
      "severity" => "warning"
    }
  ]

  # 28 §15.4 (#585): the Cloudflare rules, seeded disabled the same way (their own marker)
  @cloudflare_defaults [
    %{
      "name" => "Cloudflare Worker errors",
      "metric" => "cloudflare.error_ratio",
      "op" => ">",
      "threshold" => 0.02,
      "window_s" => 900,
      "for_s" => 600,
      "no_data" => "keep",
      "group_by" => ["script"],
      "severity" => "error"
    },
    %{
      "name" => "Cloudflare Worker exceptions",
      "metric" => "cloudflare.exceptions",
      "op" => ">",
      "threshold" => 10,
      # Logpush batches arrive minutes after their events
      "window_s" => 900,
      "group_by" => ["script"],
      "severity" => "error"
    }
  ]

  # 28 §19 idea 9 (#587), its own marker too
  @cloudflare_cron_defaults [
    %{
      "name" => "Cloudflare cron run missed",
      "metric" => "cloudflare.cron",
      "op" => ">",
      "threshold" => 0,
      "group_by" => ["script", "cron"],
      "severity" => "warning"
    }
  ]

  @krm_marker "alerts_krm_seeded"
  @watch_marker "alerts_krm_watch_seeded"
  @railway_marker "alerts_railway_seeded"
  @cloudflare_delivery_marker "alerts_cloudflare_delivery_seeded"
  @cloudflare_marker "alerts_cloudflare_seeded"
  @cloudflare_cron_marker "alerts_cloudflare_cron_seeded"

  # rule sets added after an org may have been seeded: {settings marker, rules}, all disabled
  @extra_defaults [
    {@krm_marker, @krm_defaults},
    {@watch_marker, @watch_defaults},
    {@railway_marker, @railway_defaults},
    {@cloudflare_delivery_marker, @cloudflare_delivery_defaults},
    {@cloudflare_marker, @cloudflare_defaults},
    {@cloudflare_cron_marker, @cloudflare_cron_defaults}
  ]

  @doc "The default rules seeded per org (12 §4.2; the KRM, Railway and Cloudflare ones of 26 §14, 27 §8.3, 28 §15.4 disabled)."
  def defaults,
    do:
      @defaults ++
        for({_marker, rules} <- @extra_defaults, r <- rules, do: Map.put(r, "enabled", false))

  @doc "Seeds the default rules of org `org_id` once (an org-level settings row marks it seeded)."
  @spec seed(String.t()) :: :ok
  def seed(org_id) do
    target = %{org_id: org_id, project_id: nil, env_id: nil}

    Repo.transact_write(fn ->
      case Repo.one(settings_query(target)) do
        nil ->
          Repo.insert!(%Settings{org_id: org_id, default_routes: [], quiet_hours: nil})
          Enum.each(defaults(), &seed_rule(org_id, &1))
          mark_seeded(org_id, Enum.map(@extra_defaults, &elem(&1, 0)))
          {:ok, :seeded}

        _ ->
          {:ok, :exists}
      end
    end)

    :ok
  end

  defp seed_rule(org_id, attrs) do
    {:ok, cs} = validated(%Rule{org_id: org_id, created_by: "ket", seeded: true}, attrs)
    Repo.insert!(cs)
  end

  defp seed_all do
    seeded =
      MapSet.new(Repo.all(from s in Settings, where: is_nil(s.project_id), select: s.org_id))

    for org <- Tenancy.list_orgs() do
      if MapSet.member?(seeded, org.id), do: seed_extras(org), else: seed(org.id)
    end
  end

  # rule sets added after an org was seeded, once each
  defp seed_extras(org) do
    settings = org.settings || %{}
    for {marker, _} <- @extra_defaults, settings[marker] != true, do: seed_extra(org.id, marker)
    :ok
  end

  @doc "Seeds the disabled KRM rules (26 §14) of an org seeded before they existed, once."
  @spec seed_krm(String.t()) :: :ok
  def seed_krm(org_id), do: seed_extra(org_id, @krm_marker)

  @doc "Seeds the disabled Railway rules (27 §8.3) of an org seeded before they existed, once."
  @spec seed_railway(String.t()) :: :ok
  def seed_railway(org_id), do: seed_extra(org_id, @railway_marker)

  @doc "Seeds the disabled Cloudflare rules (28 §15.4) of an org seeded before they existed, once."
  @spec seed_cloudflare(String.t()) :: :ok
  def seed_cloudflare(org_id), do: seed_extra(org_id, @cloudflare_marker)

  defp seed_extra(org_id, marker) do
    {_, rules} = List.keyfind(@extra_defaults, marker, 0)

    Repo.transact_write(fn ->
      Enum.each(rules, &seed_rule(org_id, Map.put(&1, "enabled", false)))
      mark_seeded(org_id, [marker])
      {:ok, :seeded}
    end)

    :ok
  end

  defp mark_seeded(org_id, markers) do
    case Tenancy.get_org(org_id) do
      nil ->
        :ok

      org ->
        settings = Enum.reduce(markers, org.settings || %{}, &Map.put(&2, &1, true))
        {:ok, _} = Tenancy.update_org(org, %{settings: settings})
    end
  end

  # --- helpers ------------------------------------------------------------------------------------------------------

  # the timestamps are utc_datetime_usec: a second-precision `now` (tests, callers) gains the precision
  defp usec(%DateTime{microsecond: {us, _}} = d), do: %{d | microsecond: {us, 6}}

  defp update!(%Incident{} = i, changes),
    do: i |> Ecto.Changeset.change(changes) |> Repo.update!()

  defp id_of(id, prefix), do: Ket.ID.decode(id, prefix)

  defp short(%{message: m}) when is_binary(m), do: String.slice(m, 0, 200)
  defp short(e), do: e |> inspect() |> String.slice(0, 200)

  defp stringify(m) when is_map(m), do: Map.new(m, fn {k, v} -> {to_string(k), v} end)
end
