defmodule Ket.AlertRules.Railway do
  @moduledoc """
  The Railway metrics of ops alert rules (27 §8.3, #565), evaluated by the #232 engine like every threshold metric.
  Railway series themselves are KRM series, so `krm.metric` and `krm.offline` cover them unchanged; these four
  read what only Railway knows:

    * `railway.deploy` (env): tracked services whose latest deployment is `FAILED` or `CRASHED` (filter `status`
      picks other statuses), from the service monitors the poller keeps (`Ket.Railway.Monitors`); the inbound deploy
      events of #573 update the same monitors;
    * `railway.cluster` (env): running replicas of Ket's own service that are not in the BEAM cluster
      (`Ket.Railway.Monitors.clustered?/1`), meant with `for_s` 120;
    * `railway.budget` (any): `railway` installs whose API budget stretches the poller's streams (the cursor's
      `throttled`, `Ket.Railway.Budget`), meant with `for_s` 900;
    * `railway.cost` (env): the newest `railway.cost.estimated` point of the service and project monitors (the usage
      stream of #573 writes it), read through `Ket.AlertRules.Krm` as a `krm.metric`; filtered or grouped by
      `connection` / `project` it reads the month-end estimate per Railway project the usage stream keeps in each
      install's cursor (`usage`) instead (#573), the larger one per group.

  Filters and group-by keys are fixed per metric; `service` matches the Railway service name (`*` globs).
  """
  import Ecto.Query, only: [from: 2]

  alias Ket.AlertRules.{Krm, Metrics, Rule}
  alias Ket.Integrations.Integration
  alias Ket.Krm.Monitor
  alias Ket.Railway.Monitors
  alias Ket.Repo

  @failed ~w(FAILED CRASHED)
  @cost "railway.cost.estimated"
  @usage_keys ~w(connection project)

  @catalog [
    %{
      key: "railway.deploy",
      title: "Railway deploy failed",
      unit: "count",
      scope: "env",
      aggregations: ["count"],
      default: "count",
      filters: ["service", "status"],
      group_by: ["service", "status"],
      zero: true,
      description:
        "Tracked Railway services whose latest deployment failed or crashed (filter status for other statuses)"
    },
    %{
      key: "railway.cluster",
      title: "Railway replica not clustered",
      unit: "count",
      scope: "env",
      aggregations: ["count"],
      default: "count",
      filters: ["replica", "region"],
      group_by: ["replica", "region"],
      zero: true,
      description: "Running replicas of Ket's own Railway service that are not in the cluster"
    },
    %{
      key: "railway.budget",
      title: "Railway API budget throttled",
      unit: "count",
      scope: "any",
      aggregations: ["count"],
      default: "count",
      filters: ["name"],
      group_by: ["name"],
      zero: true,
      description: "Railway connections whose API budget slows the metrics streams down"
    },
    %{
      key: "railway.cost",
      title: "Railway estimated cost",
      unit: "USD",
      scope: "env",
      aggregations: ["last", "max"],
      default: "last",
      filters: ["service", "connection", "project"],
      group_by: ["service", "connection", "project"],
      description:
        "Railway's estimated cost of the month, per tracked service, or per connection and project"
    }
  ]

  @doc "The Railway entries of the alert metric catalog."
  @spec catalog() :: [map()]
  def catalog do
    for m <- @catalog,
        do: m |> Map.drop([:zero]) |> Map.merge(%{kind: "threshold", source: "railway"})
  end

  @doc "True when a missing group of `key` reads as 0."
  @spec zero?(String.t()) :: boolean()
  def zero?(key), do: Enum.any?(@catalog, &(&1.key == key and &1[:zero]))

  @doc "The rule's value per group at `now`: `{:ok, [{labels, value}]}`. `opts` as `Ket.AlertRules.Krm.values/4`."
  @spec values(Rule.t(), [map()], DateTime.t(), keyword()) ::
          {:ok, [{map(), float() | nil}]} | {:error, term()}
  def values(%Rule{metric: "railway.cost"} = rule, envs, now, opts) do
    keys = Map.keys(rule.filters || %{}) ++ (rule.group_by || [])
    usage? = Enum.any?(keys, &(&1 in @usage_keys))

    cond do
      # the usage mode (per connection/project) has no service label: mixing them would drop `service` silently
      usage? and "service" in keys ->
        {:error,
         Ket.Error.new(
           :invalid_input,
           "railway.cost is per service, or per connection/project from Railway usage: not both"
         )}

      usage? ->
        {:ok, usage_cost(rule)}

      true ->
        series_cost(rule, envs, now, opts)
    end
  end

  def values(%Rule{metric: "railway.budget"} = rule, _envs, _now, _opts) do
    rows =
      for i <- installs(rule),
          labels = %{"name" => i.name},
          matches?(labels, rule.filters),
          do: {group(rule, labels), if(throttled?(i.cursor), do: 1.0, else: 0.0)}

    {:ok, fold(rows)}
  end

  def values(%Rule{} = rule, envs, _now, _opts) do
    rows =
      for m <- monitors(envs),
          v = value(rule.metric, m, rule.filters || %{}),
          v != nil,
          labels = labels(rule.metric, m),
          matches?(labels, Map.drop(rule.filters || %{}, ["status"])) do
        {group(rule, m, labels), v}
      end

    {:ok, fold(rows)}
  end

  defp series_cost(rule, envs, now, opts) do
    service = (rule.filters || %{})["service"]

    filters =
      if service,
        do: %{"metric" => @cost, "railway.service" => service},
        else: %{"metric" => @cost}

    krm = %{
      rule
      | metric: "krm.metric",
        aggregation: rule.aggregation || "last",
        filters: filters,
        group_by: Enum.map(rule.group_by || [], &label_key/1)
    }

    with {:ok, rows} <- Krm.values(krm, envs, now, opts) do
      {:ok, Enum.map(rows, fn {labels, v} -> {Map.new(labels, &group_key/1), v} end)}
    end
  end

  # the usage stream's month-end estimate per Railway project of each install (cursor `usage`), max per group
  defp usage_cost(rule) do
    filters = Map.drop(rule.filters || %{}, ["service"])

    rows =
      for i <- installs(rule),
          {pid, %{"estimated_usd" => usd} = u} <- (i.cursor || %{})["usage"] || %{},
          is_number(usd),
          labels = %{"connection" => i.name, "project" => u["project_name"] || pid},
          matches?(labels, filters),
          do: {group(rule, labels), usd * 1.0}

    rows
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
    |> Enum.map(fn {labels, vs} -> {labels, Enum.max(vs)} end)
  end

  defp value("railway.deploy", m, filters) do
    ref = m.platform_ref || %{}

    if Monitors.kind(m) == "service" and m.state != "retired" do
      status = ref["deployment_status"]

      hit? =
        case filters["status"] do
          nil -> status in @failed
          glob -> is_binary(status) and Regex.match?(Metrics.glob_regex(glob), status)
        end

      if hit?, do: 1.0, else: 0.0
    end
  end

  defp value("railway.cluster", m, _filters) do
    ref = m.platform_ref || %{}

    if Monitors.kind(m) == "replica" and ref["own"] == true and m.state != "retired" and
         ref["status"] == "RUNNING" do
      if Monitors.clustered?(m), do: 0.0, else: 1.0
    end
  end

  defp labels("railway.deploy", m) do
    ref = m.platform_ref || %{}
    %{"service" => ref["service"] || "", "status" => ref["deployment_status"] || ""}
  end

  defp labels("railway.cluster", m) do
    ref = m.platform_ref || %{}
    %{"replica" => ref["replica_id"] || "", "region" => ref["region"] || ""}
  end

  defp group(rule, m, labels) do
    base = if Metrics.by_env?(rule), do: %{"env" => m.env_id}, else: %{}
    Map.merge(base, group(rule, labels))
  end

  defp group(rule, labels), do: Map.take(labels, rule.group_by || [])

  defp label_key("service"), do: "railway.service"
  defp label_key(k), do: k

  defp group_key({"railway.service", v}), do: {"service", v}
  defp group_key(kv), do: kv

  # every group's members add up (the engine reads a missing group of these zero metrics as 0)
  defp fold(rows) do
    rows
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
    |> Enum.map(fn {labels, vs} -> {labels, Enum.sum(vs) * 1.0} end)
  end

  defp monitors(envs) do
    env_ids = Enum.map(envs, & &1.id)

    Repo.all(
      from m in Monitor,
        where: m.env_id in ^env_ids and m.platform == "railway" and m.enabled
    )
  end

  defp installs(rule) do
    from(i in Integration,
      where:
        i.org_id == ^rule.org_id and i.kind == "railway" and i.enabled and is_nil(i.deleted_at),
      select: %{name: i.name, cursor: i.cursor, project_id: i.project_id, env_id: i.env_id}
    )
    |> Repo.all()
    |> Enum.filter(&in_scope?(&1, rule))
  end

  defp in_scope?(_i, %Rule{project_id: nil}), do: true
  defp in_scope?(i, %Rule{env_id: nil} = r), do: i.project_id in [nil, r.project_id]
  defp in_scope?(i, r), do: i.project_id in [nil, r.project_id] and i.env_id in [nil, r.env_id]

  defp throttled?(cursor), do: (cursor || %{})["throttled"] == true

  defp matches?(_labels, nil), do: true

  defp matches?(labels, filters),
    do:
      Enum.all?(filters, fn {k, v} ->
        Regex.match?(Metrics.glob_regex(v), to_string(labels[k] || ""))
      end)
end
