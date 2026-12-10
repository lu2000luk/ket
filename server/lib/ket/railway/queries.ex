defmodule Ket.Railway.Queries do
  @moduledoc """
  Every GraphQL operation Ket sends to Railway (27 §25), as `Ket.Railway.GQL` data, by name. The schema guard test
  validates each one against the snapshot and the health check fingerprints them, so a later row adds its
  operations here (#564 metrics and instances, #567 HTTP logs and traces, #571 scale, …) and they are covered at once.
  The metrics streams of #564 use `instances`, `metrics`, `volumes`, `volume_metrics` and `http_metrics`.

  The probes of the token check (27 §5.2 step 3) are cheap reads: one per `can` entry, a "Not Authorized" answer
  means `false`.
  """

  @doc "Every operation: name → query."
  @spec all() :: %{atom() => Ket.Railway.GQL.t()}
  def all do
    %{
      project_token: %{
        op: :query,
        name: "KetProjectToken",
        select: [
          {"projectToken", [],
           [
             "projectId",
             "environmentId",
             {"project", [], ["id", "name", "workspaceId"]},
             {"environment", [], ["id", "name"]}
           ]}
        ]
      },
      me: %{
        op: :query,
        name: "KetMe",
        select: [{"me", [], ["id", {"workspaces", [], ["id", "name"]}]}]
      },
      projects: %{
        op: :query,
        name: "KetProjects",
        select: [
          {"projects", [first: 100],
           [{"edges", [], [{"node", [], ["id", "name", "workspaceId"]}]}]}
        ]
      },
      project: %{
        op: :query,
        name: "KetProject",
        vars: [{"id", "String!"}],
        select: [
          {"project", [id: {:var, "id"}],
           [
             "id",
             "name",
             "workspaceId",
             {"environments", [first: 100], [{"edges", [], [{"node", [], ["id", "name"]}]}]},
             {"services", [first: 100], [{"edges", [], [{"node", [], ["id", "name"]}]}]}
           ]}
        ]
      },
      probe_metrics: %{
        op: :query,
        name: "KetProbeMetrics",
        vars: [{"projectId", "String!"}, {"environmentId", "String!"}, {"startDate", "DateTime!"}],
        select: [
          {"metrics",
           [
             projectId: {:var, "projectId"},
             environmentId: {:var, "environmentId"},
             startDate: {:var, "startDate"},
             measurements: [:CPU_USAGE],
             sampleRateSeconds: 300
           ], ["measurement"]}
        ]
      },
      probe_deployments: %{
        op: :query,
        name: "KetProbeDeployments",
        vars: [{"projectId", "String!"}, {"environmentId", "String!"}],
        select: [
          {"deployments",
           [
             first: 1,
             input: [projectId: {:var, "projectId"}, environmentId: {:var, "environmentId"}]
           ], [{"edges", [], [{"node", [], ["id", "status"]}]}]}
        ]
      },
      probe_http_logs: %{
        op: :query,
        name: "KetProbeHttpLogs",
        vars: [{"deploymentId", "String!"}],
        select: [{"httpLogs", [deploymentId: {:var, "deploymentId"}, limit: 1], ["requestId"]}]
      },
      probe_traces: %{
        op: :query,
        name: "KetProbeTraces",
        vars: [{"environmentId", "String!"}],
        select: [{"tracingStatus", [environmentId: {:var, "environmentId"}], ["serviceId"]}]
      },
      probe_scale: %{
        op: :query,
        name: "KetProbeScale",
        vars: [{"environmentId", "String!"}, {"serviceId", "String!"}],
        select: [
          {"serviceInstance",
           [environmentId: {:var, "environmentId"}, serviceId: {:var, "serviceId"}],
           ["id", "numReplicas", "region"]}
        ]
      },
      # 27 §7.1 instances stream: every service instance of an environment with its latest deployment's replicas
      instances: %{
        op: :query,
        name: "KetInstances",
        vars: [{"environmentId", "String!"}],
        select: [
          {"environment", [id: {:var, "environmentId"}],
           [
             "id",
             "name",
             {"serviceInstances", [first: 100],
              [
                {"edges", [],
                 [
                   {"node", [],
                    [
                      "serviceId",
                      "serviceName",
                      "region",
                      "numReplicas",
                      {"domains", [],
                       [{"serviceDomains", [], ["domain"]}, {"customDomains", [], ["domain"]}]},
                      {"latestDeployment", [],
                       [
                         "id",
                         "status",
                         "createdAt",
                         {"instances", [], ["id", "region", "status"]}
                       ]}
                    ]}
                 ]}
              ]}
           ]}
        ]
      },
      # 27 §7.1 metrics streams and backfill: one service (`serviceId`) or a whole environment (null), grouped by
      # replica (`DEPLOYMENT_INSTANCE_ID`) or, as the fallback, by deployment
      metrics: %{
        op: :query,
        name: "KetMetrics",
        vars: [
          {"projectId", "String"},
          {"environmentId", "String"},
          {"serviceId", "String"},
          {"startDate", "DateTime!"},
          {"endDate", "DateTime"},
          {"sampleRateSeconds", "Int"},
          {"groupBy", "[MetricTag!]"}
        ],
        select: [
          {"metrics",
           [
             projectId: {:var, "projectId"},
             environmentId: {:var, "environmentId"},
             serviceId: {:var, "serviceId"},
             startDate: {:var, "startDate"},
             endDate: {:var, "endDate"},
             sampleRateSeconds: {:var, "sampleRateSeconds"},
             groupBy: {:var, "groupBy"},
             measurements: [
               :CPU_USAGE,
               :CPU_LIMIT,
               :MEMORY_USAGE_GB,
               :MEMORY_LIMIT_GB,
               :NETWORK_RX_GB,
               :NETWORK_TX_GB,
               :EPHEMERAL_DISK_USAGE_GB
             ]
           ],
           [
             "measurement",
             {"tags", [], ["serviceId", "deploymentId", "deploymentInstanceId", "region"]},
             {"values", [], ["ts", "value"]}
           ]}
        ]
      },
      # 27 §7.1 volumes stream: the volume instances of an environment, then their usage and backups
      volumes: %{
        op: :query,
        name: "KetVolumes",
        vars: [{"environmentId", "String!"}],
        select: [
          {"environment", [id: {:var, "environmentId"}],
           [
             {"volumeInstances", [first: 100],
              [
                {"edges", [],
                 [
                   {"node", [],
                    [
                      "id",
                      "volumeId",
                      "serviceId",
                      "mountPath",
                      "currentSizeMB",
                      "sizeMB",
                      "region",
                      "state",
                      {"volume", [], ["id", "name"]}
                    ]}
                 ]}
              ]}
           ]}
        ]
      },
      volume_metrics: %{
        op: :query,
        name: "KetVolumeMetrics",
        vars: [
          {"projectId", "String"},
          {"environmentId", "String"},
          {"volumeId", "String"},
          {"startDate", "DateTime!"},
          {"endDate", "DateTime"},
          {"sampleRateSeconds", "Int"}
        ],
        select: [
          {"metrics",
           [
             projectId: {:var, "projectId"},
             environmentId: {:var, "environmentId"},
             volumeId: {:var, "volumeId"},
             startDate: {:var, "startDate"},
             endDate: {:var, "endDate"},
             sampleRateSeconds: {:var, "sampleRateSeconds"},
             measurements: [:DISK_USAGE_GB, :BACKUP_USAGE_GB],
             groupBy: [:VOLUME_ID]
           ],
           [
             "measurement",
             {"tags", [], ["volumeId", "serviceId"]},
             {"values", [], ["ts", "value"]}
           ]}
        ]
      },
      # 27 §7.1 HTTP metrics stream (preview API): requests by status and the duration quantiles of one service
      http_metrics: %{
        op: :query,
        name: "KetHttpMetrics",
        vars: [
          {"serviceId", "String!"},
          {"environmentId", "String!"},
          {"startDate", "DateTime!"},
          {"endDate", "DateTime!"},
          {"stepSeconds", "Int"}
        ],
        select: [
          {"httpMetricsGroupedByStatus",
           [
             serviceId: {:var, "serviceId"},
             environmentId: {:var, "environmentId"},
             startDate: {:var, "startDate"},
             endDate: {:var, "endDate"},
             stepSeconds: {:var, "stepSeconds"}
           ], ["statusCode", {"samples", [], ["ts", "value"]}]},
          {"httpDurationMetrics",
           [
             serviceId: {:var, "serviceId"},
             environmentId: {:var, "environmentId"},
             startDate: {:var, "startDate"},
             endDate: {:var, "endDate"},
             stepSeconds: {:var, "stepSeconds"}
           ], [{"samples", [], ["ts", "p50", "p90", "p95", "p99"]}]}
        ]
      },
      # 27 §10.2 edge enrichment (#567): HTTP logs of one deployment, by an `@requestId:` OR filter (kept traces), an
      # `@httpStatus:>=500` filter (edge-only errors) or none (the `all` mode), in a window or around an anchor
      http_logs: %{
        op: :query,
        name: "KetHttpLogs",
        vars: [
          {"deploymentId", "String!"},
          {"filter", "String"},
          {"limit", "Int"},
          {"anchorDate", "String"},
          {"afterDate", "String"},
          {"beforeDate", "String"},
          {"beforeLimit", "Int"},
          {"afterLimit", "Int"}
        ],
        select: [
          {"httpLogs",
           [
             deploymentId: {:var, "deploymentId"},
             filter: {:var, "filter"},
             limit: {:var, "limit"},
             anchorDate: {:var, "anchorDate"},
             afterDate: {:var, "afterDate"},
             beforeDate: {:var, "beforeDate"},
             beforeLimit: {:var, "beforeLimit"},
             afterLimit: {:var, "afterLimit"}
           ],
           ~w(requestId timestamp method path host httpStatus totalDuration upstreamRqDuration edgeRegion
              upstreamAddress upstreamErrors upstreamProto downstreamProto srcIp clientUa rxBytes txBytes
              responseDetails deploymentId deploymentInstanceId)}
        ]
      },
      # 27 §10.3: whether Railway tracing sees edge spans of a service
      tracing_status: %{
        op: :query,
        name: "KetTracingStatus",
        vars: [{"environmentId", "String!"}],
        select: [
          {"tracingStatus", [environmentId: {:var, "environmentId"}],
           ["serviceId", "lastEdgeSpanAt", "lastServiceSpanAt"]}
        ]
      },
      # 27 §10.3: the traces of a service in a window (which kept traces Railway also has, with an edge span)
      traces: %{
        op: :query,
        name: "KetTraces",
        vars: [
          {"environmentId", "String!"},
          {"serviceId", "String"},
          {"startDate", "String"},
          {"endDate", "String"},
          {"limit", "Int"}
        ],
        select: [
          {"traces",
           [
             environmentId: {:var, "environmentId"},
             serviceId: {:var, "serviceId"},
             startDate: {:var, "startDate"},
             endDate: {:var, "endDate"},
             limit: {:var, "limit"}
           ], ["traceId", "hasEdge", "startedAt"]}
        ]
      },
      # 27 §10.3: the spans of one trace (edge spans and spans of services Railway auto-instruments)
      trace: %{
        op: :query,
        name: "KetTrace",
        vars: [{"environmentId", "String!"}, {"traceId", "String!"}, {"maxSpans", "Int"}],
        select: [
          {"trace",
           [
             environmentId: {:var, "environmentId"},
             traceId: {:var, "traceId"},
             maxSpans: {:var, "maxSpans"}
           ],
           [
             "traceId",
             "spanId",
             "parentSpanId",
             "name",
             "kind",
             "component",
             "startedAt",
             "durationMs",
             "statusCode",
             "statusMessage",
             "spanAttributes",
             "resourceAttributes",
             {"events", [], ["name", "timestamp", "attributes"]},
             "serviceId",
             "serviceName",
             "deploymentId",
             "deploymentInstanceId"
           ]}
        ]
      },
      probe_usage: %{
        op: :query,
        name: "KetProbeUsage",
        vars: [{"projectId", "String!"}],
        select: [
          {"estimatedUsage", [projectId: {:var, "projectId"}, measurements: [:CPU_USAGE]],
           ["measurement"]}
        ]
      }
    }
  end

  @doc "The operation `name` (a `KeyError` for an unknown one: names are Ket's, never input)."
  @spec get(atom()) :: Ket.Railway.GQL.t()
  def get(name), do: Map.fetch!(all(), name)
end
