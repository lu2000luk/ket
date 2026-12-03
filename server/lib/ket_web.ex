defmodule KetWeb do
  @moduledoc """
  Transport: endpoints, routers, controllers, channels, plugs.
  """
  use Boundary,
    deps: [
      Ket.Accounts,
      Ket.Actor,
      Ket.Audit,
      Ket.Authz,
      Ket.Backups,
      Ket.Cluster,
      Ket.Compliance,
      Ket.Computed,
      Ket.Config,
      Ket.Crashes,
      Ket.Error,
      Ket.Feedback,
      Ket.Flags,
      Ket.Git,
      Ket.Health,
      Ket.Idempotency,
      Ket.ID,
      Ket.Icons,
      Ket.Ingest,
      Ket.Insights,
      Ket.Integrations,
      Ket.AI,
      Ket.Keys,
      Ket.MCP,
      Ket.OAuth,
      Ket.Ops,
      Ket.Revenue,
      Ket.Roles,
      Ket.Scripts,
      Ket.Shard,
      Ket.Storage,
      Ket.Tenancy,
      Ket.Telemetry,
      Ket.UserKV,
      Ket.Webhooks
    ],
    exports: [Admin, PathDispatch]
end
