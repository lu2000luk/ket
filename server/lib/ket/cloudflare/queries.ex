defmodule Ket.Cloudflare.Queries do
  @moduledoc """
  Every GraphQL Analytics query Ket sends to Cloudflare (28 §15.2), as `Ket.Railway.GQL` data by name, so a value from
  a caller only ever travels in the variables. The guard test validates each against the checked-in snapshot
  `priv/cloudflare/graphql_schema.json` (`scripts/cloudflare-graphql-schema.mjs` writes it): a later row adds its query
  here and is covered at once.

  | Query | Dataset | Groups |
  |---|---|---|
  | `probe` | `workersInvocationsAdaptive` | the token check's one cheap read |
  | `workers`, `workers_hourly` | `workersInvocationsAdaptive` | minute (hour), script, status: requests, errors, subrequests |
  | `latency`, `latency_hourly` | `workersInvocationsAdaptive` | minute (hour), script: CPU and wall time quantiles (microseconds) |
  | `zone_requests` | `httpRequestsAdaptiveGroups` | minute, edge status, of end-user requests only (`requestSource`) |
  | `usage` | `workersInvocationsAdaptive` | none: the account's requests and CPU time of the range |
  | `queue` | `queueBacklogAdaptiveGroups`, `queueMessageOperationsAdaptiveGroups` | none: one queue's average backlog and retries |

  Cloudflare answers at most `limit/0` rows per query. Sources:
  https://developers.cloudflare.com/analytics/graphql-api/tutorials/querying-workers-metrics/,
  https://developers.cloudflare.com/queues/observability/metrics/ and
  https://developers.cloudflare.com/analytics/graphql-api/limits/
  """
  alias Ket.Railway.GQL

  @path "priv/cloudflare/graphql_schema.json"
  @limit 10_000
  @range [datetime_geq: {:var, "since"}, datetime_lt: {:var, "until"}]
  @time [{"since", "Time!"}, {"until", "Time!"}]

  @doc "The most rows one query answers."
  def limit, do: @limit

  @doc "Every query: name → query."
  @spec all() :: %{atom() => GQL.t()}
  def all do
    %{
      probe: account("KetProbe", 1, [], [], [{"sum", [], ["requests"]}]),
      usage: account("KetUsage", 1, [], [], [{"sum", [], ["requests", "cpuTimeUs"]}]),
      queue: queue(),
      workers: counts("KetWorkers", "datetimeMinute"),
      workers_hourly: counts("KetWorkersHourly", "datetimeHour"),
      latency: latency("KetWorkersLatency", "datetimeMinute"),
      latency_hourly: latency("KetWorkersLatencyHourly", "datetimeHour"),
      zone_requests: %{
        op: :query,
        name: "KetZoneRequests",
        vars: [{"zone", "string!"}, {"source", "string!"} | @time],
        select: [
          {"viewer", [],
           [
             {"zones", [filter: [zoneTag: {:var, "zone"}]],
              [
                {"httpRequestsAdaptiveGroups",
                 [limit: @limit, filter: @range ++ [requestSource: {:var, "source"}]],
                 ["count", {"dimensions", [], ["datetimeMinute", "edgeResponseStatus"]}]}
              ]}
           ]}
        ]
      }
    }
  end

  @doc "The GraphQL text of query `name`."
  @spec text(atom()) :: String.t()
  def text(name), do: all() |> Map.fetch!(name) |> GQL.text()

  @doc "The snapshot of the Cloudflare types the queries use."
  @spec schema() :: map()
  # the path is the fixed priv snapshot, never caller input
  # sobelow_skip ["Traversal.FileModule"]
  def schema, do: :ket |> Application.app_dir(@path) |> File.read!() |> Jason.decode!()

  defp queue do
    filter = [limit: 1, filter: @range ++ [queueId: {:var, "queue"}]]

    %{
      op: :query,
      name: "KetQueue",
      vars: [{"account", "string!"}, {"queue", "string!"} | @time],
      select: [
        {"viewer", [],
         [
           {"accounts", [filter: [accountTag: {:var, "account"}]],
            [
              {"queueBacklogAdaptiveGroups", filter, [{"avg", [], ["messages", "bytes"]}]},
              {"queueMessageOperationsAdaptiveGroups", filter, [{"avg", [], ["retryCount"]}]}
            ]}
         ]}
      ]
    }
  end

  defp counts(name, time) do
    scripts(name, [
      {"dimensions", [], [time, "scriptName", "status"]},
      {"sum", [], ["requests", "errors", "subrequests"]}
    ])
  end

  defp latency(name, time) do
    scripts(name, [
      {"dimensions", [], [time, "scriptName"]},
      {"quantiles", [], ["cpuTimeP50", "cpuTimeP99", "wallTimeP50", "wallTimeP99"]}
    ])
  end

  defp scripts(name, select) do
    filter = [scriptName_in: {:var, "scripts"}]
    account(name, @limit, [{"scripts", "[string!]!"}], filter, select)
  end

  defp account(name, limit, vars, filter, select) do
    %{
      op: :query,
      name: name,
      vars: [{"account", "string!"} | vars ++ @time],
      select: [
        {"viewer", [],
         [
           {"accounts", [filter: [accountTag: {:var, "account"}]],
            [{"workersInvocationsAdaptive", [limit: limit, filter: @range ++ filter], select}]}
         ]}
      ]
    }
  end
end
