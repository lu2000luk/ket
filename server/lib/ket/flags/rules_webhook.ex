defmodule Ket.Flags.RulesWebhook do
  @moduledoc """
  The rules webhook (05 §6.5): after every flag change of an environment, the outbound webhook endpoints subscribed
  to `flags.rules_changed` get the SDK rule payload (05 §4.3, what `GET /f/v1/rules` serves), so an edge
  deployment can push it into its own KV and its isolates start without fetching from Ket.

  `Ket.Flags.Store` inserts one job per change in the change's transaction when an endpoint subscribes (no endpoint:
  no job); the job is unique per env while scheduled (1 s), so a burst of edits sends one delivery with the newest
  rules (the job reads them when it runs, and re-checks the subscription). Delivery, signing (Standard Webhooks
  `webhook-signature`), retries and the delivery log are `Ket.Webhooks`'; `@ket/js/edge`'s
  `handleRulesWebhook` verifies and stores it in the edge client's cache format.

  `data.object`: `{env_id, version, etag, payload}`; `etag` is the quoted `ETag` `/f/v1/rules` sends for the same
  payload. Above 256 KiB of JSON (`config :ket, #{inspect(__MODULE__)}, max_payload:`) the payload is left out (`payload: null, payload_omitted: true`): the
  receiver fetches `/f/v1/rules` instead.
  """
  use Oban.Worker,
    queue: :webhooks,
    max_attempts: 5,
    unique: [period: :infinity, keys: [:env_id], states: [:scheduled, :available]]

  alias Ket.{Actor, Tenancy, Webhooks}
  alias Ket.Flags.{Payload, Store}

  @type_id "flags.rules_changed"
  @max_payload 262_144
  @system %Actor{kind: :system, id: "flags.rules"}

  @doc "Queues the webhook of `env_id` when an endpoint subscribes to it (call inside the change's transaction)."
  @spec enqueue(String.t()) :: :ok
  def enqueue(env_id) do
    with {:ok, _env} <- subscribed(env_id),
         do: {:ok, _} = Oban.insert(new(%{env_id: env_id}, schedule_in: 1))

    :ok
  end

  @impl true
  def perform(%Oban.Job{args: %{"env_id" => env_id}}) do
    with {:ok, env} <- subscribed(env_id),
         do: Webhooks.enqueue(@type_id, env.id, @system, object(env))

    # a deleted environment, or nobody subscribed any more
    :ok
  end

  defp subscribed(env_id) do
    with %{} = env <- Tenancy.get_environment(env_id),
         %{} = project <- Tenancy.get_project(env.project_id),
         [_ | _] <- Webhooks.subscribed(project.org_id, env.id, @type_id),
         do: {:ok, env}
  end

  @doc "The `data.object` for `env` now (also the catalog's shape)."
  @spec object(map()) :: map()
  def object(env) do
    sdk = Payload.build(Store.list_for_payload(env.id), env: env.id, version: env.config_version)
    max = Application.get_env(:ket, __MODULE__, [])[:max_payload] || @max_payload
    small? = byte_size(Jason.encode!(sdk.payload)) <= max

    %{
      env_id: env.id,
      version: env.config_version,
      etag: ~s("#{sdk.etag}"),
      payload: if(small?, do: sdk.payload),
      payload_omitted: not small?
    }
  end
end
