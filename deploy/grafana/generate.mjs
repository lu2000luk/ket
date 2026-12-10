// Writes the shipped Grafana dashboards (08 §8.3) next to this file: `node deploy/grafana/generate.mjs`.
// Edit the specs here, never the JSON. Server test Ket.TelemetryShippedTest checks every ket_* name exists.
import { writeFileSync } from "node:fs";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";

const S = 'instance=~"$instance"';
const p99 = (m, by = "", extra = "") =>
  `histogram_quantile(0.99, sum by (le${by ? `, ${by}` : ""}) (rate(${m}_bucket{${S}${extra}}[5m])))`;
const p50 = (m, by = "", extra = "") => p99(m, by, extra).replace("0.99", "0.5");
const rate = (m, by, extra = "") => `sum by (${by}) (rate(${m}{${S}${extra}}[5m]))`;
const inc = (m, by, extra = "") => `sum by (${by}) (increase(${m}{${S}${extra}}[5m]))`;
const QUERY_OPS = ',op=~"(insights|query|sql|events|funnels|cohorts|retention|paths)[.].*"';

// [title, unit, [[expr, legend]...], kind?]
const dashboards = {
  overview: [
    "Overview",
    [
      ["Nodes", "none", [[`count(ket_build_info{${S}})`, "nodes"]], "stat"],
      ["Versions", "none", [[`count by (version) (ket_build_info{${S}})`, "{{version}}"]], "stat"],
      ["Requests by route", "reqps", [[rate("ket_http_requests_total", "route"), "{{route}}"]]],
      [
        "5xx by route",
        "reqps",
        [[rate("ket_http_requests_total", "route", ',status_class="5xx"'), "{{route}}"]],
      ],
      ["p99 latency by route", "ms", [[p99("ket_http_request_duration_ms", "route"), "{{route}}"]]],
      ["Op calls", "reqps", [[rate("ket_op_calls_total", "ok"), "ok={{ok}}"]]],
    ],
  ],
  ingest: [
    "Ingest",
    [
      [
        "Request p99 / p50",
        "ms",
        [
          [p99("ket_ingest_request_duration_ms"), "p99"],
          [p50("ket_ingest_request_duration_ms"), "p50"],
        ],
      ],
      [
        "Rows inserted by table",
        "rowsps",
        [[rate("ket_ingest_batcher_rows_total", "table, result"), "{{table}} {{result}}"]],
      ],
      [
        "WAL fill",
        "percentunit",
        [[`max(ket_ingest_wal_bytes{${S}} / ket_ingest_wal_max_bytes{${S}})`, "used"]],
      ],
      ["WAL commit p99", "ms", [[p99("ket_ingest_wal_commit_duration_ms"), "p99"]]],
      [
        "ClickHouse insert errors",
        "short",
        [[inc("ket_ch_insert_errors_total", "table"), "{{table}}"]],
      ],
      [
        "Dropped rows",
        "rowsps",
        [[rate("ket_ingest_batcher_dropped_rows_total", "table, reason"), "{{table}} {{reason}}"]],
      ],
      [
        "Request trace decisions",
        "short",
        [[rate("ket_trace_decisions_total", "decision"), "{{decision}}"]],
      ],
      [
        "Analytics frozen drops",
        "rowsps",
        [[rate("ket_analytics_frozen_dropped_total", "table"), "{{table}}"]],
      ],
    ],
  ],
  query: [
    "Query",
    [
      ["Query Op p99 by op", "ms", [[p99("ket_op_duration_ms", "op", QUERY_OPS), "{{op}}"]]],
      [
        "Query Op calls",
        "reqps",
        [[`topk(10, ${rate("ket_op_calls_total", "op", QUERY_OPS)})`, "{{op}}"]],
      ],
      [
        "API p99 / p50",
        "ms",
        [
          [p99("ket_api_request_duration_ms"), "p99"],
          [p50("ket_api_request_duration_ms"), "p50"],
        ],
      ],
      [
        "API errors",
        "reqps",
        [
          [
            rate("ket_http_requests_total", "status_class", ',route="api",status_class=~"4xx|5xx"'),
            "{{status_class}}",
          ],
        ],
      ],
    ],
  ],
  flags: [
    "Flags",
    [
      [
        "Flag eval p99 / p50",
        "ms",
        [
          [p99("ket_http_request_duration_ms", "", ',route="flags"'), "p99"],
          [p50("ket_http_request_duration_ms", "", ',route="flags"'), "p50"],
        ],
      ],
      [
        "Flag requests",
        "reqps",
        [[rate("ket_http_requests_total", "status_class", ',route="flags"'), "{{status_class}}"]],
      ],
      [
        "Computed requests",
        "reqps",
        [
          [
            rate("ket_http_requests_total", "status_class", ',route="computed"'),
            "{{status_class}}",
          ],
        ],
      ],
      [
        "Computed stream pushes",
        "short",
        [[rate("ket_computed_stream_pushes_total", "instance"), "{{instance}}"]],
      ],
    ],
  ],
  ai: [
    "AI proxy",
    [
      ["Requests by status", "reqps", [[rate("ket_ai_requests_total", "status"), "{{status}}"]]],
      [
        "Proxy overhead p99 / p50",
        "ms",
        [
          [p99("ket_ai_proxy_overhead_ms"), "p99"],
          [p50("ket_ai_proxy_overhead_ms"), "p50"],
        ],
      ],
      [
        "Request duration p99 / p50",
        "ms",
        [
          [p99("ket_ai_request_duration_ms"), "p99"],
          [p50("ket_ai_request_duration_ms"), "p50"],
        ],
      ],
      [
        "Provider errors by API type",
        "reqps",
        [
          [
            rate("ket_ai_requests_total", "api_type", ',status!~"ok|client_aborted"'),
            "{{api_type}}",
          ],
        ],
      ],
    ],
  ],
  scripts: [
    "Scripts",
    [
      [
        "Invocations",
        "reqps",
        [[rate("ket_scripts_invocations_total", "class, status"), "{{class}} {{status}}"]],
      ],
      ["Invoke p99 by pool", "ms", [[p99("ket_scripts_invoke_duration_ms", "pool"), "{{pool}}"]]],
      [
        "Process restarts and watchdog kills",
        "short",
        [
          [inc("ket_scripts_process_restarts_total", "pool"), "restarts {{pool}}"],
          [inc("ket_scripts_watchdog_kills_total", "pool"), "kills {{pool}}"],
        ],
      ],
      [
        "Bridge call p99 by op",
        "ms",
        [[`topk(10, ${p99("ket_bridge_call_duration_ms", "op")})`, "{{op}}"]],
      ],
      [
        "Shed, dropped hooks and dead letters",
        "short",
        [
          [inc("ket_scripts_shed_total", "instance"), "shed"],
          [inc("ket_scripts_hook_dropped_total", "reason"), "hook dropped {{reason}}"],
          [inc("ket_scripts_dead_letter_total", "instance"), "dead letters"],
        ],
      ],
      ["Hook WAL consumer lag", "ms", [[`max(ket_scripts_wal_consumer_lag_ms{${S}})`, "lag"]]],
      ["Hook cache", "short", [[rate("ket_scripts_hook_cache_total", "outcome"), "{{outcome}}"]]],
    ],
  ],
  jobs: [
    "Jobs",
    [
      ["Queue depth", "short", [[`sum by (queue) (ket_oban_queue_depth{${S}})`, "{{queue}}"]]],
      ["Job latency p99 by queue", "ms", [[p99("ket_oban_job_latency_ms", "queue"), "{{queue}}"]]],
      [
        "Job duration p99 by queue",
        "ms",
        [[p99("ket_oban_job_duration_ms", "queue"), "{{queue}}"]],
      ],
      ["Job failures", "short", [[inc("ket_oban_job_failures_total", "queue"), "{{queue}}"]]],
      [
        "Export runs",
        "short",
        [[inc("ket_exports_runs_total", "kind, status"), "{{kind}} {{status}}"]],
      ],
      [
        "Hours since the last backup",
        "h",
        [
          [
            `(time() - max by (plan) (ket_backup_last_success_timestamp_seconds{${S}})) / 3600`,
            "{{plan}}",
          ],
        ],
      ],
    ],
  ],
  beam: [
    "BEAM",
    [
      [
        "Memory by type",
        "bytes",
        [
          [`sum(ket_vm_memory_bytes{${S}})`, "total"],
          [`sum(ket_vm_memory_processes_bytes{${S}})`, "processes"],
          [`sum(ket_vm_memory_binary_bytes{${S}})`, "binary"],
          [`sum(ket_vm_memory_ets_bytes{${S}})`, "ets"],
          [`sum(ket_vm_memory_atom_bytes{${S}})`, "atom"],
          [`sum(ket_vm_memory_code_bytes{${S}})`, "code"],
        ],
      ],
      ["Run queue", "short", [[`ket_vm_run_queue{${S}}`, "{{instance}}"]]],
      ["Processes", "short", [[`ket_vm_process_count{${S}}`, "{{instance}}"]]],
      [
        "Ports and atoms",
        "short",
        [
          [`ket_vm_port_count{${S}}`, "ports {{instance}}"],
          [`ket_vm_atom_count{${S}}`, "atoms {{instance}}"],
        ],
      ],
      [
        "Free disk",
        "percentunit",
        [[`min by (instance, volume) (ket_node_disk_free_ratio{${S}})`, "{{instance}} {{volume}}"]],
      ],
    ],
  ],
  // ClickHouse's own /metrics endpoint (<prometheus> on :9363), scraped as job="clickhouse"
  clickhouse: [
    "ClickHouse",
    [
      [
        "Queries",
        "reqps",
        [
          ['sum(rate(ClickHouseProfileEvents_SelectQuery{job="clickhouse"}[5m]))', "select"],
          ['sum(rate(ClickHouseProfileEvents_InsertQuery{job="clickhouse"}[5m]))', "insert"],
        ],
      ],
      [
        "Failed queries",
        "reqps",
        [['sum(rate(ClickHouseProfileEvents_FailedQuery{job="clickhouse"}[5m]))', "failed"]],
      ],
      [
        "Inserted rows",
        "rowsps",
        [['sum(rate(ClickHouseProfileEvents_InsertedRows{job="clickhouse"}[5m]))', "rows"]],
      ],
      ["Running queries", "short", [['sum(ClickHouseMetrics_Query{job="clickhouse"})', "running"]]],
      [
        "Memory tracked",
        "bytes",
        [['sum(ClickHouseMetrics_MemoryTracking{job="clickhouse"})', "memory"]],
      ],
      [
        "Max parts per partition",
        "short",
        [['max(ClickHouseAsyncMetrics_MaxPartCountForPartition{job="clickhouse"})', "parts"]],
      ],
      ["Ket insert errors", "short", [[inc("ket_ch_insert_errors_total", "table"), "{{table}}"]]],
    ],
  ],
  "app-db": [
    "App DB",
    [
      [
        "Query p99",
        "ms",
        [
          [p99("ket_repo_pg_query_duration_ms"), "postgres"],
          [p99("ket_repo_lite_query_duration_ms"), "sqlite"],
        ],
      ],
      [
        "Pool wait p99",
        "ms",
        [
          [p99("ket_repo_pg_queue_duration_ms"), "postgres"],
          [p99("ket_repo_lite_queue_duration_ms"), "sqlite"],
        ],
      ],
      [
        "Queries",
        "reqps",
        [
          [`sum(rate(ket_repo_pg_query_duration_ms_count{${S}}[5m]))`, "postgres"],
          [`sum(rate(ket_repo_lite_query_duration_ms_count{${S}}[5m]))`, "sqlite"],
        ],
      ],
      // postgres_exporter, scraped as job="postgres" (Postgres app DB only)
      [
        "Postgres connections",
        "short",
        [['sum by (datname) (pg_stat_database_numbackends{job="postgres"})', "{{datname}}"]],
      ],
    ],
  ],
};

