defmodule Ket.Messaging.Sync.Destination do
  @moduledoc """
  The behaviour of a CRM sync destination adapter (05 §14.3). The engine (`Ket.Messaging.Sync.Engine`) calls
  `connect/2` once per run, `ensure_schema/2` (custom fields, the list or tag, on every run: idempotent), then
  writes in the adapter's `batch_size/0`:

    * `upsert/3`: adds and updates. Each record is `%{user_id, match, props, remote_id, ket_created, op}` with `op`
      `:add` or `:update`; in `property` mode `props` already holds the membership field (`true`).
    * `membership/4` with `:add` (after an accepted add, `list` and `tag` modes) or `:remove` (leaving the cohort
      with `on_exit: unset`, any mode: the property becomes `false`, the record leaves the list or loses the tag).
    * `remove/3`: deletes the remote records (`on_exit: delete` and DSR erasure, records Ket created only).

  Every write returns `%{user_id => {:ok, remote_id, created?} | {:error, message}}`; a user missing from the map
  failed. Only accepted records change the sync's state; the others are retried on the next run. `test/1` checks
  the credentials with one harmless read (`sync_destinations.test`). Messages never carry credentials.
  """

  alias Ket.Messaging.Sync.{AudienceSync, SyncDestination}

  @type ctx :: map()
  @type sync_record :: %{
          user_id: String.t(),
          match: String.t() | nil,
          props: map(),
          remote_id: String.t() | nil,
          ket_created: boolean(),
          op: :add | :update | :unset | :delete
        }
  @type results :: %{String.t() => {:ok, String.t() | nil, boolean()} | {:error, String.t()}}

  @callback validate(config :: map(), secrets :: map()) :: :ok | {:error, String.t()}
  @callback modes() :: [String.t()]
  @callback batch_size() :: pos_integer()
  @callback default_rate() :: number()
  @callback connect(SyncDestination.t(), secrets :: map()) :: {:ok, ctx()} | {:error, String.t()}
  @callback test(ctx()) :: {:ok, map()} | {:error, String.t()}
  @callback ensure_schema(ctx(), AudienceSync.t()) ::
              {:ok, String.t() | nil} | {:error, String.t()}
  @callback upsert(ctx(), AudienceSync.t(), [sync_record()]) :: results()
  @callback remove(ctx(), AudienceSync.t(), [sync_record()]) :: results()
  @callback membership(ctx(), AudienceSync.t(), :add | :remove, [sync_record()]) :: results()

  @adapters %{
    webhook: Ket.Messaging.Sync.Destinations.Webhook,
    hubspot: Ket.Messaging.Sync.Destinations.HubSpot,
    salesforce: Ket.Messaging.Sync.Destinations.Salesforce,
    intercom: Ket.Messaging.Sync.Destinations.Intercom,
    twenty: Ket.Messaging.Sync.Destinations.Twenty
  }

  @doc "The adapter module of a destination kind."
  @spec adapter(atom()) :: module()
  def adapter(kind), do: Map.fetch!(@adapters, kind)

  @doc "Every record failed with `message`."
  @spec fail_all([sync_record()], String.t()) :: results()
  def fail_all(records, message), do: Map.new(records, &{&1.user_id, {:error, message}})

  @doc "Every record accepted, keeping its remote id."
  @spec ok_all([sync_record()]) :: results()
  def ok_all(records), do: Map.new(records, &{&1.user_id, {:ok, &1.remote_id, false}})

  @doc "The base URL of `config` (trailing slashes cut) or `default`."
  @spec base_url(map(), String.t()) :: String.t()
  def base_url(config, default), do: String.trim_trailing(config["base_url"] || default, "/")

  @doc "Checks an optional `base_url` and `rate_per_s` of a config."
  @spec check_common(map()) :: :ok | {:error, String.t()}
  def check_common(config) do
    cond do
      not is_map(config) ->
        {:error, "config must be an object"}

      config["base_url"] != nil and not url?(config["base_url"]) ->
        {:error, "config.base_url must be an http(s) URL"}

      config["rate_per_s"] != nil and
          not (is_number(config["rate_per_s"]) and config["rate_per_s"] > 0 and
                   config["rate_per_s"] <= 1000) ->
        {:error, "config.rate_per_s must be a number in (0, 1000]"}

      true ->
        :ok
    end
  end

  @doc "Whether `v` is an http(s) URL with a host, at most 1024 bytes."
  @spec url?(term()) :: boolean()
  def url?(v) when is_binary(v) and byte_size(v) <= 1024 do
    match?(
      %URI{scheme: s, host: h} when s in ["http", "https"] and is_binary(h) and h != "",
      URI.parse(v)
    )
  end

  def url?(_v), do: false

  @doc "`{:error, msg}` unless every key of `keys` is a non-empty string in `secrets`."
  @spec require_secrets(map(), [String.t()]) :: :ok | {:error, String.t()}
  def require_secrets(secrets, keys) do
    case Enum.reject(keys, &(is_binary(secrets[&1]) and secrets[&1] != "")) do
      [] -> :ok
      missing -> {:error, "secrets needs #{Enum.join(missing, ", ")}"}
    end
  end
end
