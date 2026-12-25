defmodule Ket.Traces do
  @moduledoc """
  Request analysis (13 Part B, R-31): the settings (`Ket.Traces.Settings`), the variables (`Ket.Traces.Vars`) and
  the tail decision (`Ket.Traces.Decide`) around the recorder `Ket.Trace`.

  The transport starts a trace per public request (`KetWeb.RequestId.start/1`) with `head/2` as its `on_env`
  callback, and at the end calls `finish/2` with the finished trace: the decision runs, its outcome counts in
  `ket_trace_decisions_total{decision, reason}` (per-env numbers stay out of metric labels, 08 §8.1), and a kept
  trace gets its `trace.decide` span, is written by the trace store (`Ket.Traces.Store`, #258: WAL record kind
  `request_trace`; a WAL at half its budget turns a keep into a `budget` drop first) and is announced as the
  telemetry event `[:ket, :trace, :kept]` (measurements `count`, `spans`; metadata `trace`, `reason`, `env_id`,
  `ttl_days`, `capture`). Reads: `Ket.Traces.Read` (the `request_traces.*` Ops), links: `Ket.Traces.Links`, on-demand export:
  `Ket.Traces.Export` (`request_traces.export`, 21 §5.1).

  Node switches (13 §22): `KET_TRACES` (`on`; `off` records nothing on this node) and `KET_TRACES_MAX_PER_S` (200
  kept traces per second per node).

  The process owns the node's ETS tables (settings cache, expression error counters, write budgets) and clears a
  cached settings entry on its change message.
  """
  use Boundary,
    deps: [
      Ket.Analytics,
      Ket.Authz,
      Ket.Compliance,
      Ket.Error,
      Ket.Flags,
      Ket.ID,
      Ket.Ingest,
      Ket.Integrations,
      Ket.Otel,
      Ket.Repo,
      Ket.Tenancy,
      Ket.Trace
    ],
    exports: [Decide, Edge, Export, Links, Read, Settings, Store, Vars, Workers]

  use GenServer

  alias Ket.Traces.{Decide, Settings, Store}

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @impl true
  def init(_) do
    for t <- [Settings.table() | Decide.tables()],
        do:
          :ets.new(t, [
            :set,
            :public,
            :named_table,
            read_concurrency: true,
            write_concurrency: true
          ])

    :ok = Phoenix.PubSub.subscribe(Ket.PubSub, Settings.topic())
    attach_db()
    {:ok, %{}}
  end

  # 13 §15.2: app-DB queries of a recording request become `db.query` spans (both repos, `Ket.Repo`)
  @db_events [[:ket, :repo, :pg, :query], [:ket, :repo, :lite, :query]]

  defp attach_db do
    :telemetry.detach("ket-trace-db")
    :telemetry.attach_many("ket-trace-db", @db_events, &Ket.Trace.handle_query/4, nil)
  end

  @impl true
  def handle_info({:trace_settings, key}, state) do
    Settings.invalidate(key)
    {:noreply, state}
  end

  def handle_info(_, state), do: {:noreply, state}

  @doc "`KET_TRACES` on this node (default on)."
  @spec enabled?() :: boolean()
  def enabled?, do: Keyword.get(Application.get_env(:ket, :boot, []), :traces, true) != false

  @doc "`KET_TRACES_MAX_PER_S` on this node (default 200)."
  @spec node_max_per_s() :: pos_integer()
  def node_max_per_s,
    do: Keyword.get(Application.get_env(:ket, :boot, []), :traces_max_per_s, 200)

  @doc """
  The head decision once a request names its env (13 §16.5, the `Ket.Trace` `on_env` callback): recording off for
  a disabled env; root only (`{:partial, reason}`) when `record_ratio` leaves the trace out (`pct`) or the
  expression's pre-filter is already false (`expr`), so an error can still be kept; else record with the env's
  `max_spans`.
  """
  @spec head(String.t(), map()) :: :off | {:partial, :pct | :expr} | {:record, pos_integer()}
  def head(env_id, vars) do
    s = Settings.compiled(env_id)
    Ket.Trace.vars(env_vars(s), put_new: true)
    if is_map(s.capture), do: Ket.Trace.capture(s.capture)

    cond do
      not s.enabled -> :off
      not ratio?(vars, s.record_ratio) -> {:partial, :pct}
      not Decide.head_match?(s.head, vars) -> {:partial, :expr}
      true -> {:record, s.max_spans}
    end
  rescue
    _ -> :record
  end

  # the same trace-id hash as the percentage step, so one distributed trace is recorded everywhere or nowhere
  defp ratio?(_vars, ratio) when ratio >= 1, do: true

  defp ratio?(vars, ratio) do
    case vars["trace.id"] do
      <<_::128>> = id -> Decide.sampled?(Decide.sample_id(id, vars), ratio * 100)
      _ -> true
    end
  end

  defp env_vars(s) do
    %{"env.kind" => s.env_kind || "", "project.id" => s.project_id || ""}
    |> Map.reject(fn {_, v} -> v == "" end)
  end

  @doc """
  Decides a finished trace (`Ket.Trace.finish/0`, its `vars` complete) and hands a kept one on. Opts: `force`
  (`ket-trace: force` was sent), `geo` (a zero-arity function giving the `geo.*` variables, called only when the
  expression reads them). Returns the decision.
  """
  @spec finish(map() | nil, keyword()) :: {:keep | :drop, Decide.reason()} | nil
  def finish(trace, opts \\ [])
  def finish(nil, _opts), do: nil

  def finish(trace, opts) do
    started = System.monotonic_time(:nanosecond)
    s = Settings.compiled(trace.env_id)

    vars =
      trace.vars
      |> Map.merge(env_vars(s), fn _k, v, _ -> v end)
      |> Map.merge(%{
        "trace.span_count" => trace.span_count,
        "trace.error_count" => trace.error_count
      })
      |> geo(s.uses_geo, opts[:geo])

    trace = %{trace | vars: vars}

    decision =
      Decide.run(trace, s,
        force: opts[:force] == true,
        enabled: enabled?(),
        node_max_per_s: node_max_per_s()
      )

    # 13 §20.3: a WAL at half its budget drops traces (`budget`) before anything else is affected
    decision =
      if elem(decision, 0) == :keep and not Store.admit?(), do: {:drop, :budget}, else: decision

    {outcome, reason} = decision

    :telemetry.execute([:ket, :trace, :decision], %{count: 1}, %{
      decision: outcome,
      reason: reason,
      request_id: trace.request_id
    })

    if outcome == :keep, do: kept(trace, s, reason, started)
    decision
  end

  defp geo(vars, true, fun) when is_function(fun, 0), do: Map.merge(fun.(), vars)
  defp geo(vars, _, _), do: vars

  # the decision's own span (13 §15.1 `trace.decide`) closes the root
  defp kept(trace, s, reason, started) do
    t0 = trace.duration_ns
    dur = System.monotonic_time(:nanosecond) - started
    [root | rest] = trace.spans

    decide = %{
      id: :crypto.strong_rand_bytes(8),
      parent: root.id,
      name: "trace.decide",
      kind: :internal,
      start: t0,
      end: t0 + dur,
      status: :ok,
      message: nil,
      attrs: %{
        "ket.trace.keep_reason" => Atom.to_string(reason),
        "ket.trace.pct" => s.percent,
        "ket.trace.expr" => s.expression != "",
        "ket.phase" => "post_response"
      },
      events: []
    }

    trace = %{
      trace
      | spans: [%{root | end: t0 + dur} | rest] ++ [decide],
        duration_ns: t0 + dur,
        span_count: trace.span_count + 1
    }

    Store.write(trace, %{reason: reason, ttl_days: s.ttl_days})

    :telemetry.execute([:ket, :trace, :kept], %{count: 1, spans: trace.span_count}, %{
      trace: trace,
      reason: reason,
      env_id: trace.env_id,
      ttl_days: s.ttl_days,
      capture: s.capture
    })
  end
end
