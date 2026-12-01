defmodule Ket.Scripts.Dispatch.Stats do
  @moduledoc """
  Per-hook metrics of a `scripts` node (03 §14.2), ETS `:ket_dispatch_stats`, updated by every dispatch record:

    * `{{:count, env_id, hook_id, status}, n}`: invocations per status (`script_invocations.status`);
    * `{{:p50, deployment_id, hook_id}, p50_us, samples}`: a streaming median of successful invocation durations
      (frugal median: each sample moves the estimate one step towards itself, the step 1/16 of the estimate, at
      least 100 µs), which rule 6 of 03 §6.2 uses: no invocation when `remaining < 2 ms + p50(hook)`.

    * `{{:cache, env_id, hook_id, outcome}, n}`: hook output cache lookups (03 §6.4, `hit`, `miss`, `bypass`).

  `snapshot/1` reads one environment's rows; `Ket.Scripts.Dispatch.stats/1` merges them over the scripts nodes.
  Counters live as long as the node (no window): a dashboard rate is the difference of two reads.
  """

  @table :ket_dispatch_stats
  @min_step_us 100

  def create do
    if :ets.whereis(@table) == :undefined,
      do: :ets.new(@table, [:set, :public, :named_table, write_concurrency: true])
  end

  @doc "Counts one invocation; a successful one also feeds the p50 of `{deployment_id, hook}`."
  def record(env_id, hook, deployment_id, status, us) do
    key = {:count, env_id, hook, status}
    :ets.update_counter(@table, key, 1, {key, 0})
    if status == :ok and us > 0, do: sample({:p50, deployment_id, hook}, us)
    :ok
  rescue
    ArgumentError -> :ok
  end

  @doc "Counts one hook output cache lookup (03 §6.4): `outcome` is `:hit`, `:miss` or `:bypass`."
  def record_cache(env_id, hook, outcome) do
    key = {:cache, env_id, hook, outcome}
    :ets.update_counter(@table, key, 1, {key, 0})
    :ok
  rescue
    ArgumentError -> :ok
  end

  defp sample(key, us) do
    case :ets.lookup(@table, key) do
      [] ->
        :ets.insert_new(@table, {key, us, 1})

      [{_, est, n}] ->
        step = max(div(est, 16), @min_step_us)
        next = if us > est, do: est + min(step, us - est), else: est - min(step, est - us)
        :ets.insert(@table, {key, next, n + 1})
    end
  end

  @doc """
  Moves the p50 of `{deployment_id, hook}` one step down: a call rejected for its p50 never produces a sample, so
  without this a hook slower than its budget once would stay rejected for good.
  """
  def decay(deployment_id, hook) do
    key = {:p50, deployment_id, hook}

    case :ets.lookup(@table, key) do
      [{_, est, n}] ->
        :ets.insert(@table, {key, max(est - max(div(est, 16), @min_step_us), 0), n})

      [] ->
        true
    end

    :ok
  rescue
    ArgumentError -> :ok
  end

  @doc "The p50 estimate of `{deployment_id, hook}` in ms (0 before any sample)."
  @spec p50_ms(String.t(), String.t()) :: non_neg_integer()
  def p50_ms(deployment_id, hook) do
    case :ets.lookup(@table, {:p50, deployment_id, hook}) do
      [{_, us, _}] -> div(us, 1000)
      [] -> 0
    end
  rescue
    ArgumentError -> 0
  end

  @doc """
  This node's rows of `env_id`: `%{hook_id => %{counts: %{status => n}, cache: %{outcome => n}}}`, plus `p50_us` / `samples` per deployment
  for the `deployment_ids` given (the env's deployments; deployment ids are global, so the caller scopes them).
  """
  def snapshot(env_id, deployment_ids) do
    counts =
      :ets.select(@table, [
        {{{:count, env_id, :"$1", :"$2"}, :"$3"}, [], [{{:"$1", :"$2", :"$3"}}]}
      ])

    p50s =
      for d <- deployment_ids,
          {{:p50, ^d, hook}, us, n} <-
            :ets.select(@table, [{{{:p50, d, :_}, :_, :_}, [], [:"$_"]}]),
          do: {hook, d, us, n}

    cache =
      :ets.select(@table, [
        {{{:cache, env_id, :"$1", :"$2"}, :"$3"}, [], [{{:"$1", :"$2", :"$3"}}]}
      ])

    empty = %{counts: %{}, p50: %{}, cache: %{}}

    by_hook =
      Enum.reduce(counts, %{}, fn {hook, status, n}, acc ->
        Map.update(acc, hook, %{empty | counts: %{status => n}}, fn h ->
          %{h | counts: Map.update(h.counts, status, n, &(&1 + n))}
        end)
      end)

    by_hook =
      Enum.reduce(cache, by_hook, fn {hook, outcome, n}, acc ->
        Map.update(acc, hook, %{empty | cache: %{outcome => n}}, fn h ->
          %{h | cache: Map.put(h.cache, outcome, n)}
        end)
      end)

    Enum.reduce(p50s, by_hook, fn {hook, d, us, n}, acc ->
      Map.update(acc, hook, %{empty | p50: %{d => %{p50_us: us, samples: n}}}, fn h ->
        %{h | p50: Map.put(h.p50, d, %{p50_us: us, samples: n})}
      end)
    end)
  rescue
    ArgumentError -> %{}
  end
end
