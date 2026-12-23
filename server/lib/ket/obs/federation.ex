defmodule Ket.Obs.Federation do
  @moduledoc """
  Federated observability queries (21 §4.4, #400): one normalized query (`Ket.Obs.Query`) answered by several
  sources at once, nothing copied.

  Sources, in merge order: `local` (Ket's own tables: pushed, pulled and SDK data, request traces; `Ket.Otel.Read`
  and `Ket.Otel.Metrics`), Ket peers (`Ket.Peering.Federated`, through the behaviour `Ket.Obs.Federation.Peers`) and every enabled, non-overridden install in
  the env whose `provides` has `otel_federated` and whose kind's matrix federates the query's signal (12 §2.2).

  Each source runs under the caller's deadline (`timeout_ms`, default 10 s) on `Ket.Obs.Federation.Tasks`; a source
  that fails or times out is reported in `sources[] {name, type, kind, status, error, partial, took_ms, items}` and
  the others still answer (`partial: true` on the whole answer). At most 8 sources per query (the rest are
  `skipped`); at most 10 000 items are merged.

  Merge: `trace_get` spans by `span_id` (the first source in merge order wins), in start order; `trace_search` by
  start, newest first (`order: "slowest"`: by duration, longest first), deduped by trace id (`sources` lists every source that has it); `log_search` by time in the
  query's direction, deduped by `(time_ns, service, trace_id, span_id, body)`; `metric_range` keeps each source's
  series apart, labelled `ket_source`; `labels` is the union. Every item carries `source`.

  Cache: complete answers (every source `ok`) are kept in memory per `(env, query, sources)` for the env's
  `federation_cache_s` (otel settings, default 30, 0..600; 0 turns it off). Nothing is written to the analytics
  stores. Masking (`mask: policy`): span names, status messages, attribute values, events, links, resources and log bodies are masked with
  the env's PII policy for viewers without `pii:read`, on every source (`Ket.Compliance.PII.mask/2`).
  """
  use Boundary,
    top_level?: true,
    deps: [
      Ket.Compliance,
      Ket.Error,
      Ket.Ingest,
      Ket.Integrations,
      Ket.Obs,
      Ket.Obs.Query,
      Ket.Otel
    ],
    exports: [Peers]

  import Cachex.Spec, only: [hook: 1]

  alias Ket.Compliance.PII
  alias Ket.Error
  alias Ket.Ingest.EnvConfig
  alias Ket.Integrations
  alias Ket.Integrations.{Kinds, Obs}
  alias Ket.Obs.Federation.Local
  alias Ket.Obs.Query
  alias Ket.Otel.Settings

  @tasks Ket.Obs.Federation.Tasks
  @cache :ket_obs_federation
  @max_sources 8
  @max_items 10_000
  @default_timeout 10_000
  @not_found "trace not found"
  @masked ~w(name status_message root_name body attributes events links resource)

  @type source :: %{
          required(:name) => String.t(),
          required(:type) => String.t(),
          required(:kind) => String.t(),
          required(:signals) => [String.t()],
          optional(atom()) => term()
        }

  @doc "The supervision children: the fan-out task supervisor and the answer cache."
  def child_specs,
    do: [
      {Task.Supervisor, name: @tasks},
      Supervisor.child_spec(
        {Cachex,
         [@cache, [hooks: [hook(module: Cachex.Limit.Scheduled, args: {2_000, [], []})]]]},
        id: @cache
      )
    ]

  @doc "The most sources one query asks."
  def max_sources, do: @max_sources

  # --- sources ------------------------------------------------------------------------------------------------------

  @doc """
  The federation sources of env target `target` (`%{org_id, project_id, env_id}`), in merge order: `local`, the
  peers, then the installs. Each is `%{name, type, kind, signals, status, error, integration_id}` (`status` and
  `error` the install's health; `ok` for local).
  """
  @spec sources(map()) :: [source()]
  def sources(target) do
    [local() | peers(target)] ++ installs(target)
  end

  defp local,
    do: %{
      name: "local",
      type: "local",
      kind: "ket",
      signals: Obs.signals(),
      status: "ok",
      error: nil,
      integration_id: nil
    }

  defp peers(target) do
    # Ket-to-Ket depends on this context; a module name is not a call
    config(:peers, Ket.Peering.Federated).sources(target)
    |> Enum.map(&Map.merge(%{type: "peer", integration_id: nil}, &1))
  end

  defp installs(target) do
    for %{row: i, overridden_by: nil} <- Integrations.list(target),
        i.enabled,
        "otel_federated" in (i.provides || []),
        {:ok, mod} <- [Kinds.fetch(i.kind)],
        Obs.kind?(mod),
        (signals = Obs.federated_signals(mod, i)) != [] do
      %{
        name: i.name,
        type: "integration",
        kind: i.kind,
        signals: signals,
        status: to_string(i.status),
        error: i.last_error,
        integration_id: i.id,
        row: i,
        mod: mod
      }
    end
  end

  # --- query --------------------------------------------------------------------------------------------------------

  @doc """
  Answers `query` from the sources of `target`: `{:ok, %{"shape", "result", "sources", "partial", "cached"}}`.
  `opts`: `:sources` (`"all"`, which leaves out a source with `default: false`, or a list of names; an unknown name is
  `invalid_input`), `:except` (names left out),
  `:timeout_ms` (100..60 000), `:mask` (a PII policy: mask for a viewer without `pii:read`), `:read_opts` (the local
  reads' `conn`, `database`, `mask_pii`), `:cache` (false skips the cache).
  """
  @spec query(map(), Query.t(), keyword()) :: {:ok, map()} | {:error, Error.t()}
  def query(target, query, opts \\ []) do
    signal = Query.signal(query)
    timeout = opts[:timeout_ms] || @default_timeout

    with {:ok, chosen, skipped} <-
           choose(sources(target), opts[:sources] || "all", opts[:except] || [], signal) do
      key = {target.env_id, query, Enum.map(chosen, & &1.name), opts[:read_opts][:mask_pii]}
      ttl = cache_ms(target.env_id)

      # the merged (capped) result is cached, not each source's raw answer
      {{merged, answers}, cached?} =
        cached(key, ttl, opts[:cache] != false, fn ->
          answers = fan_out(chosen, target, query, timeout, opts[:read_opts] || [])
          {merge(query, answers), Enum.map(answers, &Map.drop(&1, [:result]))}
        end)

      result = mask(merged, opts[:mask])
      statuses = answers ++ skipped

      {:ok,
       %{
         "shape" => Query.shape(query),
         "result" => result,
         "sources" => Enum.map(statuses, &status_view/1),
         "partial" =>
           Enum.any?(answers, &(&1.status != "ok" or &1.partial)) or result["partial"] == true,
         "cached" => cached?
       }}
    end
  end

  @doc "Whether `sources: \"all\"` asks `source` (another environment of a peer only answers when it is named)."
  @spec default?(source()) :: boolean()
  def default?(source), do: Map.get(source, :default, true)

  @doc """
  `query` answered by Ket's own tables alone, masked, with the reader's own error: what a peer gets (21 §9.1), so
  peers never ask each other in a chain. `opts`: `:mask` and `:read_opts` as in `query/3`.
  """
  @spec local(String.t(), Query.t(), keyword()) :: {:ok, map()} | {:error, Error.t()}
  def local(env_id, query, opts \\ []) do
    with {:ok, r} <- Local.fetch(env_id, query, opts[:read_opts] || []),
         do: {:ok, mask(r, opts[:mask])}
  end

  # only complete answers (every source ok) are kept, so a flaky vendor is asked again next time
  defp cached(key, ttl, use?, fresh) do
    case ttl > 0 and use? and Cachex.get(@cache, key) do
      {:ok, {_, [_ | _]} = hit} ->
        {hit, true}

      _ ->
        {_, answers} = value = fresh.()

        if ttl > 0 and Enum.all?(answers, &(&1.status == "ok")),
          do: Cachex.put(@cache, key, value, expire: ttl)

        {value, false}
    end
  end

  defp cache_ms(env_id) do
    case EnvConfig.fetch(env_id) do
      {:ok, cfg} -> Settings.effective(cfg.otel)["federation_cache_s"] * 1000
      _ -> 0
    end
  end

  defp choose(all, names, except, signal) do
    all = Enum.reject(all, &(&1.name in except))

    with {:ok, picked} <- pick(all, names) do
      {able, unable} = Enum.split_with(picked, &(signal in &1.signals))
      {run, over} = Enum.split(able, @max_sources)

      skipped =
        Enum.map(unable, &skip(&1, "does not answer #{signal}")) ++
          Enum.map(over, &skip(&1, "more than #{@max_sources} sources"))

      {:ok, run, if(names == "all", do: Enum.drop(skipped, length(unable)), else: skipped)}
    end
  end

  defp pick(all, "all"), do: {:ok, Enum.filter(all, &default?/1)}

  defp pick(all, names) when is_list(names) do
    case Enum.reject(names, fn n -> Enum.any?(all, &(&1.name == n)) end) do
      [] ->
        {:ok, Enum.filter(all, &(&1.name in names))}

      missing ->
        {:error,
         Error.new(:invalid_input, "unknown source #{Enum.join(missing, ", ")}", %{
           reason: "unknown_source"
         })}
    end
  end

  defp skip(s, why),
    do:
      Map.merge(base_status(s), %{
        status: "skipped",
        error: why,
        partial: false,
        took_ms: 0,
        items: 0
      })

  defp base_status(s), do: Map.take(s, [:name, :type, :kind])

  defp status_view(s),
    do: %{
      "name" => s.name,
      "type" => s.type,
      "kind" => s.kind,
      "status" => s.status,
      "error" => s.error,
      "partial" => s.partial,
      "took_ms" => s.took_ms,
      "items" => s.items
    }

  # every source in parallel under one deadline; a source past it is killed and reported `timeout`
  defp fan_out(sources, target, query, timeout, read_opts) do
    runs = Enum.map(sources, &{&1, runner(&1, target, read_opts)})

    tasks =
      Enum.map(runs, fn {_s, run} ->
        Task.Supervisor.async_nolink(@tasks, fn -> timed(run, query) end)
      end)

    tasks
    |> Task.yield_many(timeout)
    |> Enum.zip(runs)
    |> Enum.map(fn {{task, res}, {s, _run}} -> answer(s, task, res, timeout) end)
  end

  defp timed(run, query) do
    t0 = System.monotonic_time(:millisecond)
    {run.(query), System.monotonic_time(:millisecond) - t0}
  end

  defp answer(s, _task, {:ok, {{:ok, result}, took}}, _timeout) when is_map(result),
    do: done(s, "ok", nil, result, took)

  defp answer(s, _task, {:ok, {{:error, @not_found}, took}}, _timeout),
    do: done(s, "ok", nil, %{"spans" => []}, took)

  defp answer(s, _task, {:ok, {{:error, %Error{message: m}}, took}}, _timeout),
    do: done(s, "error", m, nil, took)

  defp answer(s, _task, {:ok, {{:error, m}, took}}, _timeout) when is_binary(m),
    do: done(s, "error", m, nil, took)

  defp answer(s, _task, {:ok, {other, took}}, _timeout),
    do: done(s, "error", "unexpected answer: #{inspect(other, limit: 5)}", nil, took)

  defp answer(s, _task, {:exit, _reason}, _timeout),
    do: done(s, "error", "the source crashed", nil, 0)

  defp answer(s, task, nil, timeout) do
    Task.shutdown(task, :brutal_kill)
    done(s, "timeout", "no answer within #{timeout} ms", nil, timeout)
  end

  defp done(s, status, error, result, took) do
    Map.merge(base_status(s), %{
      status: status,
      error: error,
      result: result,
      partial: is_map(result) and result["partial"] == true,
      took_ms: took,
      items: count(result)
    })
  end

  defp count(nil), do: 0

  defp count(r),
    do:
      Enum.sum(
        for k <- ~w(spans traces logs series names values), is_list(r[k]), do: length(r[k])
      )

  # how each source answers; install credentials are opened here, in the caller, before the fan-out
  defp runner(%{type: "local"}, target, read_opts),
    do: &Local.answer(target.env_id, &1, read_opts)

  defp runner(%{type: "peer", query: fun}, _target, _read_opts) when is_function(fun, 1), do: fun

  defp runner(%{type: "integration", row: row, mod: mod}, target, _read_opts) do
    case Integrations.resolved(row, target.env_id) do
      {:ok, inst} -> &ask(mod, inst, &1)
      {:error, %Error{message: m}} -> fn _q -> {:error, m} end
    end
  end

  defp runner(_s, _target, _read_opts), do: fn _q -> {:error, "the source cannot be queried"} end

  defp ask(mod, inst, q), do: Integrations.guarded(inst, fn -> mod.query(inst, q, []) end)

  # --- import -------------------------------------------------------------------------------------------------------

  @doc """
  "Import this trace" (21 §4.5): trace `trace_id` read from install source `name` (`trace_get`) and written into
  Ket's `otel_spans` as `source = import:<kind>` by `Ket.Otel.Import` (the receiver's normalization, linking and PII
  policy, the anti-join, a per-trace dedupe token), so a second import writes nothing. `{:ok, %{"read", "written",
  "deduped", "rejected"}}`; `not_found` when the source has no such trace. `opts`: `:write_opts` (the writer's).
  """
  @spec import_trace(map(), String.t(), String.t(), keyword()) ::
          {:ok, map()} | {:error, Error.t()}
  def import_trace(target, name, trace_id, opts \\ []) do
    with {:ok, s} <- importable(target, name),
         {:ok, q} <- Query.new("trace_get", %{"trace_id" => trace_id}),
         {:ok, inst} <- Integrations.resolved(s.row, target.env_id),
         {:ok, spans} <- fetched(name, q, ask(s.mod, inst, q)) do
      write_trace(inst, target.env_id, q, spans, opts)
    end
  end

  defp fetched(_name, _q, {:ok, %{"spans" => [_ | _] = spans}}), do: {:ok, spans}

  defp fetched(name, _q, {:error, m}) when m != @not_found,
    do: {:error, Error.new(:connector_error, "#{name}: #{m}")}

  defp fetched(name, q, _other),
    do: {:error, Error.new(:not_found, "#{name} has no trace #{q.trace_id}")}

  defp importable(target, name) do
    case Enum.find(installs(target), &(&1.name == name)) do
      %{signals: signals} = s ->
        if "traces" in signals,
          do: {:ok, s},
          else: {:error, Error.new(:invalid_input, "#{name} does not answer traces")}

      nil ->
        {:error,
         Error.new(
           :invalid_input,
           "#{name} is not a federated integration of this environment",
           %{
             reason: "unknown_source"
           }
         )}
    end
  end

  defp write_trace(inst, env_id, q, spans, opts) do
    items = Enum.map(spans, &item/1)
    token = Obs.token(inst, "trace:" <> q.trace_id, 0, 0)
    sink = config(:sink, Ket.Otel.Import)
    # `pull_filter` is for pulls: this trace was asked for
    inst = %{inst | config: Map.delete(inst.config || %{}, "pull_filter")}

    case sink.write(
           inst,
           env_id,
           "traces",
           Obs.request("traces", items),
           token,
           opts[:write_opts] || []
         ) do
      {:ok, stats} -> {:ok, stats}
      {:error, m} -> {:error, Error.new(:unavailable, "the trace could not be written: #{m}")}
    end
  end

  # a federated span (the `trace_get` result shape) back as a normalized item the OTLP request takes
  defp item(s) do
    start = s["start_ns"] || 0

    %{
      "trace_id" => s["trace_id"],
      "span_id" => s["span_id"],
      "parent_span_id" => s["parent_span_id"],
      "name" => s["name"] || "",
      "kind" => s["kind"] || 0,
      "status_code" => Map.get(%{"ok" => 1, "error" => 2}, s["status"], 0),
      "status_message" => s["status_message"] || "",
      "service" => s["service"],
      "start_ns" => start,
      "end_ns" => start + (s["duration_ns"] || 0),
      "attributes" => s["attributes"] || %{},
      "resource" => s["resource"] || %{},
      "events" => []
    }
  end

  # --- merge --------------------------------------------------------------------------------------------------------

  @doc false
  # the answers (in merge order) as one result of `query`'s shape; every item tagged with its source
  def merge(query, answers) do
    tagged = for %{status: "ok", result: r, name: n} <- answers, do: {n, r}
    do_merge(query, tagged)
  end

  # newest first; `slowest` longest first (each source answered its own slowest, or its latest when it cannot sort)
  defp trace_order(t, "slowest"),
    do: {-(t["duration_ms"] || 0), -(t["start_ms"] || 0), t["trace_id"]}

  defp trace_order(t, _latest), do: {-(t["start_ms"] || 0), t["trace_id"]}

  defp do_merge(%Query.TraceGet{}, tagged) do
    spans =
      tagged
      |> items("spans")
      |> Enum.uniq_by(& &1["span_id"])
      |> Enum.sort_by(&{&1["start_ns"] || 0, &1["span_id"]})
      |> Enum.take(@max_items)

    %{"spans" => spans}
  end

  defp do_merge(%Query.TraceSearch{limit: limit, order: order}, tagged) do
    all = items(tagged, "traces")
    holders = Enum.group_by(all, & &1["trace_id"], & &1["source"])

    traces =
      all
      |> Enum.uniq_by(& &1["trace_id"])
      |> Enum.map(&Map.put(&1, "sources", Enum.uniq(holders[&1["trace_id"]])))
      |> Enum.sort_by(&trace_order(&1, order))
      |> Enum.take(limit)

    %{"traces" => traces}
  end

  defp do_merge(%Query.LogSearch{limit: limit, direction: dir}, tagged) do
    logs =
      tagged
      |> items("logs")
      |> Enum.uniq_by(&{&1["time_ns"], &1["service"], &1["trace_id"], &1["span_id"], &1["body"]})
      |> Enum.sort_by(&(&1["time_ns"] || 0), if(dir == "forward", do: :asc, else: :desc))
      |> Enum.take(limit)

    %{"logs" => logs}
  end

  defp do_merge(%Query.MetricRange{}, tagged) do
    series =
      for {name, r} <- tagged, s <- List.wrap(r["series"]) do
        Map.update(s, "labels", %{"ket_source" => name}, &Map.put(&1 || %{}, "ket_source", name))
      end

    %{"series" => Enum.take(series, @max_items)}
  end

  defp do_merge(%Query.Labels{name: nil}, tagged),
    do: %{"names" => union(tagged, "names")}

  defp do_merge(%Query.Labels{}, tagged), do: %{"values" => union(tagged, "values")}

  defp items(tagged, key) do
    for {name, r} <- tagged, item <- List.wrap(r[key]), is_map(item) do
      Map.put(item, "source", name)
    end
  end

  defp union(tagged, key) do
    tagged
    |> Enum.flat_map(fn {_n, r} -> List.wrap(r[key]) end)
    |> Enum.uniq()
    |> Enum.sort()
    |> Enum.take(@max_items)
  end

  # --- masking ------------------------------------------------------------------------------------------------------

  defp mask(result, nil), do: result

  defp mask(result, policy) do
    Map.new(result, fn
      {k, items} when k in ["spans", "logs", "traces"] and is_list(items) ->
        {k, Enum.map(items, &mask_item(&1, policy))}

      other ->
        other
    end)
  end

  defp mask_item(item, policy) do
    Enum.reduce(@masked, item, fn k, acc ->
      case acc do
        %{^k => v} when is_binary(v) or is_map(v) or is_list(v) ->
          Map.put(acc, k, PII.mask(v, policy))

        _ ->
          acc
      end
    end)
  end

  defp config(key, default),
    do: Keyword.get(Application.get_env(:ket, __MODULE__, []), key, default)
end

defmodule Ket.Obs.Federation.Peers do
  @moduledoc """
  The seam of Ket peers as federation sources (21 §9.1): the Ket-to-Ket context, which depends on this one, implements
  `sources/1` (`Ket.Peering.Federated`; `config :ket, Ket.Obs.Federation, peers: Module` replaces it in tests). Each
  source is `%{name, kind: "ket", signals, status, error, query}` with `query` a one-argument function answering a
  `Ket.Obs.Query` struct (through `peering.obs_query` on the remote) as a kind's `query/3` does: `{:ok, result}` or
  `{:error, message}`. `default: false` leaves it out of `sources: "all"`.
  """

  @callback sources(target :: map()) :: [map()]
end
