defmodule Ket.Traces.Decide do
  @moduledoc """
  The tail decision (13 §16.4, `KetCheckRequestTraceValidity`), first match wins:

  1. settings `enabled` false, `KET_TRACES=off` or recording stopped for the env → drop `disabled`
  2. `ket-trace: force` from a caller authenticated with an `sk`, `pat` or `sat` key or a member session → keep
     `forced`
  3. an error (`always_keep_errors`: status ≥ 500, a failed span, a script error) → keep `error`; slower than
     `slow_ms` → keep `slow`
  4. recording was stopped at the head (13 §16.5): `record_ratio` → drop `pct`, the type pre-filter → drop `expr`
  5. the expression is false, fails, or is switched off by the error breaker → drop `expr`
  6. `uint64(trace_id[8..15]) mod 1_000_000 < percent × 10_000` → keep `sampled`, else drop `pct` (the same answer
     on every node and service of one distributed trace)

  A keep then takes a token from the env's bucket (`max_per_s`, burst 5×, per node) and the node's
  (`KET_TRACES_MAX_PER_S`, burst 5×); without one → drop `budget`.

  Expression errors (a runtime error or the 10,000-step limit: false) count per env; more than 100 in a minute
  switch the expression off for 10 minutes (only errors and forced requests are kept meanwhile;
  `disabled_until/1` for the settings view).
  """

  alias Ket.Flags.KIR.Eval
  alias Ket.Traces.Vars

  @expr_table :ket_trace_expr
  @budget_table :ket_trace_budget
  @max_errors_per_min 100
  @off_ms 600_000
  @force_kinds ~w(sk pat sat session)

  @type reason :: :disabled | :forced | :error | :slow | :expr | :sampled | :pct | :budget

  @doc false
  def tables, do: [@expr_table, @budget_table]

  @doc """
  The decision for a finished trace (`Ket.Trace.finish/0` with complete `vars`) under `settings`
  (`Ket.Traces.Settings.compiled/1`). Opts: `force` (the request sent `ket-trace: force`), `enabled` (the node
  kill switch, default true), `node_max_per_s`.
  """
  @spec run(map(), map(), keyword()) :: {:keep | :drop, reason()}
  def run(trace, settings, opts \\ []) do
    cond do
      disabled?(trace, settings, opts) ->
        {:drop, :disabled}

      reason = keep_reason(trace, settings, opts) ->
        budget(settings, opts, reason)

      trace.recording == :partial ->
        {:drop, trace.head || :pct}

      not expr_match?(settings, trace.vars) ->
        {:drop, :expr}

      sampled?(sample_id(trace.trace_id, trace.vars), settings.percent) ->
        budget(settings, opts, :sampled)

      true ->
        {:drop, :pct}
    end
  end

  defp disabled?(trace, settings, opts),
    do: not settings.enabled or opts[:enabled] == false or trace.recording == :off

  # steps 1-3: kept whatever the expression and the percentage say
  defp keep_reason(trace, settings, opts) do
    cond do
      opts[:force] == true and trace.vars["auth.kind"] in @force_kinds -> :forced
      settings.always_keep_errors and error?(trace) -> :error
      slow?(settings.slow_ms, trace.vars["response.duration_ms"]) -> :slow
      true -> nil
    end
  end

  @doc "An error request (13 §16.1 `always_keep_errors`): status ≥ 500, a failed span or a script error."
  @spec error?(map()) :: boolean()
  def error?(trace) do
    vars = trace.vars
    status = vars["response.status"]

    (is_integer(status) and status >= 500) or (trace[:error_count] || 0) > 0 or
      (vars["scripts.errors"] || 0) > 0
  end

  defp slow?(slow_ms, ms) when is_integer(slow_ms) and is_number(ms), do: ms > slow_ms
  defp slow?(_, _), do: false

  @doc """
  The percentage step: `uint64(trace_id[8..15]) mod 1_000_000 < percent × 10_000`. Deterministic per trace id, so
  every node and service keeps the same distributed traces (13 §16.4).
  """
  @spec sampled?(<<_::128>>, number()) :: boolean()
  def sampled?(<<_::64, low::unsigned-64>>, percent),
    do: rem(low, 1_000_000) < round(percent * 10_000)

  @doc """
  The id the percentage steps hash: the trace id for a caller authenticated with an `sk`, `pat` or `sat` key or a
  member session (consistent across services), else an HMAC of it under the instance secret, so an untrusted
  caller cannot pick a `traceparent` that is always sampled (13 §12.2).
  """
  @spec sample_id(<<_::128>>, map()) :: <<_::128>>
  def sample_id(trace_id, vars) do
    if vars["auth.kind"] in @force_kinds,
      do: trace_id,
      else: binary_part(:crypto.mac(:hmac, :sha256, secret(), trace_id), 0, 16)
  end

  defp secret,
    do: Application.get_env(:ket, :boot, [])[:secret_key_base] || "ket-dev-trace-sample-secret"

  @doc "The expression step: no expression is true; an error, the step limit or the breaker are false."
  @spec expr_match?(map(), map()) :: boolean()
  def expr_match?(%{expr: nil}, _vars), do: true
  def expr_match?(%{expr: false}, _vars), do: false

  def expr_match?(%{expr: kir, key: key}, vars) do
    if disabled_until(key) do
      false
    else
      case Eval.eval_condition(kir, Vars.context(vars)) do
        {:ok, b} ->
          b

        {:error, _} ->
          expr_error(key)
          false
      end
    end
  end

  @doc """
  The head pre-filter (13 §16.3): false when a conjunct over the request's type, method, route or op is false for
  the values already known (a conjunct whose values are not all known yet passes).
  """
  @spec head_match?(list(), map()) :: boolean()
  def head_match?(head, vars) do
    ctx = Vars.context(vars)

    Enum.all?(head, fn {kir, names} ->
      not Enum.all?(names, &Map.has_key?(vars, &1)) or
        Eval.eval_condition(kir, ctx) == {:ok, true}
    end)
  end

  ## the error breaker

  defp expr_error(key) do
    :telemetry.execute([:ket, :trace, :expr_error], %{count: 1}, %{})
    minute = div(System.monotonic_time(:millisecond), 60_000)
    n = :ets.update_counter(@expr_table, {key, minute}, 1, {{key, minute}, 0})
    :ets.delete(@expr_table, {key, minute - 2})

    if n > @max_errors_per_min,
      do: :ets.insert(@expr_table, {{:off, key}, System.monotonic_time(:millisecond) + @off_ms})

    :ok
  rescue
    ArgumentError -> :ok
  end

  @doc "While the error breaker holds the expression of `key` (an env id or `\"instance\"`) off: until when (UTC)."
  @spec disabled_until(String.t()) :: DateTime.t() | nil
  def disabled_until(key) do
    case :ets.lookup(@expr_table, {:off, key}) do
      [{_, until}] ->
        left = until - System.monotonic_time(:millisecond)

        if left > 0,
          do: DateTime.add(DateTime.utc_now(), left, :millisecond) |> DateTime.truncate(:second)

      [] ->
        nil
    end
  rescue
    ArgumentError -> nil
  end

  ## the write budget (13 §20.3)

  defp budget(settings, opts, reason) do
    env_rate = settings.max_per_s
    node_rate = opts[:node_max_per_s] || 200

    if take({:env, settings.key}, env_rate, env_rate * 5) and
         take(:node, node_rate, node_rate * 5),
       do: {:keep, reason},
       else: {:drop, :budget}
  end

  @doc false
  # one token from bucket `key` at `rate`/s with `burst`; compare-and-swap so concurrent requests never
  # double-spend (as `Ket.Ingest.RateLimit`). Without the table (not started) there is no budget.
  def take(key, rate, burst) do
    now = System.monotonic_time(:millisecond)

    case :ets.lookup(@budget_table, key) do
      [] ->
        :ets.insert_new(@budget_table, {key, burst * 1000 - 1000, now}) or take(key, rate, burst)

      [{_, tokens, last}] ->
        have = min(burst * 1000, tokens + max(now - last, 0) * rate)

        cond do
          have < 1000 -> false
          swap(key, tokens, last, have - 1000, max(now, last)) -> true
          true -> take(key, rate, burst)
        end
    end
  rescue
    ArgumentError -> true
  end

  defp swap(key, tokens, last, new_tokens, now) do
    ms = [{{:"$1", tokens, last}, [{:"=:=", :"$1", {:const, key}}], [{{:"$1", new_tokens, now}}]}]
    :ets.select_replace(@budget_table, ms) == 1
  end
end
