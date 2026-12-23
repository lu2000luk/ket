defmodule Ket.Cloudflare.Kind do
  @moduledoc """
  Kind `cloudflare` (28 §7): a scoped Cloudflare API token (vault, write-only) and the accounts it is used for.
  Destinations that receive Workers traces and logs work without an install; an install adds what needs Cloudflare's
  API. Capabilities: `otel_push_setup` (Ket sets the export up at Cloudflare, #581), `platform_metrics` (worker
  metrics, #585), `platform_edge` (edge data on request traces, #583), `platform_events` (deploys, #587),
  `otel_federated` and `otel_backfill` (Workers Logs, `Ket.Cloudflare.WorkersLogs`, #587).

  `config`: `token_kind` (`user` or `account`), `account_ids`, `zone_ids`, `env_id` (the Ket env that gets the
  data by default), and for worker metrics `workers`, `worker_envs`, `worker_error_ratios` (`Ket.Cloudflare.Workers`),
  `traffic_zones`, `budget_share` and `metrics_every_s` (`Ket.Cloudflare.Poller`). The Global API Key is refused on every write.

  `health/2` verifies the token every five minutes; three failures in a row mark the install `failing`. A token that
  ends within `KET_CLOUDFLARE_TOKEN_WARN_DAYS` shows `degraded`; a call Cloudflare's own limit held back changes nothing.
  It also reads Cloudflare's side of the destinations and workers Ket manages (`Ket.Cloudflare.Delivery.refresh/1`) and
  of its Logpush jobs (28 §9): one that was deleted, changed, fails or lost its export to a deploy shows `degraded` too.
  """
  @behaviour Ket.Integrations.Kind

  alias Ket.Cloudflare
  alias Ket.Cloudflare.{Delivery, LogpushJobs, TokenCheck, WorkersLogs}
  alias Ket.Error
  alias Ket.Integrations.Obs

  @impl true
  def meta,
    do: %{
      title: "Cloudflare",
      category: :observability,
      description:
        "Workers traces and logs, worker metrics, edge data on request traces and deploys, read with an API token.",
      docs: "docs/guides/cloudflare.md"
    }

  @impl true
  def config_schema do
    ids = fn title, max ->
      %{
        "type" => "array",
        "title" => title,
        "items" => %{"type" => "string", "maxLength" => 64},
        "maxItems" => max
      }
    end

    max_workers = Cloudflare.setting(:cloudflare_max_workers)

    %{
      "type" => "object",
      "properties" => %{
        "token" => %{
          "type" => "string",
          "title" => "API token",
          "writeOnly" => true,
          "minLength" => 8,
          "maxLength" => 512,
          "description" => "A scoped API token, not the Global API Key"
        },
        "token_kind" => %{
          "type" => "string",
          "title" => "Token kind",
          "enum" => ["user", "account"]
        },
        "account_ids" => ids.("Accounts", Cloudflare.max_accounts()),
        "zone_ids" => ids.("Zones", 200),
        "env_id" => %{
          "type" => "string",
          "title" => "Environment",
          "maxLength" => 64,
          "description" => "Where Cloudflare data goes unless a destination says otherwise"
        },
        "workers" => %{
          "type" => "array",
          "title" => "Tracked Workers",
          "items" => %{"type" => "string", "maxLength" => 300},
          "maxItems" => max_workers,
          "description" => "account id/script name; cloudflare_workers.track checks the name"
        },
        "worker_envs" => %{
          "type" => "object",
          "title" => "Environment per Worker",
          "maxProperties" => max_workers,
          "additionalProperties" => %{"type" => "string", "maxLength" => 64}
        },
        "worker_error_ratios" => %{
          "type" => "object",
          "title" => "Degraded above, per Worker",
          "maxProperties" => max_workers,
          "additionalProperties" => %{"type" => "number", "minimum" => 0, "maximum" => 1},
          "description" =>
            "The share of failed requests in 15 minutes that shows a Worker degraded"
        },
        "traffic_zones" => %{
          "type" => "array",
          "title" => "Zones with traffic metrics",
          "items" => %{"type" => "string", "maxLength" => 64},
          "maxItems" => Cloudflare.setting(:cloudflare_max_traffic_zones),
          "description" => "Zone ids; each costs one query per read"
        },
        "budget_share" => %{
          "type" => "number",
          "title" => "Share of the GraphQL limit",
          "minimum" => 0.05,
          "maximum" => 0.9,
          "default" => 0.3
        },
        "metrics_every_s" => %{
          "type" => "integer",
          "title" => "Read metrics every (s)",
          "minimum" => 300,
          "maximum" => 3600,
          "default" => 300
        }
      },
      "required" => ["token"]
    }
  end

  @impl true
  def capabilities,
    do:
      ~w(platform_metrics platform_edge platform_events otel_federated otel_backfill otel_push_setup)

  @doc "What the connection does with telemetry (`Ket.Integrations.Obs`): Workers Logs read on demand and imported."
  def matrix, do: WorkersLogs.matrix()

  @impl true
  def query(install, query, _opts), do: WorkersLogs.query(install, query)

  def backfill(install, page, _opts), do: WorkersLogs.page(install, page)

  @impl true
  def sync(install, %{kind: :backfill} = args, _opts), do: Obs.sync(__MODULE__, install, args)

  def sync(_install, _args, _opts),
    do:
      {:error,
       "Workers Logs are read when you search. To store them in Ket, start integrations.backfill with a from time " <>
         "in the last 7 days."}

  # a secret ref is resolved, and checked, when the install is used
  @impl true
  def validate(_config, creds) do
    token = creds["token"]

    case TokenCheck.clean(token) do
      {:ok, ^token} -> :ok
      {:ok, _} -> {:error, "Enter only the API token, without spaces or \"Bearer\"."}
      {:error, e} -> {:error, e.message}
    end
  end

  @impl true
  def test(install, _opts) do
    case TokenCheck.run(token(install), account_id: account(install)) do
      {:ok, check} -> {:ok, Jason.decode!(Jason.encode!(check))}
      {:error, e} -> {:error, e.message}
    end
  end

  @impl true
  def health(install, _opts) do
    with {:ok, token} <- TokenCheck.clean(token(install)),
         {:ok, v} <- TokenCheck.verify(token, account(install)) do
      # read even when the token is about to end: the destinations' health is the freshest thing known then
      wrong = Delivery.refresh(install) ++ logpush(install)
      with :ok <- expiring(v.expires_at), do: degraded(wrong)
    else
      {:error, %Error{code: :rate_limited}} -> :skip
      {:error, e} -> {:error, e.message}
    end
  end

  defp logpush(install) do
    case LogpushJobs.refresh(install) do
      :ok -> []
      {:degraded, why} -> [why]
    end
  end

  defp degraded([]), do: :ok
  defp degraded([one]), do: {:degraded, one}
  defp degraded([one | more]), do: {:degraded, "#{one} (and #{length(more)} more)"}

  defp expiring(at) do
    with true <- is_binary(at),
         {:ok, at, _} <- DateTime.from_iso8601(at),
         true <-
           DateTime.diff(at, DateTime.utc_now(), :day) <=
             Cloudflare.setting(:cloudflare_token_warn_days) do
      {:degraded,
       "The API token expires on #{DateTime.to_date(at)}. Create a new one at Cloudflare and replace it here."}
    else
      _ -> :ok
    end
  end

  defp token(install), do: install.credentials["token"] || ""

  defp account(%{config: %{"token_kind" => "account", "account_ids" => [id | _]}}), do: id
  defp account(_install), do: nil
end
