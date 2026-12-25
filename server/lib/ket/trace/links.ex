defmodule Ket.Trace.Links do
  @moduledoc """
  The link registry of request traces (13 §15.5): one entry per subsystem record a span may point at, with the id
  prefix, the permission that opens it, the dashboard route (env-relative, `{id}` / `{parent}` filled in) and where
  the record points back at the request. `Ket.Trace.link/3` refuses a kind that is not here; `Ket.Traces.Links`
  resolves links for a caller (only what its permissions open).

  A new subsystem with its own record view adds its kind here with the handler that sets it.
  """

  @kinds %{
    "ai_request" => %{
      prefix: "air",
      permission: "ai:read",
      route: "/ai/requests/{id}",
      reverse: "the AI request's id is the req_ id's value (air_)"
    },
    "script_invocation" => %{
      prefix: "inv",
      parent: "scr",
      permission: "scripts:read",
      route: "/scripts/{parent}/invocations?inv={id}",
      reverse: "script_invocations.request_id"
    },
    "agent_run" => %{
      prefix: "agr",
      permission: "agent:read",
      route: "/agent/runs/{id}",
      reverse: "agent_runs.request_id"
    },
    "crash" => %{
      prefix: nil,
      permission: "crashes:read",
      route: "/crashes/{id}",
      reverse: "the occurrence's ket.request_id tag"
    },
    "webhook_delivery" => %{
      prefix: "wdl",
      parent: "whk",
      permission: "pipelines:read",
      route: "/webhooks/{parent}?delivery={id}",
      reverse: "webhook_deliveries.request_id"
    },
    "flag_explain" => %{
      prefix: nil,
      permission: "flags:read",
      route: "/flags/{id}/explain",
      reverse: "the explain view's ?from=req_ back link"
    },
    "job" => %{
      prefix: nil,
      permission: "jobs:read",
      route: "/jobs?job={id}",
      reverse: "the job's args.request_id"
    },
    "event_batch" => %{
      prefix: "req",
      permission: "events:read",
      route: "/events/explore?request={id}",
      reverse: "the event drawer's Find request"
    },
    "journey_enrollment" => %{
      prefix: "enr",
      permission: "messaging:read",
      route: "/messaging/journeys/{parent}?enrollment={id}",
      reverse: "journey_enrollments.request_id"
    },
    "message_delivery" => %{
      prefix: "dlv",
      permission: "messaging:read",
      route: "/messaging/deliveries/{id}",
      reverse: "message_deliveries.request_id"
    },
    "customer_trace" => %{
      prefix: nil,
      permission: "analytics:read",
      route: "/traces/{id}",
      reverse: "the customer trace shows Ket's spans"
    },
    "cloudflare_ray" => %{
      prefix: nil,
      permission: "analytics:read",
      route: "/requests?edge={id}",
      reverse: "the edge row's request_id"
    }
  }

  @doc "Every registered kind."
  @spec kinds() :: [String.t()]
  def kinds, do: @kinds |> Map.keys() |> Enum.sort()

  @doc "The registry entry of `kind` (`prefix`, `permission`, `route`, `reverse`, optional `parent`), or nil."
  @spec get(String.t()) :: map() | nil
  def get(kind), do: Map.get(@kinds, kind)

  @doc "True when `kind` is registered."
  @spec known?(term()) :: boolean()
  def known?(kind), do: is_map_key(@kinds, kind)

  @doc "Raises `ArgumentError` for a kind the registry does not know."
  @spec check!(term()) :: :ok
  def check!(kind) do
    if known?(kind),
      do: :ok,
      else: raise(ArgumentError, "unknown trace link kind #{inspect(kind)}")
  end

  @doc "The env-relative dashboard path of a record (`id`, optional `parent`), or nil for an unknown kind."
  @spec href(String.t(), String.t(), String.t() | nil) :: String.t() | nil
  def href(kind, id, parent \\ nil) do
    case get(kind) do
      nil ->
        nil

      %{route: route} ->
        route
        |> String.replace("{id}", URI.encode_www_form(id))
        |> String.replace("{parent}", URI.encode_www_form(parent || ""))
    end
  end
end
