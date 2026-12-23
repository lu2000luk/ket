defmodule Ket.AlertRules.Metrics do
  @moduledoc """
  The metric catalog of ops alert rules (12 §4.2) and the reads behind it. `catalog/0` lists every metric with its
  source, scope (`env`: per environment; `instance`: the node, Oban and app-DB metrics of the install, org rules
  only; `any`: integrations of the rule's scope), unit, aggregations, filters and group-by keys. `values/4`
  computes one rule's value per group at `now`: `{:ok, [{labels, value}]}` (labels are string maps; `env` is set
  when the rule covers several environments).

  Sources:

    * analytics (`script_invocations`, `ai_requests`, `ingest_warnings`) through `Ket.Analytics`: one statement per
      rule, written in the ClickHouse forms the DuckDB and Doris rewrites turn into their own (`statement/4` is
      what the goldens record), so all three backends evaluate the same rule;
    * node metrics: the snapshots every node publishes (`Ket.AlertRules.NodeMetrics`, last 24 h per node);
      gauges aggregate `avg | max | min | last` over the window, counters (`counter: true`) their increase (`sum`)
      or per-second `rate`;
    * the app DB: Oban (`jobs.backlog`, `jobs.oldest_age`), its size (`appdb.size`) and integration health
      (`integration.failing`);
    * KRM (`Ket.AlertRules.Krm`, 26 §14): `krm.metric` over any KRM series through `Ket.Krm.Read`, and the
      monitor state metrics `krm.offline`, `krm.check`, `krm.buffer`, `krm.config` (#556);
    * Railway (`Ket.AlertRules.Railway`, 27 §8.3, #565): `railway.deploy`, `railway.cluster`, `railway.budget`
      and `railway.cost`;
    * imported numbers (`Ket.AlertRules.Imported`, 12 §8, #242): `import.cap.failed_ratio` and `import.value`;
    * `cloudflare.delivery` (`Ket.AlertRules.CloudflareDelivery`, 28 §9, #581);
    * Cloudflare (`Ket.AlertRules.Cloudflare`, 28 §15.4, #585): `cloudflare.exceptions`, `cloudflare.security` and
      `cloudflare.error_ratio`;
    * event metrics (`kind: event`): types of the internal event bus (`Ket.Webhooks` events), handled by
      `Ket.AlertRules.on_event/3`, never evaluated here.

  Added (#241, 12 §7.2): `connector_query`, a PromQL instant query (filter `query`, up to 4000 bytes) on a
  `prometheus` connector (filter `connector`) in each environment the rule covers, evaluated at `now`: one value per
  returned series, labelled with the series' labels (`env` too when the rule covers several environments); NaN
  samples are no data. An environment where the connector is missing or failing is skipped while another answers;
  when none answers, the evaluation fails like an analytics error. Create and update check that a project rule's
  connector exists and is `prometheus` or `loki` (a LogQL metric query); a reply without series (a Loki log query)
  is an error, never rows.

  As built (#232): `connector_query` (needs a Prometheus data source, #238), `otel.rejected` (#235),
  `analytics.size` and `ingest.rejected` (no node counter yet) are not in the catalog; each
  arrives with the row that adds its source. `backup.age` (threshold, per plan) and the `backup.failed` /
  `backup.verify_failed` events arrived with #252 (13 §7.5).

  Added (owner feedback 2026-12-05): `event.custom`, a threshold over the env's own events (the ones apps, servers
  and scripts send): filter `event` (the name, `*` globs) is required, `prop.<key>` filters match a property value
  and `property` names the numeric property of `sum | avg | min | max | p95`; `count`, `unique_users` (distinct
  `user_id`) and `absence` (the count, compared `< 1` by default: fires when no matching event arrived in the
  window) need none. Counts, sums, unique users and absence read a window without events as 0.

  Added (#573, 27 §8.3, §16): the event `railway.deploy_failed` (a tracked service's deploy FAILED or CRASHED),
  resolved by `railway.deploy_succeeded`; `railway.cost` filtered or grouped by `connection` / `project` reads the
  usage stream's last month-end estimate kept in the install's cursor (`Ket.AlertRules.Railway`).
  """
  import Ecto.Query, only: [from: 2]

  alias Ket.AlertRules.{
    Cloudflare,
    CloudflareDelivery,
    Imported,
    Krm,
    NodeMetrics,
    Railway,
    Rule
  }

  alias Ket.Backups.Lifecycle
  alias Ket.Error
  alias Ket.Integrations.Imports
  alias Ket.Integrations.Kinds
  alias Ket.Query.Prop
  alias Ket.Repo

  @error_statuses "('error', 'timeout', 'killed', 'effect_rejected')"
  # the sources that have their own module
  @modules %{"krm" => Krm, "railway" => Railway, "cloudflare" => Cloudflare}
  @quantiles %{"p50" => "0.5", "p95" => "0.95", "p99" => "0.99"}
  @dist ~w(p50 p95 p99 avg max min)
  @gauge ~w(avg max min last)

  @event_aggs ~w(count sum avg min max p95 unique_users absence)
  @event_numeric ~w(sum avg min max p95)
  @event_zero ~w(count sum unique_users absence)
  @script_filters ~w(script hook hook_class runtime)
  @ai_filters ~w(provider model alias key)

  @analytics [
    %{
      key: "script.duration",
      title: "Script duration",
      table: "script_invocations",
      unit: "ms",
      aggregations: @dist,
      default: "p95",
      filters: @script_filters,
      group_by: @script_filters,
      description: "Wall time of script invocations"
    },
    %{
      key: "script.timeouts",
      title: "Script timeouts",
      table: "script_invocations",
      unit: "count",
      aggregations: ["count"],
      default: "count",
      filters: @script_filters,
      group_by: @script_filters,
      zero: true,
      description: "Invocations that hit their deadline"
    },
    %{
      key: "script.errors",
      title: "Script errors",
      table: "script_invocations",
      unit: "count",
      aggregations: ["count"],
      default: "count",
      filters: @script_filters,
      group_by: @script_filters,
      zero: true,
      description: "Failed invocations (error, timeout, killed, effect rejected)"
    },
    %{
      key: "script.error_rate",
      title: "Script error rate",
      table: "script_invocations",
      unit: "%",
      aggregations: ["ratio"],
      default: "ratio",
      filters: @script_filters,
      group_by: @script_filters,
      description: "Share of failed invocations"
    },
    %{
      key: "script.circuit_open",
      title: "Script circuit open",
      table: "script_invocations",
      unit: "count",
      aggregations: ["count"],
      default: "count",
      filters: @script_filters,
      group_by: @script_filters,
      zero: true,
      description: "Calls skipped by an open circuit breaker"
    },
    %{
      key: "ai.error_rate",
      title: "AI error rate",
      table: "ai_requests",
      unit: "%",
      aggregations: ["ratio"],
      default: "ratio",
      filters: @ai_filters,
      group_by: @ai_filters,
      description: "Share of AI proxy requests that did not succeed"
    },
    %{
      key: "ai.latency",
      title: "AI latency",
      table: "ai_requests",
      unit: "ms",
      aggregations: @dist,
      default: "p95",
      filters: ["measure" | @ai_filters],
      group_by: @ai_filters,
      description: "Total latency, or time to first token with filter measure: ttft"
    },
    %{
      key: "ai.spend",
      title: "AI spend",
      table: "ai_requests",
      unit: "USD",
      aggregations: ["sum"],
      default: "sum",
      filters: @ai_filters,
      group_by: @ai_filters,
      zero: true,
      description: "Cost of AI proxy requests"
    },
    %{
      key: "event.custom",
      title: "Custom event",
      table: "events",
      unit: "count",
      aggregations: @event_aggs,
      default: "count",
      filters: ["event", "property"],
      group_by: ["event"],
      zero: true,
      description:
        "Events your apps, servers or scripts send: count, a numeric property (sum, avg, min, max, p95), " <>
          "unique users, or absence (no matching event in the window)"
    },
    %{
      key: "ingest.warnings",
      title: "Ingestion warnings",
      table: "ingest_warnings",
      unit: "count",
      aggregations: ["sum"],
      default: "sum",
      filters: ["code", "event"],
      group_by: ["code", "event"],
      zero: true,
      description: "Ingestion warnings by kind"
    }
  ]

  @node [
    %{
      key: "ingest.wal_fill",
      title: "WAL fill",
      unit: "ratio",
      description: "Ingest WAL backlog over its byte budget (0..1)"
    },
    %{
      key: "ingest.flush_lag",
      title: "Ingest flush lag",
      unit: "s",
      description: "Age of the oldest batch waiting for the analytics insert"
    },
    %{
      key: "disk.free_ratio",
      title: "Disk free",
      unit: "ratio",
      group_by: ["node", "volume"],
      filters: ["volume"],
      description: "Free share of the data and WAL volumes (0..1)"
    },
    %{
      key: "health.unready",
      title: "Unready checks",
      unit: "count",
      description: "Readiness checks failing on the node"
    },
    %{
      key: "analytics.errors",
      title: "Analytics insert errors",
      unit: "count",
      counter: true,
      description: "Failed analytics inserts of the active backend"
    },
    %{
      key: "scripts.restarts",
      title: "Script runtime restarts",
      unit: "count",
      counter: true,
      description: "workerd processes that went down"
    },
    %{
      key: "vm.memory",
      title: "Node memory",
      unit: "bytes",
      description: "Memory used by the node's VM"
    }
  ]

  @app [
    %{
      key: "jobs.backlog",
      title: "Job backlog",
      unit: "count",
      source: "oban",
      scope: "instance",
      filters: ["queue"],
      group_by: ["queue"],
      aggregations: ["count"],
      default: "count",
      zero: true,
      description: "Available jobs waiting in a queue"
    },
    %{
      key: "jobs.oldest_age",
      title: "Oldest job age",
      unit: "s",
      source: "oban",
      scope: "instance",
      filters: ["queue"],
      group_by: ["queue"],
      aggregations: ["max"],
      default: "max",
      zero: true,
      description: "Seconds the oldest available job has waited"
    },
    %{
      key: "appdb.size",
      title: "App database size",
      unit: "bytes",
      source: "appdb",
      scope: "instance",
      filters: [],
      group_by: [],
      aggregations: ["last"],
      default: "last",
      description: "Size of the app database"
    },
    %{
      key: "integration.failing",
      title: "Failing integrations",
      unit: "count",
      source: "integrations",
      scope: "any",
      filters: ["kind", "name"],
      group_by: ["kind", "name"],
      aggregations: ["count"],
      default: "count",
      zero: true,
      description: "Integrations whose health check keeps failing"
    },
    %{
      key: "backup.age",
      title: "Backup age",
      unit: "h",
      source: "backups",
      scope: "any",
      filters: ["plan"],
      group_by: ["plan"],
      aggregations: ["max"],
      default: "max",
      description: "Hours since the newest successful backup of each enabled scheduled plan"
    },
    %{
      key: "connector_query",
      title: "Prometheus query",
      unit: "",
      source: "connector",
      scope: "env",
      filters: ["connector", "query"],
      group_by: [],
      aggregations: ["last"],
      default: "last",
      description: "A PromQL instant query on a prometheus connector: one value per series"
    },
    %{
      key: "ad_spend.freshness_hours",
      title: "Ad spend freshness",
      unit: "h",
      source: "ad_spend",
      scope: "any",
      filters: ["source", "platform"],
      group_by: ["source", "platform"],
      aggregations: ["max"],
      default: "max",
      description: "Hours since each enabled ad spend source last wrote spend"
    },
    %{
      key: "import.lag",
      title: "Analytics import lag",
      unit: "s",
      source: "imports",
      scope: "any",
      filters: ["kind", "name"],
      group_by: ["kind", "name"],
      aggregations: ["max"],
      default: "max",
      description:
        "Seconds since the last complete poll of each enabled Umami, Matomo or Plausible import"
    }
  ]

  # event metrics: the bus type, its recovery type (resolves the incident) or nil (resolves after a quiet window)
  @events [
    {"script.canary_rolled_back", nil, "Canary rolled back"},
    {"script.quarantined", nil, "Script quarantined"},
    {"export.failed", "export.succeeded", "Export failed"},
    {"connector.failing", "connector.recovered", "Connector failing"},
    {"git_remote.failing", "git_remote.recovered", "Git remote failing"},
    {"git_source.failing", "git_source.recovered", "Forge git source failing"},
    {"git_source.write_failed", nil, "Forge write failed"},
    {"git_source.migration_failed", nil, "Git repository move failed"},
    {"integration.failing", "integration.recovered", "Integration failing (event)"},
    {"dsr.failed", "dsr.completed", "Data request failed"},
    {"dsr.overdue", "dsr.completed", "Data request overdue"},
    {"dsr.form_flood", nil, "Data request form flooded"},
    {"flag.rollout_halted", nil, "Rollout halted"},
    {"flag.scheduled_change_failed", nil, "Scheduled flag change failed"},
    {"experiment.guardrail_breached", nil, "Experiment guardrail breached"},
    {"policy.halted", nil, "Policy halted"},
    {"ai.budget.threshold", nil, "AI budget threshold"},
    {"ad_spend.sync_failed", nil, "Ad spend sync failed"},
    {"backup.failed", "backup.succeeded", "Backup failed"},
    {"backup.verify_failed", "backup.succeeded", "Backup verification failed"},
    {"crm_sync.failing", "crm_sync.recovered", "CRM sync failing"},
    {"railway.deploy_failed", "railway.deploy_succeeded", "Railway deploy failed (event)"}
  ]

  @doc "Every metric of the catalog (threshold metrics first, then event metrics)."
  @spec catalog() :: [map()]
  def catalog do
    analytics =
      for m <- @analytics,
          do:
            m
            |> Map.drop([:table, :zero])
            |> Map.merge(%{kind: "threshold", source: "analytics", scope: "env"})

    node =
      for m <- @node do
        aggs = if m[:counter], do: ["sum", "rate"], else: @gauge

        m
        |> Map.drop([:counter])
        |> Map.merge(%{
          kind: "threshold",
          source: "node",
          scope: "instance",
          aggregations: aggs,
          default: hd(aggs),
          filters: m[:filters] || ["node"],
          group_by: m[:group_by] || ["node"]
        })
      end

    app = for m <- @app, do: m |> Map.drop([:zero]) |> Map.put(:kind, "threshold")

    events =
      for {type, recovery, title} <- @events,
          do: %{
            key: type,
            title: title,
            kind: "event",
            source: "events",
            scope: "any",
            unit: "count",
            aggregations: [],
            default: nil,
            filters: [],
            group_by: [],
            recovery: recovery,
            description:
              if(recovery,
                do: "Fires on each #{type} event, resolves on #{recovery}",
                else: "Fires on each #{type} event, resolves after a quiet window"
              )
          }

    analytics ++
      node ++
      app ++
      Krm.catalog() ++
      Railway.catalog() ++
      Cloudflare.catalog() ++ CloudflareDelivery.catalog() ++ Imported.catalog() ++ events
  end

  @doc "The catalog entry of `key`."
  @spec fetch(String.t()) :: {:ok, map()} | :error
  def fetch(key),
    do: Enum.find(catalog(), &(&1.key == key)) |> then(&if(&1, do: {:ok, &1}, else: :error))

  @doc "The recovery event type that resolves incidents of event metric `type`, or nil."
  @spec recovery(String.t()) :: String.t() | nil
  def recovery(type) do
    Enum.find_value(@events, fn {t, r, _} -> if t == type, do: r end)
  end

  @doc "Event metric types whose recovery type is `type`."
  @spec recovering(String.t()) :: [String.t()]
  def recovering(type), do: for({t, ^type, _} <- @events, do: t)

  @doc "Every event metric type."
  @spec event_types() :: [String.t()]
  def event_types, do: for({t, _, _} <- @events, do: t)

  @doc """
  The metric-dependent checks of a rule (`level` = `Rule.level/1`): a known metric of the rule's `kind`, an
  allowed aggregation (the metric's default when nil), `op` and `threshold` for a threshold rule, filters and
  group-by keys the metric knows, instance metrics on org rules only. `{:ok, aggregation}` or `{:error, message}`.
  """
  @spec validate(map(), atom()) :: {:ok, String.t() | nil} | {:error, String.t()}
  def validate(rule, level) do
    with {:ok, m} <- metric(rule.metric),
         :ok <- kind(m, rule.kind),
         :ok <- level(m, level),
         {:ok, agg} <- aggregation(m, rule.aggregation),
         :ok <- comparison(m, absence_default(rule, agg)),
         :ok <- keys(plain_filters(m, rule.filters || %{}), m.filters, "filters"),
         :ok <- filter_values(m.key, rule.filters || %{}),
         :ok <- Imported.validate(m, rule.filters || %{}),
         :ok <- event_filters(m, agg, rule.filters || %{}),
         :ok <- any_label(m, rule),
         :ok <- keys(if(m[:any_label], do: [], else: rule.group_by || []), m.group_by, "group_by"),
         do: {:ok, agg}
  end

  @doc """
  The op and threshold an `event.custom` absence rule gets when it names none (`< 1`: no matching event in the
  window); other rules as they are.
  """
  @spec absence_default(map(), String.t() | nil) :: map()
  def absence_default(%{metric: "event.custom"} = rule, "absence"),
    do: %{rule | op: rule.op || "<", threshold: rule.threshold || 1.0}

  def absence_default(rule, _agg), do: rule

  # `prop.<key>` filters of the custom event metric are checked by `event_filters/3`
  defp plain_filters(%{key: "event.custom"}, filters),
    do: Map.reject(filters, fn {k, _} -> String.starts_with?(to_string(k), "prop.") end)

  # KRM metrics take any label as a filter or group key (`Ket.AlertRules.Krm.validate/2`)
  defp plain_filters(%{any_label: true}, _filters), do: %{}
  defp plain_filters(_m, filters), do: filters

  defp any_label(%{any_label: true} = m, rule), do: Krm.validate(m, rule)
  defp any_label(_m, _rule), do: :ok

  defp event_filters(%{key: "event.custom"}, agg, filters) do
    props = for {"prop." <> k, _} <- filters, do: k

    cond do
      not is_binary(filters["event"]) ->
        {:error,
         "event.custom needs filter event (the event name; * matches any run of characters)"}

      agg in @event_numeric and not is_binary(filters["property"]) ->
        {:error, "#{agg} needs filter property (the numeric property to aggregate)"}

      Enum.any?([filters["property"] | props], &(is_binary(&1) and not prop_ok?(&1))) ->
        {:error, "invalid property name"}

      true ->
        :ok
    end
  end

  defp event_filters(%{key: "connector_query"}, _agg, filters) do
    if is_binary(filters["connector"]) and is_binary(filters["query"]),
      do: :ok,
      else:
        {:error,
         "connector_query needs filters connector (a prometheus or loki connector) and query (PromQL or a LogQL metric query)"}
  end

  defp event_filters(_m, _agg, _filters), do: :ok

  defp prop_ok?(name), do: match?({:ok, _}, Prop.resolve("event", name))

  defp metric(key) do
    case fetch(key) do
      {:ok, m} -> {:ok, m}
      :error -> {:error, "unknown metric #{inspect(key)}; alert_rules.metrics lists them"}
    end
  end

  defp kind(%{kind: k}, kind) do
    if k == to_string(kind),
      do: :ok,
      else: {:error, "#{k} metrics need kind #{k}"}
  end

  defp level(%{scope: "instance", key: k}, level) when level != :org,
    do: {:error, "#{k} is an instance metric: use it in an org (instance) rule"}

  defp level(_m, _level), do: :ok

  defp aggregation(%{kind: "event"}, _agg), do: {:ok, nil}
  defp aggregation(m, nil), do: {:ok, m.default}

  defp aggregation(m, agg) do
    if agg in m.aggregations,
      do: {:ok, agg},
      else: {:error, "#{m.key} aggregates with #{Enum.join(m.aggregations, ", ")}"}
  end

  defp comparison(%{kind: "event"}, _rule), do: :ok

  defp comparison(_m, rule) do
    if rule.op in Rule.ops() and is_number(rule.threshold),
      do: :ok,
      else: {:error, "a threshold rule needs op (#{Enum.join(Rule.ops(), " ")}) and threshold"}
  end

  defp keys(map, allowed, field) when is_map(map), do: keys(Map.keys(map), allowed, field)

  defp keys(list, allowed, field) when is_list(list) do
    case Enum.reject(list, &(to_string(&1) in allowed)) do
      [] when length(list) <= 5 ->
        :ok

      [] ->
        {:error, "#{field}: at most 5"}

      bad ->
        {:error,
         "#{field}: #{Enum.join(bad, ", ")} not allowed here (#{Enum.join(allowed, ", ")})"}
    end
  end

  defp keys(_other, _allowed, field), do: {:error, "#{field} has the wrong shape"}

  defp filter_values("connector_query", %{"query" => q} = filters) do
    if is_binary(q) and byte_size(q) in 1..4000,
      do: filter_values(nil, Map.delete(filters, "query")),
      else: {:error, "filter query is PromQL of 1..4000 bytes"}
  end

  defp filter_values(_key, filters) do
    if Enum.all?(filters, fn {_k, v} -> is_binary(v) and byte_size(v) in 1..200 end),
      do: :ok,
      else: {:error, "filter values are strings (1..200; * matches any run of characters)"}
  end

  # -- values ---------------------------------------------------------------------------------------------------------

  # the sources with their own catalog module
  @modules %{
    "cloudflare" => Cloudflare,
    "krm" => Krm,
    "railway" => Railway,
    "imported" => Imported
  }

  @doc """
  The rule's value per group at `now` over its window. `envs` are the environments a rule of env scope covers
  (`[%{id, project_id}]`). Opts: `conn`, `database` (analytics), `nodes` (a `NodeMetrics` name).
  """
  @spec values(Rule.t(), [map()], DateTime.t(), keyword()) ::
          {:ok, [{map(), float()}]} | {:error, term()}
  def values(%Rule{} = rule, envs, now, opts \\ []) do
    {:ok, m} = fetch(rule.metric)
    agg = rule.aggregation || m.default

    case m.source do
      "analytics" ->
        analytics(rule, raw(rule.metric), agg, envs, now, opts)

      "node" ->
        {:ok, node(rule, m, agg, now, opts)}

      s when is_map_key(@modules, s) ->
        @modules[s].values(%{rule | aggregation: agg}, envs, now, opts)

      "appdb" ->
        appdb()

      source ->
        stored(source, rule, envs, now)
    end
  end

  # the sources read from the app DB per environment
  defp stored("connector", rule, envs, now), do: connector_query(rule, envs, now)

  defp stored("cloudflare_delivery", rule, envs, now),
    do: CloudflareDelivery.values(rule, envs, now)

  defp stored(source, rule, _envs, now), do: {:ok, local(source, rule, now)}

  # the sources read from this node's app DB and Oban
  defp local("oban", rule, now), do: oban(rule, now)
  defp local("integrations", rule, _now), do: integrations(rule)
  defp local("backups", rule, now), do: backups(rule, now)
  defp local("ad_spend", rule, now), do: ad_spend(rule, now)
  defp local("imports", rule, now), do: import_lag(rule, now)
  defp local(_source, _rule, _now), do: []

  defp raw(key), do: Enum.find(@analytics, &(&1.key == key))

  @doc "True when an env-scope rule splits its value by environment (`env` label): every rule above an env."
  @spec by_env?(Rule.t()) :: boolean()
  def by_env?(rule), do: Rule.level(rule) != :environment

  @doc """
  True when a missing group of `metric` reads as 0 (counts and sums), not as no data; `event.custom` only for its
  counting aggregations (`agg`).
  """
  @spec zero?(String.t(), String.t() | nil) :: boolean()
  def zero?(key, agg \\ nil)
  def zero?("event.custom", agg), do: (agg || "count") in @event_zero

  def zero?(key, _agg),
    do:
      Enum.any?(@analytics ++ @app, &(&1.key == key and &1[:zero])) or Krm.zero?(key) or
        Railway.zero?(key) or Cloudflare.zero?(key) or CloudflareDelivery.zero?(key)

  # -- connector_query

  defp connector_query(_rule, [], _now), do: {:ok, []}

  defp connector_query(rule, envs, now) do
    f = rule.filters || %{}
    payload = %{"query" => f["query"], "time" => DateTime.to_unix(now, :millisecond) / 1000}
    multi? = by_env?(rule)

    results =
      for env <- envs do
        target = %{project_id: env.project_id, env_id: env.id}

        case Ket.Connectors.query(target, f["connector"], "query", payload, timeout_ms: 10_000) do
          {:ok, %{series: series}} ->
            {:ok, for(s <- series, v = last_value(s), do: {series_labels(s, env, multi?), v})}

          {:ok, _not_series} ->
            {:error,
             Error.new(:invalid_input, "connector_query needs a query that returns series")}

          err ->
            err
        end
      end

    case Enum.split_with(results, &match?({:ok, _}, &1)) do
      {[], [err | _]} -> err
      {ok, _failed} -> {:ok, Enum.flat_map(ok, &elem(&1, 1))}
    end
  end

  defp last_value(%{points: [_ | _] = points}) do
    case List.last(points) do
      [_t, v] when is_number(v) -> v * 1.0
      _ -> nil
    end
  end

  defp last_value(_series), do: nil

  defp series_labels(s, env, multi?) do
    labels = Map.new(s.labels, fn {k, v} -> {to_string(k), to_string(v)} end)
    if multi?, do: Map.put(labels, "env", env.id), else: labels
  end

  # -- analytics

  defp analytics(_rule, _m, _agg, [], _now, _opts), do: {:ok, []}

  defp analytics(rule, m, agg, envs, now, opts) do
    case statement(rule, agg, envs, now, opts) do
      :none ->
        {:ok, []}

      %{sql: sql, params: params} ->
        conn = Keyword.get(opts, :conn, :read)

        with {:ok, %{rows: rows}} <-
               Ket.Analytics.query({sql, params}, conn: conn, settings: [readonly: 2]) do
          {:ok, analytics_rows(rows, rule, m, by_env?(rule), envs)}
        end
    end
  end

  @doc """
  The analytics statement of a threshold rule (`%{sql, params, settings}`), or `:none` when a filter matches no
  script. Shared by `values/4` and the per-dialect goldens.
  """
  @spec statement(Rule.t(), String.t(), [map()], DateTime.t(), keyword()) :: map() | :none
  def statement(rule, agg, envs, now, opts \\ []) do
    m = raw(rule.metric)
    db = Keyword.get_lazy(opts, :database, fn -> Ket.Analytics.database() end)
    filters = rule.filters || %{}

    with {:ok, where, params} <- filters_sql(m.table, filters, envs, opts) do
      env_params =
        envs |> Enum.with_index() |> Map.new(fn {e, i} -> {"e#{i}", uuid(e.id)} end)

      env_list = Enum.map_join(0..(length(envs) - 1), ", ", &"{e#{&1}:UUID}")
      groups = Enum.map(rule.group_by || [], &group_expr(m.table, &1))
      env_col = if by_env?(rule), do: ["toString(env_id)"], else: []
      cols = env_col ++ groups
      to = DateTime.to_unix(now, :millisecond)

      select =
        Enum.with_index(cols)
        |> Enum.map_join("", fn {c, i} -> "#{c} AS g#{i}, " end)

      group =
        if cols == [],
          do: "",
          else: "\nGROUP BY " <> Enum.map_join(0..(length(cols) - 1), ", ", &"g#{&1}")

      # HAVING: an empty window is no data on every backend (ClickHouse answers 0 for max/avg without it)
      sql = """
      SELECT #{select}#{value_expr(m.key, agg, filters)} AS v
      FROM #{db}.#{m.table}
      WHERE env_id IN (#{env_list})
        AND ts >= fromUnixTimestamp64Milli({from:Int64}, 'UTC') AND ts < fromUnixTimestamp64Milli({to:Int64}, 'UTC')#{where}#{group}
      HAVING count() > 0
      LIMIT 1000
      """

      %{
        sql: sql,
        params:
          env_params
          |> Map.merge(params)
          |> Map.merge(%{"from" => to - rule.window_s * 1000, "to" => to}),
        settings: []
      }
    end
  end

  defp value_expr("script.duration", agg, _f), do: dist("wall_us", agg) <> " / 1000"
  defp value_expr("script.timeouts", _agg, _f), do: "countIf(status = 'timeout')"
  defp value_expr("script.errors", _agg, _f), do: "countIf(status IN #{@error_statuses})"

  defp value_expr("script.error_rate", _agg, _f),
    do: "countIf(status IN #{@error_statuses}) * 100.0 / greatest(count(), 1)"

  defp value_expr("script.circuit_open", _agg, _f), do: "countIf(status = 'circuit_open')"

  defp value_expr("ai.error_rate", _agg, _f),
    do: "countIf(status != 'ok') * 100.0 / greatest(count(), 1)"

  defp value_expr("ai.latency", agg, f),
    do: dist(if(f["measure"] == "ttft", do: "ttft_ms", else: "latency_ms"), agg)

  defp value_expr("ai.spend", _agg, _f), do: "sum(cost_micros) / 1000000.0"
  defp value_expr("ingest.warnings", _agg, _f), do: "sum(count)"
  defp value_expr("event.custom", agg, _f) when agg in ["count", "absence"], do: "count()"

  defp value_expr("event.custom", "unique_users", _f),
    do: Ket.Analytics.dialect().uniq("user_id", :approx, nil)

  defp value_expr("event.custom", agg, f) do
    {:ok, ref} = Prop.resolve("event", f["property"])
    {_sx, _present, num} = Prop.exprs(ref)
    if agg == "sum", do: "sum(#{num})", else: dist(num, agg)
  end

  defp dist(col, agg) when is_map_key(@quantiles, agg),
    do: "quantile(#{Map.fetch!(@quantiles, agg)})(#{col})"

  defp dist(col, agg) when agg in ~w(avg max min), do: "#{agg}(#{col})"

  defp group_expr("script_invocations", "script"), do: "toString(script_id)"
  defp group_expr("script_invocations", "hook"), do: "hook"
  defp group_expr("script_invocations", k) when k in ~w(hook_class runtime), do: "toString(#{k})"
  defp group_expr("ai_requests", "provider"), do: "provider"
  defp group_expr("ai_requests", "model"), do: "resolved_model"
  defp group_expr("ai_requests", "alias"), do: "model_alias"
  defp group_expr("ai_requests", "key"), do: "toString(key_id)"
  defp group_expr("ingest_warnings", k) when k in ~w(code event), do: k
  defp group_expr("events", "event"), do: "event"

  # filters as SQL with bound params; `*` matches any run of characters
  defp filters_sql(table, filters, envs, opts) do
    filters
    |> Enum.sort()
    |> Enum.reject(fn {k, _} -> k in ["measure", "property"] end)
    |> Enum.with_index()
    |> Enum.reduce_while({:ok, "", %{}}, fn {{k, v}, i}, {:ok, sql, ps} ->
      case filter_sql(table, k, v, "f#{i}", envs, opts) do
        {:ok, s, p} -> {:cont, {:ok, sql <> "\n  AND " <> s, Map.merge(ps, p)}}
        :none -> {:halt, :none}
      end
    end)
  end

  defp filter_sql("script_invocations", "script", glob, name, envs, opts) do
    projects = envs |> Enum.map(& &1.project_id) |> Enum.uniq()
    ids = opts[:script_ids] || script_ids(projects, glob)

    case ids do
      [] ->
        :none

      ids ->
        ps = ids |> Enum.with_index() |> Map.new(fn {id, j} -> {"#{name}_#{j}", uuid(id)} end)
        list = Enum.map_join(0..(length(ids) - 1), ", ", &"{#{name}_#{&1}:UUID}")
        {:ok, "script_id IN (#{list})", ps}
    end
  end

  defp filter_sql("events", "prop." <> prop, value, name, _envs, _opts) do
    {:ok, ref} = Prop.resolve("event", prop)
    {sx, _present, _num} = Prop.exprs(ref)
    like_or_eq(sx, value, name)
  end

  defp filter_sql(table, key, value, name, _envs, _opts) do
    col =
      case {table, key} do
        {"script_invocations", k} when k in ~w(hook_class runtime) -> "toString(#{k})"
        _ -> group_expr(table, key)
      end

    like_or_eq(col, value, name)
  end

  defp like_or_eq(col, value, name) do
    # shortcut: `_` keeps its LIKE meaning (one character); escaping differs per backend
    if String.contains?(value, "*"),
      do: {:ok, "#{col} LIKE {#{name}:String}", %{name => String.replace(value, "*", "%")}},
      else: {:ok, "#{col} = {#{name}:String}", %{name => value}}
  end

  defp script_ids(projects, glob) do
    re = glob_regex(glob)

    from(s in Ket.Scripts.Script,
      where: s.project_id in ^projects and is_nil(s.deleted_at),
      select: {s.id, s.slug}
    )
    |> Repo.all()
    |> Enum.filter(fn {_id, slug} -> Regex.match?(re, slug) end)
    |> Enum.map(&elem(&1, 0))
  end

  @doc "A `*` glob as an anchored regex."
  @spec glob_regex(String.t()) :: Regex.t()
  def glob_regex(glob), do: ~r/\A#{glob |> Regex.escape() |> String.replace("\\*", ".*")}\z/

  defp analytics_rows(rows, rule, m, multi_env?, envs) do
    keys = if(multi_env?, do: ["env"], else: []) ++ (rule.group_by || [])
    slugs = if "script" in keys, do: script_slugs(envs), else: %{}

    rows =
      for row <- rows, v = List.last(row), v != nil do
        labels =
          keys
          |> Enum.zip(Enum.drop(row, -1))
          |> Map.new(fn {k, val} -> label(k, to_string(val), slugs) end)

        {labels, num(v)}
      end

    cond do
      rows != [] -> rows
      keys == [] and zero?(m.key, rule.aggregation) -> [{%{}, 0.0}]
      true -> []
    end
  end

  defp label("env", v, _slugs), do: {"env", ket_id("env", v)}
  defp label("script", v, slugs), do: {"script", Map.get(slugs, v, ket_id("scr", v))}
  defp label("key", v, _slugs), do: {"key", ket_id("key", v)}
  defp label(k, v, _slugs), do: {k, v}

  defp script_slugs(envs) do
    projects = envs |> Enum.map(& &1.project_id) |> Enum.uniq()

    from(s in Ket.Scripts.Script, where: s.project_id in ^projects, select: {s.id, s.slug})
    |> Repo.all()
    |> Map.new(fn {id, slug} -> {uuid(id), slug} end)
  end

  # -- node metrics

  defp node(rule, m, agg, now, opts) do
    from = DateTime.add(now, -rule.window_s)
    series = NodeMetrics.series(m.key, from, now, Keyword.get(opts, :nodes, NodeMetrics))
    filters = rule.filters || %{}
    group = rule.group_by || []

    series
    |> Enum.filter(fn {labels, _} -> matches?(labels, filters) end)
    |> Enum.map(fn {labels, points} -> {labels, node_value(m, agg, points, rule.window_s)} end)
    |> Enum.reject(fn {_l, v} -> is_nil(v) end)
    |> regroup(group, agg)
  end

  defp node_value(_m, _agg, [], _w), do: nil

  defp node_value(%{counter: true}, agg, points, window_s) do
    vs = Enum.map(points, &elem(&1, 1))
    first = hd(vs)
    last = List.last(vs)
    # a counter that went down restarted with its node: what it counted since is the increase
    inc = if last >= first, do: last - first, else: last
    if agg == "rate", do: inc / window_s, else: inc * 1.0
  end

  defp node_value(_m, "last", points, _w), do: points |> List.last() |> elem(1) |> num()

  defp node_value(_m, agg, points, _w) do
    vs = Enum.map(points, &num(elem(&1, 1)))

    case agg do
      "max" -> Enum.max(vs)
      "min" -> Enum.min(vs)
      _ -> Enum.sum(vs) / length(vs)
    end
  end

  # series carry every label; a rule keeps the labels of its group_by and folds the rest (max, or sum for counters)
  defp regroup(rows, group, agg) do
    rows
    |> Enum.group_by(fn {labels, _} -> Map.take(labels, group) end, &elem(&1, 1))
    |> Enum.map(fn {labels, vs} ->
      {labels, if(agg in ~w(sum rate), do: Enum.sum(vs) * 1.0, else: Enum.max(vs) * 1.0)}
    end)
  end

  defp matches?(labels, filters) do
    Enum.all?(filters, fn {k, v} -> Regex.match?(glob_regex(v), to_string(labels[k] || "")) end)
  end

  # -- app DB

  defp oban(rule, now) do
    filters = rule.filters || %{}

    rows =
      Repo.all(
        from j in Oban.Job,
          where: j.state == "available",
          group_by: j.queue,
          select: {j.queue, count(j.id), min(j.scheduled_at)}
      )

    groups =
      for {queue, n, oldest} <- rows, matches?(%{"queue" => queue}, filters) do
        value =
          if rule.metric == "jobs.backlog",
            do: n * 1.0,
            else: max(DateTime.diff(now, to_utc(oldest), :second), 0) * 1.0

        {%{"queue" => queue}, value}
      end

    case {rule.group_by || [], groups} do
      {[], []} -> [{%{}, 0.0}]
      {[], gs} -> [{%{}, fold(rule.metric, Enum.map(gs, &elem(&1, 1)))}]
      {_, gs} -> gs
    end
  end

  defp fold("jobs.backlog", vs), do: Enum.sum(vs) * 1.0
  defp fold(_metric, vs), do: Enum.max(vs) * 1.0

  defp to_utc(%DateTime{} = d), do: d
  defp to_utc(%NaiveDateTime{} = n), do: DateTime.from_naive!(n, "Etc/UTC")

  defp to_utc(s) when is_binary(s) do
    case NaiveDateTime.from_iso8601(s) do
      {:ok, n} -> DateTime.from_naive!(n, "Etc/UTC")
      _ -> DateTime.utc_now()
    end
  end

  defp appdb do
    res =
      if Repo.dialect() == :postgres,
        do: Repo.query("SELECT pg_database_size(current_database())", []),
        else:
          Repo.query(
            "SELECT page_count * page_size FROM pragma_page_count(), pragma_page_size()",
            []
          )

    case res do
      {:ok, %{rows: [[n]]}} when is_number(n) -> {:ok, [{%{}, n * 1.0}]}
      _ -> {:ok, []}
    end
  rescue
    _ -> {:ok, []}
  end

  defp integrations(rule) do
    filters = rule.filters || %{}

    base =
      from i in Ket.Integrations.Integration,
        where: i.org_id == ^rule.org_id and is_nil(i.deleted_at) and i.enabled,
        select: %{
          name: i.name,
          kind: i.kind,
          status: i.status,
          project_id: i.project_id,
          env_id: i.env_id
        }

    rows =
      for i <- Repo.all(base),
          in_scope?(i, rule),
          matches?(%{"name" => i.name, "kind" => i.kind}, filters),
          do:
            {%{"name" => i.name, "kind" => i.kind}, if(i.status == :failing, do: 1.0, else: 0.0)}

    case rule.group_by || [] do
      [] -> [{%{}, rows |> Enum.map(&elem(&1, 1)) |> Enum.sum() |> Kernel.*(1.0)}]
      group -> regroup_sum(rows, group)
    end
  end

  # backup.age (13 §7.5): hours since each plan's newest successful backup, the plans of the rule's scope
  defp backups(rule, now) do
    filters = rule.filters || %{}

    rows =
      for a <- Lifecycle.ages(rule.org_id, now),
          in_scope?(a, rule),
          matches?(%{"plan" => a.name}, filters),
          do: {%{"plan" => a.name}, a.age_h * 1.0}

    cond do
      rows == [] -> []
      (rule.group_by || []) == [] -> [{%{}, rows |> Enum.map(&elem(&1, 1)) |> Enum.max()}]
      true -> rows
    end
  end

  # ad_spend.freshness_hours (22 §11): hours since each source's last write; a project rule sees its envs' sources
  defp ad_spend(rule, now) do
    filters = rule.filters || %{}

    rows =
      for a <- Ket.AdSpend.freshness(rule.org_id, now),
          rule.project_id in [nil, a.project_id],
          rule.env_id in [nil, a.env_id],
          labels = %{"source" => a.name, "platform" => a.platform},
          matches?(labels, filters),
          do: {labels, a.age_h * 1.0}

    group_max(rows, rule.group_by || [])
  end

  # import.lag (12 §9.6): seconds since each polling import's last complete poll, or since it was made without one
  defp import_lag(rule, now) do
    kinds = Imports.event_kinds() ++ Imports.aggregate_kinds()

    rows =
      for i <- Ket.Integrations.org_installs(rule.org_id, kinds),
          {:ok, mod} <- [Kinds.fetch(i.kind)],
          Imports.polls?(mod),
          rule.project_id in [nil, i.project_id] or i.project_id == nil,
          rule.env_id in [nil, i.env_id] or i.env_id == nil,
          labels = %{"kind" => i.kind, "name" => i.name},
          matches?(labels, rule.filters || %{}) do
        ms = Imports.lag_ms(mod, i, DateTime.to_unix(now, :millisecond))
        {labels, if(ms, do: ms / 1000, else: DateTime.diff(now, i.inserted_at) * 1.0)}
      end

    group_max(rows, rule.group_by || [])
  end

  defp group_max(rows, group) do
    case {rows, group} do
      {[], _} ->
        []

      {_, []} ->
        [{%{}, rows |> Enum.map(&elem(&1, 1)) |> Enum.max()}]

      {_, group} ->
        rows
        |> Enum.group_by(fn {l, _} -> Map.take(l, group) end, &elem(&1, 1))
        |> Enum.map(fn {l, vs} -> {l, Enum.max(vs)} end)
    end
  end

  defp regroup_sum(rows, group) do
    rows
    |> Enum.group_by(fn {l, _} -> Map.take(l, group) end, &elem(&1, 1))
    |> Enum.map(fn {l, vs} -> {l, Enum.sum(vs) * 1.0} end)
  end

  # an org rule sees every install of the org; a project rule its project's (and org's); an env rule its env's too
  defp in_scope?(_i, %Rule{project_id: nil}), do: true

  defp in_scope?(i, %Rule{env_id: nil} = r),
    do: i.project_id in [nil, r.project_id] and i.env_id == nil

  defp in_scope?(i, r),
    do: i.project_id in [nil, r.project_id] and i.env_id in [nil, r.env_id]

  # -- helpers

  defp num(v) when is_float(v), do: v
  defp num(v) when is_integer(v), do: v * 1.0
  defp num(%Decimal{} = d), do: Decimal.to_float(d)

  defp num(v) when is_binary(v) do
    case Float.parse(v) do
      {f, _} -> f
      :error -> 0.0
    end
  end

  defp num(_v), do: 0.0

  defp uuid(id) do
    {:ok, {_prefix, raw}} = Ket.ID.decode(id)
    Ecto.UUID.load!(raw)
  end

  defp ket_id(prefix, uuid_string) do
    case Ecto.UUID.dump(uuid_string) do
      {:ok, raw} -> Ket.ID.encode(prefix, raw)
      :error -> uuid_string
    end
  end
end
