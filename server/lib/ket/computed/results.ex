defmodule Ket.Computed.Results do
  @moduledoc """
  Per-node cache of read-through compute results (`GET /c/v1/compute/{key}`, 03 §6.2 `computed.compute`), Cachex
  `:ket_compute`: `{value, fresh_until_ms}` per caller-chosen key (the edge uses `{env_id, key, app_user_id | nil,
  params}`), kept #{div(3_600_000, 60_000)} min past freshness so a failed recompute can serve it stale. At most
  #{100_000} entries (least recently written pruned).

  Negative caching: a compute with no defined result (`{:none, ttl_ms}`) is remembered as such for `ttl_ms`, so a
  key nobody computes does not invoke the hook on every request; it is never served stale.

  Singleflight: concurrent misses of one key run one compute through the Cachex courier; the others wait for its
  outcome. Errors reach every waiter and are not stored. Across nodes the edge routes each key's compute to one
  owner node (`KetWeb.Edge.Compute`), so the courier of that node is the cluster-wide singleflight.
  """
  import Cachex.Spec, only: [hook: 1]

  alias Ket.Error

  @cache :ket_compute
  @stale_ms 3_600_000
  @max_entries 100_000

  @doc false
  def child_spec(_),
    do:
      Supervisor.child_spec(
        {Cachex,
         [@cache, [hooks: [hook(module: Cachex.Limit.Scheduled, args: {@max_entries, [], []})]]]},
        id: @cache
      )

  @doc """
  The fresh value of `key`, else `fun.()` run once for every concurrent caller. `fun` returns `{:ok, value, ttl_ms}`
  (kept), `{:none, ttl_ms}` (no result, kept as such) or `{:error, %Ket.Error{}}`; on an error a stale value is
  served when one is kept. `{:ok, value, fresh_until_ms, stale?}` (system time), `{:none, fresh_until_ms}` or the
  error.
  """
  @spec fetch(term(), (-> {:ok, term(), pos_integer()}
                          | {:none, pos_integer()}
                          | {:error, Error.t()})) ::
          {:ok, term(), integer(), boolean()} | {:none, integer()} | {:error, Error.t()}
  def fetch(key, fun) do
    now = System.system_time(:millisecond)

    case Cachex.get(@cache, key) do
      {:ok, {:none, until}} when until > now -> {:none, until}
      {:ok, {value, until}} when until > now -> {:ok, value, until, false}
      {:ok, {:none, _}} -> flight(key, fun)
      {:ok, stale} -> key |> flight(fun) |> stale_or(stale)
    end
  end

  @doc "Drops the kept result of `key` (the next read computes again)."
  def forget(key) do
    {:ok, _} = Cachex.del(@cache, key)
    :ok
  end

  defp flight(key, fun) do
    case Cachex.fetch(@cache, {:flight, key}, fn -> {:ignore, compute(key, fun)} end) do
      {:ignore, out} -> out
      # the compute raised or exited: its waiters get this
      {:error, _} -> {:error, Error.new(:compute_failed, "the compute failed")}
    end
  end

  defp compute(key, fun) do
    case fun.() do
      {:ok, value, ttl_ms} ->
        until = System.system_time(:millisecond) + ttl_ms
        {:ok, true} = Cachex.put(@cache, key, {value, until}, expire: ttl_ms + @stale_ms)
        {:ok, value, until, false}

      {:none, ttl_ms} ->
        until = System.system_time(:millisecond) + ttl_ms
        {:ok, true} = Cachex.put(@cache, key, {:none, until}, expire: ttl_ms)
        {:none, until}

      error ->
        error
    end
  end

  defp stale_or({:error, _}, {value, until}), do: {:ok, value, until, true}
  defp stale_or(out, _stale), do: out
end
