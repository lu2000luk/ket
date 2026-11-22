defmodule Ket.AI.Budgets.Global do
  @moduledoc """
  Cluster-wide rpm/tpm for rate limits marked `global` (04 §10.3): one GCRA step per check in Valkey (a Lua script,
  one round trip, the server's clock), when `KET_VALKEY_URL` is set. Without it, or when Valkey does not answer in
  `timeout_ms` (50), the limit falls back to this node's share (`Ket.AI.Budgets`): a Valkey outage never blocks AI
  traffic. Concurrency limits stay per node.
  """

  @name __MODULE__
  # GCRA over a 60 s period: ARGV limit per minute, cost; returns {allowed, retry_after_ms}
  @script """
  local t = redis.call('TIME')
  local now = tonumber(t[1]) * 1000 + math.floor(tonumber(t[2]) / 1000)
  local limit = tonumber(ARGV[1])
  local cost = tonumber(ARGV[2])
  local interval = 60000 / limit
  local tat = tonumber(redis.call('GET', KEYS[1]) or now)
  if tat < now then tat = now end
  local new_tat = tat + cost * interval
  local allow_at = new_tat - 60000
  if allow_at > now then return {0, math.ceil(allow_at - now)} end
  redis.call('SET', KEYS[1], tostring(new_tat), 'PX', math.max(1, math.ceil(new_tat - now)))
  return {1, 0}
  """

  # moves a key's GCRA state by `delta` tokens (negative refunds); a missing key stays missing
  @adjust """
  local t = redis.call('TIME')
  local now = tonumber(t[1]) * 1000 + math.floor(tonumber(t[2]) / 1000)
  local tat = tonumber(redis.call('GET', KEYS[1]))
  if not tat then return 0 end
  local new_tat = tat + tonumber(ARGV[2]) * 60000 / tonumber(ARGV[1])
  if new_tat <= now then
    redis.call('DEL', KEYS[1])
  else
    redis.call('SET', KEYS[1], tostring(new_tat), 'PX', math.max(1, math.ceil(new_tat - now)))
  end
  return 1
  """

  @doc "The Valkey URL (`KET_VALKEY_URL`, or `config :ket, #{inspect(__MODULE__)}, url:`), nil when unset."
  @spec url() :: String.t() | nil
  def url,
    do:
      Keyword.get(Application.get_env(:ket, __MODULE__, []), :url) ||
        Keyword.get(Application.get_env(:ket, :boot, []), :valkey_url)

  @doc false
  def child_spec(_) do
    uri =
      case url() do
        "valkey://" <> rest -> "redis://" <> rest
        "valkeys://" <> rest -> "rediss://" <> rest
        u -> u
      end

    Supervisor.child_spec({Redix, {uri, [name: @name, sync_connect: false]}}, id: __MODULE__)
  end

  @doc "Whether the Valkey connection runs on this node."
  @spec enabled?() :: boolean()
  def enabled?, do: Process.whereis(@name) != nil

  @doc "Takes `cost` from the minute limit `limit` under `key`: `:ok`, `{:limited, retry_after_ms}` or `:unavailable`."
  @spec take(String.t(), pos_integer(), non_neg_integer()) ::
          :ok | {:limited, non_neg_integer()} | :unavailable
  def take(key, limit, cost) do
    timeout = Keyword.get(Application.get_env(:ket, __MODULE__, []), :timeout_ms, 50)

    case Redix.command(@name, ["EVAL", @script, "1", key, limit, cost], timeout: timeout) do
      {:ok, [1, _]} -> :ok
      {:ok, [0, ms]} when is_integer(ms) -> {:limited, ms}
      _ -> :unavailable
    end
  catch
    :exit, _ -> :unavailable
  end

  @doc """
  Moves `key` (minute limit `limit`) by `delta`: a refund (negative) for a rejected request, or the correction from
  the estimate to the real tokens. Best effort: a Valkey outage leaves the charge until it decays.
  """
  @spec adjust(String.t(), pos_integer(), integer()) :: :ok
  def adjust(_key, _limit, 0), do: :ok

  def adjust(key, limit, delta) do
    timeout = Keyword.get(Application.get_env(:ket, __MODULE__, []), :timeout_ms, 50)
    _ = Redix.command(@name, ["EVAL", @adjust, "1", key, limit, delta], timeout: timeout)
    :ok
  catch
    :exit, _ -> :ok
  end
end
