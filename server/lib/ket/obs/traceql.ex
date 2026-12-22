defmodule Ket.Obs.TraceQL do
  @moduledoc """
  TraceQL over the env's spans (21 §5.3.2): `search/4`, `metrics/4`, `trace/4`, `tags/4` and `tag_values/4`. The
  Tempo and Jaeger APIs (`KetWeb.Obs`) and Op `obs.traceql` answer from them.

  `opts`: `:conn` and `:database` (as `Ket.Otel.Read`), `:mask_pii` (true: identity attributes and `distinct_id`
  are masked, and a filter on a masked key is `forbidden`), `:masked_keys` (more attribute keys to mask: the
  project's PII-tagged properties), `:timeout` (ms, per statement).
  """

  alias Ket.Error
  alias Ket.Obs.TraceQL.{Compile, Eval, Parser}
  alias Ket.Otel.Read

  @identity_keys ~w(ket.distinct_id ket.anonymous_id user.id enduser.id user.email user.name enduser.email)
  @masked "[masked]"
  @max_rows 50_000

  @doc "Attribute keys that identify an end user (masked without pii:read)."
  def identity_keys, do: @identity_keys

  @doc """
  Traces matching `query` in `window` (`%{from, to}`), newest first: `{:ok, %{traces, inspected}}`, each trace
  `%{trace_id, root_service, root_name, start_ns, duration_ms, span_count, spansets}` and each spanset `%{matched,
  attributes, spans}` (its first `spss` spans: `%{span_id, name, service, start_ns, duration_ns, attributes}`).
  `params`: `limit`, `spss`, `full` (true: also `spans`, the trace's whole span list as `Ket.Otel.Read.spans_in/4`
  reads it).
  """
  @spec search(String.t(), String.t(), map(), keyword()) :: {:ok, map()} | {:error, Error.t()}
  def search(env_id, query, params, opts \\ []) do
    limit = params[:limit] || 20

    with {:ok, ast} <- Parser.parse(query),
         :ok <- no_metrics(ast),
         {:ok, plan} <- Compile.plan(ast, masked: masked(opts)),
         {:ok, ed} <- ed(env_id, opts),
         # structure and pipelines can reject a candidate: read more than asked
         over = if(plan.tree or ast.stages != [], do: min(limit * 3, 15_000), else: limit),
         {:ok, cands} <-
           run(opts, Compile.statement(:candidates, ed, {plan, params.window, over})),
         tids = Enum.map(cands, &hd/1),
         {:ok, rows} <- spans_rows(plan, ed, params.window, tids, opts) do
      found = plan |> Eval.search(rows, tids) |> Enum.take(limit)

      with {:ok, sums} <- summaries(ed, params.window, Enum.map(found, &elem(&1, 0)), opts),
           {:ok, full} <- full_spans(env_id, found, params, opts) do
        traces = Enum.map(found, &trace_out(&1, sums, full, params[:spss] || 3, opts))
        {:ok, %{traces: traces, inspected: length(tids)}}
      end
    end
  end

  defp no_metrics(%{metrics: nil}), do: :ok

  defp no_metrics(_ast),
    do: {:error, Error.new(:invalid_input, "TraceQL: a metrics query goes to the metrics API")}

  defp spans_rows(_plan, _ed, _window, [], _opts), do: {:ok, []}

  defp spans_rows(plan, ed, window, tids, opts),
    do: run(opts, Compile.statement(:spans, ed, {plan, window, tids, @max_rows}))

  defp summaries(_ed, _window, [], _opts), do: {:ok, %{}}

  defp summaries(ed, window, tids, opts) do
    with {:ok, rows} <- run(opts, Compile.statement(:summaries, ed, {window, tids})) do
      {:ok, Map.new(rows, fn [tid | rest] -> {tid, rest} end)}
    end
  end

  defp full_spans(env_id, found, %{full: true} = params, opts) do
    tids = Enum.map(found, &elem(&1, 0))

    with {:ok, %{spans: spans}} <-
           Read.spans_in(env_id, tids, Map.take(params.window, [:from, :to]), read_opts(opts)) do
      {:ok, Map.new(spans, fn {tid, list} -> {tid, Enum.map(list, &mask_span(&1, opts))} end)}
    end
  end

  defp full_spans(_env_id, _found, _params, _opts), do: {:ok, nil}

  defp trace_out({tid, sets, index}, sums, full, spss, opts) do
    {start_ns, duration_ms, root_service, root_name, count} =
      case sums[tid] do
        [s, e, svc, name, n] ->
          {to_int(s) * 1_000_000, to_int(e) - to_int(s), svc, name, to_int(n)}

        nil ->
          fallback(index)
      end

    out = %{
      trace_id: tid,
      root_service: root_service,
      root_name: root_name,
      start_ns: start_ns,
      duration_ms: duration_ms,
      span_count: count,
      spansets: Enum.map(sets, &set_out(&1, index, spss, opts))
    }

    if full, do: Map.put(out, :spans, Map.get(full, tid, [])), else: out
  end

  # a trace the rollup has not merged yet: what the read spans show
  defp fallback(index) do
    spans = Map.values(index)
    first = Enum.min_by(spans, & &1.start_ns)
    root = Enum.find(spans, first, &(&1.parent == ""))
    finish = spans |> Enum.map(&(&1.start_ns + &1.duration_ns)) |> Enum.max()

    {first.start_ns, div(finish - first.start_ns, 1_000_000), root.service, root.name,
     length(spans)}
  end

  defp set_out(set, index, spss, opts) do
    spans =
      set.ids
      |> Enum.take(spss)
      |> Enum.map(fn id ->
        s = index[id]
        attrs = Map.new(set.select, &{Compile.field_name(elem(&1, 1)), Eval.value(s, &1)})

        %{
          span_id: s.id,
          name: s.name,
          service: s.service,
          start_ns: s.start_ns,
          duration_ns: s.duration_ns,
          attributes: mask_map(attrs, opts)
        }
      end)

    %{
      matched: length(set.ids),
      attributes: mask_map(Map.new(set.attrs), opts),
      spans: spans
    }
  end

  @doc """
  The series of a metrics query (`rate()`, `count_over_time()`, `quantile_over_time()`, `histogram_over_time()`,
  `min/max/avg/sum_over_time()`) over `window` in `step_ms` buckets: `{:ok, %{series, truncated}}`. `params`:
  `window`, `step_ms`, `max_series`, `max_points`.
  """
  @spec metrics(String.t(), String.t(), map(), keyword()) :: {:ok, map()} | {:error, Error.t()}
  def metrics(env_id, query, params, opts \\ []) do
    span_ms = DateTime.diff(params.window.to, params.window.from, :millisecond)
    max_points = params[:max_points] || 11_000
    max_series = params[:max_series] || 500

    with {:ok, ast} <- Parser.parse(query),
         {:ok, ast} <- metrics_only(ast),
         {:ok, step} <- step(params[:step_ms], span_ms, max_points),
         {:ok, plan} <- Compile.plan(ast, masked: masked(opts)),
         {:ok, ed} <- ed(env_id, opts),
         {:ok, rows} <-
           run(
             opts,
             Compile.statement(
               :metrics,
               ed,
               {plan, params.window, step, min(max_series * (div(span_ms, step) + 1), 1_000_000)}
             )
           ) do
      {:ok, Map.put(Eval.series(plan, rows, step, max_series), :step_ms, step)}
    end
  end

  @doc false
  # a parsed query as a metrics query, or why it is none
  def metrics_only(%{metrics: nil}),
    do:
      {:error,
       Error.new(
         :invalid_input,
         "TraceQL: a metrics query ends in a metrics function such as rate()"
       )}

  def metrics_only(%{expr: expr, stages: []} = ast) do
    if simple?(expr),
      do: {:ok, ast},
      else:
        {:error,
         Error.new(
           :invalid_input,
           "TraceQL: unsupported spanset && and structural operators in a metrics query",
           %{unsupported: "metrics over a spanset expression"}
         )}
  end

  def metrics_only(_ast),
    do:
      {:error,
       Error.new(
         :invalid_input,
         "TraceQL: unsupported pipeline stages before a metrics function",
         %{unsupported: "stages before metrics"}
       )}

  defp simple?({:filter, _}), do: true
  defp simple?({:or, a, b}), do: simple?(a) and simple?(b)
  defp simple?(_), do: false

  # the step defaults to ~ 100 points; more than max_points per series is refused
  defp step(nil, span_ms, max_points), do: step(max(div(span_ms, 100), 1000), span_ms, max_points)

  defp step(step, span_ms, max_points) when is_integer(step) and step > 0 do
    if div(span_ms, step) > max_points,
      do:
        {:error,
         Error.new(
           :invalid_input,
           "the range has more than #{max_points} points at this step: raise the step"
         )},
      else: {:ok, step}
  end

  defp step(_step, _span_ms, _max_points),
    do: {:error, Error.new(:invalid_input, "step must be a positive duration")}

  @doc """
  One trace's spans by its 32-character hex id: `{:ok, %{trace_id, spans}}` (spans as `Ket.Otel.Read.spans_in/4`,
  masked) or `not_found`. `window` (`%{from, to}`, either may be nil) bounds the read.
  """
  @spec trace(String.t(), String.t(), map(), keyword()) :: {:ok, map()} | {:error, Error.t()}
  def trace(env_id, trace_id, window, opts \\ []) do
    with {:ok, tid} <- Read.trace_hex(trace_id),
         {:ok, %{spans: spans}} <-
           Read.spans_in(env_id, [tid], compact(window), read_opts(opts)) do
      case spans[tid] do
        nil -> {:error, Error.new(:not_found, "trace not found")}
        list -> {:ok, %{trace_id: tid, spans: Enum.map(list, &mask_span(&1, opts))}}
      end
    end
  end

  defp compact(window),
    do: window |> Map.take([:from, :to]) |> Map.reject(fn {_, v} -> is_nil(v) end)

  @doc """
  Tag names by scope seen in `window`: `{:ok, [%{scope, tags}]}` for `scope` `"span"`, `"resource"`,
  `"intrinsic"` or nil (all three).
  """
  @spec tags(String.t(), String.t() | nil, map(), keyword()) ::
          {:ok, [map()]} | {:error, Error.t()}
  def tags(env_id, scope, window, opts \\ []) do
    scopes = if scope in [nil, ""], do: ~w(resource span intrinsic), else: [scope]

    with :ok <- check_scope(scopes), {:ok, ed} <- ed(env_id, opts) do
      Enum.reduce_while(scopes, {:ok, []}, &add_scope(&1, &2, ed, window, opts))
    end
  end

  defp add_scope(s, {:ok, acc}, ed, window, opts) do
    case scope_tags(s, ed, window, opts) do
      {:ok, tags} -> {:cont, {:ok, acc ++ [%{scope: s, tags: tags}]}}
      err -> {:halt, err}
    end
  end

  defp check_scope(scopes) do
    case Enum.reject(scopes, &(&1 in ~w(span resource intrinsic))) do
      [] -> :ok
      [s | _] -> {:error, Error.new(:invalid_input, "unknown scope #{inspect(s)}")}
    end
  end

  defp scope_tags("intrinsic", _ed, _window, _opts), do: {:ok, Parser.intrinsics()}

  defp scope_tags(scope, ed, window, opts) do
    with {:ok, rows} <-
           run(opts, Compile.statement(:tags, ed, {String.to_existing_atom(scope), window})) do
      tags = Enum.map(rows, &hd/1)
      tags = if scope == "resource", do: Enum.uniq(["service.name" | tags]), else: tags
      {:ok, Enum.sort(tags)}
    end
  end

  @doc """
  The values of one tag (`resource.service.name`, `span.http.method`, `.x`, `name`, `status`, `kind`, …) in
  `window`, optionally narrowed by a TraceQL filter `q`: `{:ok, [%{type, value}]}` (`type` `string`, `int`,
  `float`, `bool` or `keyword`). A masked identity key lists nothing.
  """
  @spec tag_values(String.t(), String.t(), map(), keyword()) ::
          {:ok, [map()]} | {:error, Error.t()}
  def tag_values(env_id, tag, params, opts \\ []) do
    with {:ok, field} <- tag_field(tag) do
      cond do
        field == {:intrinsic, :status} ->
          {:ok, Enum.map(~w(error ok unset), &%{type: "keyword", value: &1})}

        field == {:intrinsic, :kind} ->
          {:ok,
           Enum.map(
             ~w(unspecified internal server client producer consumer),
             &%{type: "keyword", value: &1}
           )}

        masked_field?(field, opts) ->
          {:ok, []}

        true ->
          data_values(env_id, field, params, opts)
      end
    end
  end

  defp data_values(env_id, field, params, opts) do
    with {:ok, plan} <- filter_plan(params[:q], opts),
         {:ok, ed} <- ed(env_id, opts),
         {:ok, rows} <-
           run(opts, Compile.statement(:tag_values, ed, {field, plan, params.window})) do
      {:ok, Enum.map(rows, fn [v] -> typed_value(Eval.typed(to_string(v))) end)}
    end
  end

  # Grafana sends `{}` or a partial filter with the tag values request
  defp filter_plan(q, _opts) when q in [nil, "", "{}", "{ }"], do: {:ok, nil}

  defp filter_plan(q, opts) do
    with {:ok, ast} <- Parser.parse(q), do: Compile.plan(ast, masked: masked(opts))
  end

  defp typed_value(v) when is_boolean(v), do: %{type: "bool", value: to_string(v)}
  defp typed_value(v) when is_integer(v), do: %{type: "int", value: to_string(v)}
  defp typed_value(v) when is_float(v), do: %{type: "float", value: to_string(v)}
  defp typed_value(v), do: %{type: "string", value: v}

  defp tag_field(tag) when is_binary(tag) and byte_size(tag) in 1..512 do
    case Parser.parse("{ #{tag} != nil }") do
      {:ok, %{expr: {:filter, {:exists, field}}}} -> {:ok, field}
      {:ok, _} -> {:error, Error.new(:invalid_input, "invalid tag #{inspect(tag)}")}
      {:error, _} = e -> e
    end
  end

  defp tag_field(_tag), do: {:error, Error.new(:invalid_input, "invalid tag")}

  defp masked_field?({:attr, _, k}, opts), do: MapSet.member?(masked(opts), k)
  defp masked_field?(_field, _opts), do: false

  # ---- masking ----

  @doc false
  # the attribute keys masked for the caller (identity keys and the project's PII-tagged keys without pii:read)
  def masked(opts) do
    if opts[:mask_pii],
      do: MapSet.union(MapSet.new(@identity_keys), Keyword.get(opts, :masked_keys, MapSet.new())),
      else: MapSet.new()
  end

  defp mask_map(map, opts) do
    keys = masked(opts)

    if MapSet.size(keys) == 0,
      do: map,
      else: Map.new(map, fn {k, v} -> {k, mask_value(k, v, keys)} end)
  end

  defp mask_value(k, v, keys) do
    plain = String.replace_prefix(k, "span.", "") |> String.replace_prefix("resource.", "")
    plain = String.replace_prefix(plain, ".", "")
    if MapSet.member?(keys, plain), do: @masked, else: v
  end

  defp mask_span(span, opts) do
    %{span | attributes: mask_map(span.attributes, opts), resource: mask_map(span.resource, opts)}
  end

  # ---- plumbing ----

  defp read_opts(opts), do: Keyword.take(opts, [:conn, :database, :mask_pii])

  @doc false
  # `{env_uuid, database}` of an env id and the query opts (the LogQL and Elasticsearch APIs share it)
  def ed(env_id, opts) do
    with {:ok, bin} <- id(env_id), {:ok, db} <- Read.database(opts), do: {:ok, {bin, db}}
  end

  defp id(env_id) do
    with {:ok, bin} <- Ket.ID.decode(env_id, "env"), {:ok, uuid} <- Ecto.UUID.load(bin) do
      {:ok, uuid}
    else
      _ -> {:error, Error.new(:invalid_id, "invalid environment id")}
    end
  end

  @doc false
  # runs one statement with the opts' `conn` and `timeout`: `{:ok, rows}` or `ch_unavailable`
  def run(opts, %{sql: sql, params: params}) do
    query_opts =
      [conn: Keyword.get(opts, :conn, :read)] ++
        if(opts[:timeout], do: [timeout: opts[:timeout]], else: [])

    case Ket.Analytics.query({sql, params}, query_opts) do
      {:ok, %{rows: rows}} -> {:ok, rows}
      {:error, e} -> {:error, Error.ch_unavailable(__MODULE__, e)}
    end
  catch
    :exit, e -> {:error, Error.ch_unavailable(__MODULE__, {:exit, e})}
  end

  defp to_int(n) when is_integer(n), do: n
  defp to_int(n) when is_float(n), do: trunc(n)
  defp to_int(s) when is_binary(s), do: String.to_integer(s)
  defp to_int(_), do: 0
end
