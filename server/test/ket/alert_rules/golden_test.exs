defmodule Ket.AlertRules.GoldenTest do
  # Golden SQL of the alert rule statements (12 §4.2) per dialect: ClickHouse, DuckDB and Doris (no Doris server in
  # the tests, R-25: its rewrite is pinned here). Record with KET_GOLDEN_UPDATE=1.
  use ExUnit.Case, async: true
  @moduletag :golden

  alias Ket.AlertRules.{Metrics, Rule}
  alias Ket.Test.Golden

  @now ~U[2026-12-07 10:00:00Z]
  @envs [
    %{id: "env_01h455vb4pex5vsknk084sn02q", project_id: "prj_01h455vb4pex5vsknk084sn02q"},
    %{id: "env_01h455vb4pex5vsknk084sn02r", project_id: "prj_01h455vb4pex5vsknk084sn02q"}
  ]
  @scripts ["scr_01h455vb4pex5vsknk084sn02q"]

  @rules [
    {"script.duration", "p95", %{"script" => "checkout-*"}, ["script"]},
    {"script.duration", "avg", %{}, ["hook", "runtime"]},
    {"script.errors", "count", %{"hook_class" => "sync"}, []},
    {"script.error_rate", "ratio", %{}, ["script"]},
    {"script.timeouts", "count", %{}, []},
    {"script.circuit_open", "count", %{"hook" => "crash.*"}, []},
    {"ai.error_rate", "ratio", %{"provider" => "openai"}, ["model"]},
    {"ai.latency", "p99", %{"measure" => "ttft", "alias" => "fast*"}, ["provider"]},
    {"ai.spend", "sum", %{}, ["key"]},
    {"ingest.warnings", "sum", %{"code" => "property_too_long"}, ["event"]},
    {"event.custom", "p95",
     %{"event" => "purchase", "property" => "amount", "prop.plan" => "pro"}, ["event"]},
    {"event.custom", "unique_users", %{"event" => "sign*"}, []},
    {"event.custom", "absence", %{"event" => "heartbeat"}, []}
  ]

  test "every analytics metric, env and project rules, on every dialect" do
    for {metric, agg, filters, group} <- @rules, level <- [:environment, :project] do
      rule = %Rule{
        id: "alr_01h455vb4pex5vsknk084sn02q",
        org_id: "org_01h455vb4pex5vsknk084sn02q",
        project_id: "prj_01h455vb4pex5vsknk084sn02q",
        env_id: if(level == :environment, do: hd(@envs).id),
        metric: metric,
        aggregation: agg,
        filters: filters,
        group_by: group,
        window_s: 300
      }

      envs = if level == :environment, do: [hd(@envs)], else: @envs

      Golden.check!("alert_rules", {metric, agg, filters, group, level}, fn ->
        Metrics.statement(rule, agg, envs, @now, database: "ket", script_ids: @scripts)
      end)
    end
  end
end