// biome-ignore lint/suspicious/noTemplateCurlyInString: Grafana variable syntax
const ds = { type: "prometheus", uid: "${datasource}" };

function dashboard(slug, [title, panels]) {
  return {
    uid: `ket-${slug}`,
    title: `Ket / ${title}`,
    tags: ["ket"],
    timezone: "browser",
    schemaVersion: 39,
    version: 1,
    editable: true,
    refresh: "30s",
    time: { from: "now-6h", to: "now" },
    links: [{ type: "dashboards", tags: ["ket"], asDropdown: true, title: "Ket" }],
    templating: {
      list: [
        {
          name: "datasource",
          label: "Data source",
          type: "datasource",
          query: "prometheus",
          current: {},
        },
        {
          name: "instance",
          label: "Node",
          type: "query",
          datasource: ds,
          query: { query: "label_values(ket_build_info, instance)", refId: "instance" },
          definition: "label_values(ket_build_info, instance)",
          refresh: 2,
          includeAll: true,
          multi: true,
          allValue: ".*",
          current: { text: "All", value: "$__all" },
        },
      ],
    },
    panels: panels.map(([ptitle, unit, targets, kind = "timeseries"], i) => ({
      id: i + 1,
      type: kind,
      title: ptitle,
      datasource: ds,
      gridPos:
        kind === "stat"
          ? { x: (i % 4) * 6, y: 0, w: 6, h: 4 }
          : { x: (i % 2) * 12, y: 4 + Math.floor(i / 2) * 8, w: 12, h: 8 },
      fieldConfig: { defaults: { unit }, overrides: [] },
      options:
        kind === "stat"
          ? { reduceOptions: { calcs: ["lastNotNull"] } }
          : { legend: { displayMode: "list", placement: "bottom" }, tooltip: { mode: "multi" } },
      targets: targets.map(([expr, legendFormat], j) => ({
        refId: String.fromCharCode(65 + j),
        datasource: ds,
        expr,
        legendFormat,
      })),
    })),
  };
}

const dir = dirname(fileURLToPath(import.meta.url));
for (const [slug, spec] of Object.entries(dashboards)) {
  writeFileSync(
    join(dir, `ket-${slug}.json`),
    `${JSON.stringify(dashboard(slug, spec), null, 2)}\n`,
  );
}
