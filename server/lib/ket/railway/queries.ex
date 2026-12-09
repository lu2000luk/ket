defmodule Ket.Railway.Queries do
  @moduledoc """
  Every GraphQL operation Ket sends to Railway (27 §25), as `Ket.Railway.GQL` data, by name. The schema guard test
  validates each one against the snapshot and the health check fingerprints them, so a later row adds its
  operations here (#564 metrics and instances, #567 HTTP logs, #571 scale, …) and they are covered at once.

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
      # 27 §13: "restart replicas now" restarts the latest deployment of Ket's service
      latest_deployment: %{
        op: :query,
        name: "KetLatestDeployment",
        vars: [{"environmentId", "String!"}, {"serviceId", "String!"}],
        select: [
          {"serviceInstance",
           [environmentId: {:var, "environmentId"}, serviceId: {:var, "serviceId"}],
           ["id", {"latestDeployment", [], ["id", "status"]}]}
        ]
      },
      deployment_restart: %{
        op: :mutation,
        name: "KetDeploymentRestart",
        vars: [{"id", "String!"}],
        select: [{"deploymentRestart", [id: {:var, "id"}], []}]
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
