defmodule Ket.Cloudflare do
  @moduledoc """
  Cloudflare (R-47, plan 28): Ket as an OTLP destination of Workers Observability, and the `cloudflare` integration
  kind that holds an API token.

  - **Destinations** (#580, 28 Part A): `Ket.Cloudflare.Destinations` keeps one row and one bound `ket_sk_` key per
    signal; `Ket.Cloudflare.Otel` authenticates that key on `/otlp/v1/traces | logs`, dedupes resent requests, maps
    Cloudflare's attributes and applies the destination's limit and sampling. No install or Cloudflare token needed.
  - **Connection** (#579, 28 §7–§8.3): `Ket.Cloudflare.Kind`, the API client (`Client`: bearer API tokens only), the
    token check (`TokenCheck`) and `connect/4`, which stores a checked token as an install of the org.

  - **Logpush** (#582, 28 Part C): `Ket.Cloudflare.LogpushJobs` keeps one row and one bound key per job and writes jobs
    through the API; `Ket.Cloudflare.Logpush` stores what arrives on `/logpush/v1/<dataset>` (`KetWeb.Logpush`).
  - **API mode** (#581, 28 §8.4, §9): `Ket.Cloudflare.Remote` makes, adopts, rotates and deletes destinations at
    Cloudflare, `WorkerExports` turns the export of workers on and off and sees a deploy that removed it, both on
    `Api`; `Delivery` tells a destination's health from both sides.
  - **Worker metrics** (#585, 28 §15): `Ket.Cloudflare.Poller` reads the tracked workers' and zones' analytics
    (`Workers`, `Queries`) into KRM series (`Mapping`) on platform monitors (`Monitors`); `Events` counts the
    exceptions and security events Cloudflare delivered, for the alert metrics.
  - **Requests** (#583, 28 §13-§14): `Ket.Cloudflare.Edge` answers Cloudflare's side of one request by ray id (the HTTP
    row, firewall events, the Worker's run); `Ket.Traces.Workers` joins Worker spans to request traces.
  - **Scripts and hooks** (#586, 28 §18): `Ket.Cloudflare.Script` answers `utils.cloudflare`; `Hooks` fires
    `cloudflare.workerException` (`Exceptions`, which also makes crashes of them), `.deployChanged` (`Deploys`, with a
    chart annotation) and `.deliveryChanged` (`DeliveryWatch`).
  - **Extras** (#587, 28 §19): `TailWorker` uploads and attaches the Tail Worker; `WorkersLogs` reads Workers Logs for
    federated searches and the backfill; `ZoneTracing` joins a zone's traces with the origin's; `Crons` finds missed
    runs, `Queues` and `Usage` read queues and the month's usage for the poller. AI Gateway and Zaraz events are
    Logpush datasets (`Logpush.Mapper`).
  """
  use Boundary,
    deps: [
      Ket.Analytics,
      Ket.Annotations,
      Ket.Audit,
      Ket.Compliance,
      Ket.Config,
      Ket.Egress,
      Ket.Error,
      Ket.ID,
      Ket.Ingest,
      Ket.Integrations,
      Ket.Keys,
      Ket.Krm,
      Ket.Obs.Query,
      Ket.Otel,
      Ket.Proxy,
      Ket.Railway,
      Ket.Repo,
      Ket.Scripts,
      Ket.Tenancy,
      Ket.Trace,
      Ket.Traces,
      Ket.Types.JSON,
      Ket.Wire
    ],
    exports: [
      Client,
      Crons,
      Delivery,
      DeliveryWatch,
      Deploys,
      Destination,
      Destinations,
      Edge,
      Events,
      Exceptions,
      Hooks,
      Kind,
      Logpush,
      Logpush.Datasets,
      Logpush.Mapper,
      LogpushJob,
      LogpushJobs,
      Mapping,
      Monitors,
      Otel,
      Poller,
      Queries,
      Queues,
      Remote,
      Script,
      TailWorker,
      TokenCheck,
      Usage,
      WorkerExports,
      Workers,
      WorkersLogs,
      ZoneTracing
    ]

  import Ecto.Query, only: [from: 2]

  alias Ket.Cloudflare.{Client, Poller, State, TokenCheck, Valkey}
  alias Ket.{Error, Integrations, Repo}
  alias Ket.Integrations.Integration

  @doc "Supervised children: the ETS tables and counter flush, and the Valkey connection when `KET_VALKEY_URL` is set."
  @spec child_specs() :: [Supervisor.child_spec() | module()]
  def child_specs, do: [State | if(Valkey.url(), do: [Valkey], else: [])]

  @doc "This context's `Ket.Jobs` contribution: the worker metrics poller, each minute."
  def jobs, do: [crontab: [Poller.cron()]]

  @doc "The value of config key `key` (`Ket.Config`: env var, instance setting or default)."
  @spec setting(atom()) :: term()
  def setting(key) do
    case Keyword.get(Application.get_env(:ket, :boot, []), key) do
      nil -> Ket.Config.default(key)
      value -> value
    end
  end

  @doc "The most accounts one install may use (`KET_CLOUDFLARE_MAX_ACCOUNTS`)."
  @spec max_accounts() :: pos_integer()
  def max_accounts, do: setting(:cloudflare_max_accounts)

  @doc """
  Stores a checked token (`TokenCheck.run/2`) as a `cloudflare` install of `target`'s org, or replaces the token of
  install `attrs.id`. `attrs`: `token`, `name` (default `cloudflare`), `account_ids` (default every account the token
  reaches), `env_id` (the Ket env Cloudflare data goes to by default), `id`. A replacement token must reach the
  accounts the install uses. `{:ok, install, changes}`.
  """
  @spec connect(map(), map(), map(), String.t()) ::
          {:ok, Integration.t(), map()} | {:error, Error.t() | Ecto.Changeset.t()}
  def connect(target, %{id: id} = attrs, check, _created_by) when is_binary(id) do
    target = %{org_id: target.org_id}

    with {:ok, token} <- TokenCheck.clean(attrs.token),
         {:ok, i} <- install(target, id),
         ids = attrs[:account_ids] || i.config["account_ids"],
         {:ok, ids} <- accounts(ids, check),
         :ok <- own_env(attrs[:env_id], target.org_id) do
      config = %{"token_kind" => check.kind, "account_ids" => ids}
      config = if attrs[:env_id], do: Map.put(config, "env_id", attrs[:env_id]), else: config

      Integrations.update(target, i.id, %{
        config: config,
        credentials: %{"token" => token}
      })
    end
  end

  def connect(target, attrs, check, created_by) do
    target = %{org_id: target.org_id}

    with {:ok, token} <- TokenCheck.clean(attrs.token),
         :ok <- room(target.org_id),
         {:ok, ids} <- accounts(attrs[:account_ids], check),
         :ok <- own_env(attrs[:env_id], target.org_id),
         config = %{
           "token_kind" => check.kind,
           "account_ids" => ids,
           "env_id" => attrs[:env_id]
         },
         {:ok, i, _} <-
           Integrations.create(
             target,
             %{
               kind: "cloudflare",
               name: attrs[:name] || "cloudflare",
               config: config,
               credentials: %{"token" => token}
             },
             created_by
           ) do
      {:ok, i, %{kind: [nil, i.kind], name: [nil, i.name], config: [nil, i.config]}}
    end
  end

  defp room(org_id) do
    max = setting(:cloudflare_max_installs)

    n =
      Repo.aggregate(
        from(i in Integration,
          where: i.org_id == ^org_id and i.kind == "cloudflare" and is_nil(i.deleted_at)
        ),
        :count
      )

    if n < max,
      do: :ok,
      else:
        {:error,
         Error.new(
           :conflict,
           "This organization already has #{n} Cloudflare connections, the most KET_CLOUDFLARE_MAX_INSTALLS " <>
             "allows. Remove one, or raise the limit.",
           %{reason: "max_installs", limit: max}
         )}
  end

  # nil = every account the token reaches; a list must be within them
  defp accounts(ids, check) do
    reach = Enum.map(check.accounts, & &1.id)
    ids = if ids in [nil, []], do: reach, else: Enum.uniq(ids)
    max = max_accounts()

    cond do
      ids -- reach != [] ->
        invalid(
          "account_not_visible",
          "This token does not reach account #{Enum.join(ids -- reach, ", ")}. Add the account to the token's " <>
            "account resources at Cloudflare, or leave it out."
        )

      length(ids) > max ->
        invalid(
          "too_many_accounts",
          "That is #{length(ids)} accounts; one connection uses at most #{max}. Name the accounts to use in " <>
            "account_ids, or raise KET_CLOUDFLARE_MAX_ACCOUNTS."
        )

      true ->
        {:ok, ids}
    end
  end

  @doc "`:ok` when `env_id` (nil: none given) is an environment of org `org_id`."
  @spec own_env(String.t() | nil, String.t()) :: :ok | {:error, Error.t()}
  def own_env(nil, _org_id), do: :ok

  def own_env(env_id, org_id) do
    with %{project_id: pid} <- Ket.Tenancy.get_environment(env_id),
         %{org_id: ^org_id} <- Ket.Tenancy.get_project(pid) do
      :ok
    else
      _ -> invalid("unknown_env", "env_id is not an environment of this organization.")
    end
  end

  defp invalid(reason, message),
    do: {:error, Error.new(:invalid_input, message, %{reason: reason})}

  @doc "The `cloudflare` install `ref` (id or name) visible from `target`."
  @spec install(map(), String.t()) :: {:ok, Integration.t()} | {:error, Error.t()}
  def install(target, ref) do
    case Integrations.get(target, ref) do
      {:ok, %{kind: "cloudflare"} = i} ->
        {:ok, i}

      {:ok, i} ->
        invalid("wrong_kind", "#{i.name} is a #{i.kind} integration, not a cloudflare one.")

      error ->
        error
    end
  end

  @doc "What `cloudflare.status` shows of an install: health, reach and the token's API limits, never the token."
  @spec connection_view(Integration.t()) :: map()
  def connection_view(%Integration{} = i) do
    %{
      id: i.id,
      name: i.name,
      org_id: i.org_id,
      project_id: i.project_id,
      status: to_string(i.status),
      failures: i.failures,
      last_error: i.last_error,
      last_check_at: i.last_check_at,
      enabled: i.enabled,
      token_set: "token" in Integrations.credential_keys(i),
      token_kind: i.config["token_kind"],
      account_ids: i.config["account_ids"] || [],
      env_id: i.config["env_id"],
      rate_limit: rate_limit(i)
    }
  end

  defp rate_limit(i) do
    with {:ok, %{credentials: %{"token" => token}}} <- Integrations.resolved(i, i.env_id),
         %{} = limits <- Client.limits(token) do
      limits
    else
      _ -> nil
    end
  end
end
