defmodule Ket.Obs.ES do
  @moduledoc """
  The Elasticsearch `_search` subset over Ket's data (21 §5.3.5): `search/4` (one index: query DSL
  `Ket.Obs.ES.Query`, aggregations `Ket.Obs.ES.Aggs`, hits with `size` ≤ 10 000, `from` + `size` ≤ 10 000,
  `sort`, `search_after`, `_source` includes and excludes, `docvalue_fields`/`fields`, `track_total_hits`),
  `mapping/3`, `field_caps/4` and `info/0`. The indices are `Ket.Obs.ES.Indices`.

  A search reads at most the env's `max_range_days` back from now (a query's own `@timestamp` range narrows it).
  Answers are the Elasticsearch response objects; errors are `%Ket.Error{}` with `details.type` the
  Elasticsearch error type (`parsing_exception`, `security_exception`, `index_not_found_exception`,
  `illegal_argument_exception`, `too_many_buckets_exception`).

  `opts` as `Ket.Obs.TraceQL` (`:conn`, `:database`, `:mask_pii`, `:masked_keys`, `:timeout`), plus
  `:max_range_days` and `:now_ms`.
  """

  alias Ket.Error
  alias Ket.Obs.ES.{Aggs, Indices, Query}
  alias Ket.Obs.TraceQL

  @version "8.15.0"
  @body_keys ~w(query aggs aggregations size from sort search_after _source track_total_hits highlight script_fields
                docvalue_fields stored_fields fields version seq_no_primary_term timeout track_scores profile
                explain min_score terminate_after runtime_mappings)
  @max_window 10_000

  @doc "The cluster info `GET /` answers."
  def info do
    %{
      name: "ket",
      cluster_name: "ket",
      cluster_uuid: "ket",
      version: %{
        number: @version,
        build_flavor: "ket",
        build_type: "ket",
        build_hash: "ket-" <> to_string(Application.spec(:ket, :vsn)),
        lucene_version: "9.11.1",
        minimum_wire_compatibility_version: "7.17.0",
        minimum_index_compatibility_version: "7.0.0"
      },
      tagline: "Ket"
    }
  end

  @doc "Runs a search body on the index an index expression names: `{:ok, response}`."
  @spec search(String.t(), String.t(), map(), keyword()) :: {:ok, map()} | {:error, Error.t()}
  def search(env_id, index_expr, body, opts \\ []) do
    started = System.monotonic_time(:millisecond)

    with {:ok, index} <- one_index(index_expr),
         {:ok, {env, db}} <- TraceQL.ed(env_id, opts) do
      run = fn sql, params ->
        rows!(opts, %{sql: sql, params: Map.put(params, "env", env), settings: []})
      end

      ctx = context(index, db, run, opts)

      guarded(fn ->
        resp = do_search(body || %{}, ctx)
        Map.put(resp, :took, System.monotonic_time(:millisecond) - started)
      end)
    end
  end

  @doc false
  # the statements a search compiles to, without running them (goldens); rows come back empty
  def statements(index, body, opts) do
    Process.put(:ket_es_statements, [])

    run = fn sql, params ->
      Process.put(:ket_es_statements, [
        %{
          sql: sql,
          params: Map.put(params, "env", "00000000-0000-0000-0000-000000000001"),
          settings: []
        }
        | Process.get(:ket_es_statements)
      ])

      []
    end

    result = guarded(fn -> do_search(body, context(index, "ket", run, opts)) end)
    stmts = Process.delete(:ket_es_statements) |> Enum.reverse()

    case result do
      {:error, e} -> {:error, e}
      _ -> stmts
    end
  end

  defp context(index, db, run, opts) do
    %{
      index: index,
      db: db,
      run: run,
      masked: if(opts[:mask_pii], do: TraceQL.masked(opts)),
      now: opts[:now_ms] || System.os_time(:millisecond),
      max_range_days: opts[:max_range_days] || 30
    }
  end

  defp guarded(fun) do
    case fun.() do
      %{} = resp -> {:ok, resp}
    end
  catch
    {:es, type, reason} -> {:error, es_error(type, reason)}
    {:es_store, %Error{} = e} -> {:error, e}
  end

  defp rows!(opts, stmt) do
    case TraceQL.run(opts, stmt) do
      {:ok, rows} -> rows
      {:error, e} -> throw({:es_store, e})
    end
  end

  @doc false
  def es_error(type, reason) do
    code =
      case type do
        :security_exception -> :forbidden
        :index_not_found_exception -> :not_found
        _ -> :invalid_input
      end

    Error.new(code, reason, %{type: to_string(type)})
  end

  defp one_index(expr) do
    case Indices.resolve(expr) do
      {:ok, [index]} ->
        {:ok, index}

      {:ok, _many} ->
        {:error,
         es_error(
           :illegal_argument_exception,
           "a search reads one index: name one of #{Enum.join(Indices.names(), ", ")}"
         )}

      :error ->
        {:error, es_error(:index_not_found_exception, "no such index [#{expr}]")}
    end
  end

  # ---- search ----

  defp do_search(body, ctx) when is_map(body) do
    Enum.each(
      Map.keys(body),
      &(&1 in @body_keys or Query.fail("Unknown key for a START_OBJECT in [#{&1}]."))
    )

    if body["script_fields"] not in [nil, %{}], do: Query.fail("script_fields are not supported")

    st = Query.state(ctx.index, ctx.masked, ctx.now)
    {cond, st} = Query.compile(body["query"], st)
    {lo, st} = Query.param(st, "Int64", ctx.now - ctx.max_range_days * 86_400_000)

    from =
      "FROM #{ctx.db}.#{Indices.table(ctx.index)}\nWHERE env_id = {env:UUID} AND ts >= fromUnixTimestamp64Milli(#{lo}, 'UTC')"

    {size, offset} = window(body)
    {sorts, st} = sorts(body["sort"], st)
    {hits, st} = hits(body, sorts, size, offset, %{ctx: ctx, from: from, cond: cond, st: st})
    total = total(body["track_total_hits"], from, cond, st, ctx)
    aggs = Aggs.parse(body["aggs"] || body["aggregations"], 0)

    agg_ctx = %{run: ctx.run, from: from, cond: cond, st: st, hits: &top_hits_select(&1, &2, ctx)}

    resp = %{
      took: 0,
      timed_out: false,
      _shards: %{total: 1, successful: 1, skipped: 0, failed: 0},
      hits: %{total: total, max_score: max_score(body, hits), hits: hits}
    }

    resp = if total == nil, do: update_in(resp, [:hits], &Map.delete(&1, :total)), else: resp
    if aggs == [], do: resp, else: Map.put(resp, :aggregations, Aggs.run(aggs, agg_ctx))
  end

  defp do_search(_body, _ctx), do: Query.fail("the request body must be an object")

  defp max_score(%{"sort" => s}, _hits) when s != nil, do: nil
  defp max_score(_body, []), do: nil
  defp max_score(_body, _hits), do: 1.0

  defp window(body) do
    size = body["size"] || 10
    offset = body["from"] || 0

    cond do
      not is_integer(size) or size < 0 ->
        Query.fail("[size] parameter cannot be negative")

      not is_integer(offset) or offset < 0 ->
        Query.fail("[from] parameter cannot be negative")

      size + offset > @max_window ->
        throw(
          {:es, :illegal_argument_exception,
           "Result window is too large, from + size must be less than or equal to: [#{@max_window}]"}
        )

      true ->
        {size, offset}
    end
  end

  # ---- sort ----

  defp sorts(nil, st), do: {default_sort(st), st}

  defp sorts(spec, st) do
    {list, st} =
      spec
      |> List.wrap()
      |> Enum.flat_map(&sort_entries/1)
      |> Enum.flat_map_reduce(st, &sort_one/2)

    {if(list == [], do: default_sort(st), else: list), st}
  end

  defp default_sort(st) do
    [
      %{name: "@timestamp", sql: "toUnixTimestamp64Milli(ts)", type: :date, dir: "DESC"},
      %{name: "_doc", sql: Indices.id_sql(st.index), type: :keyword, dir: "DESC"}
    ]
  end

  defp sort_entries(name) when is_binary(name), do: [{name, "asc"}]
  defp sort_entries(%{} = m), do: Enum.map(m, fn {k, v} -> {k, dir(v)} end)
  defp sort_entries(other), do: Query.fail("invalid sort #{inspect(other)}")

  defp dir(%{"order" => o}), do: o
  defp dir(o) when is_binary(o), do: o
  defp dir(_), do: "asc"

  defp sort_one({"_score", _}, st), do: {[], st}

  defp sort_one({"_doc", d}, st),
    do: {[%{name: "_doc", sql: Indices.id_sql(st.index), type: :keyword, dir: up(d)}], st}

  defp sort_one({name, d}, st) do
    case Query.field(name, st) do
      {:unmapped, st} ->
        {[], st}

      {x, :date, st} ->
        {[%{name: name, sql: "toUnixTimestamp64Milli(#{x})", type: :date, dir: up(d)}], st}

      {x, type, st} ->
        {[%{name: name, sql: x, type: type, dir: up(d)}], st}
    end
  end

  defp up(d) do
    case String.downcase(to_string(d)) do
      "desc" -> "DESC"
      "asc" -> "ASC"
      other -> Query.fail("invalid sort order [#{other}]")
    end
  end

  # lexicographic: some sort key moves past its value while the keys before it are equal
  defp after_cond(nil, _sorts, st), do: {[], st}

  defp after_cond(values, sorts, st) when is_list(values) do
    if length(values) != length(sorts),
      do: Query.fail("search_after has #{length(values)} value(s) but sort has #{length(sorts)}")

    pairs = Enum.zip(sorts, values)

    {ors, st} =
      Enum.map_reduce(1..length(pairs), st, fn i, st ->
        {eqs, st} =
          pairs
          |> Enum.take(i - 1)
          |> Enum.map_reduce(st, fn {s, v}, st -> sort_cmp(s, "=", v, st) end)

        {s, v} = Enum.at(pairs, i - 1)
        {past, st} = sort_cmp(s, if(s.dir == "DESC", do: "<", else: ">"), v, st)
        {"(" <> Enum.join(eqs ++ [past], " AND ") <> ")", st}
      end)

    {["(" <> Enum.join(ors, " OR ") <> ")"], st}
  end

  defp after_cond(_values, _sorts, _st), do: Query.fail("search_after must be an array")

  defp sort_cmp(s, op, v, st) do
    {p, st} =
      case {s.type, v} do
        {t, n} when t in [:date, :long, :double] and is_number(n) ->
          Query.param(st, "Float64", n * 1.0)

        _ ->
          Query.param(st, "String", Query.text(v))
      end

    {"#{s.sql} #{op} #{p}", st}
  end

  # ---- hits ----

  defp hits(_body, _sorts, 0, _offset, %{st: st}), do: {[], st}

  defp hits(body, sorts, size, offset, %{ctx: ctx, from: from, cond: cond, st: st}) do
    {after_sql, st} = after_cond(body["search_after"], sorts, st)
    select = doc_select(ctx.index) ++ Enum.map(sorts, & &1.sql)
    order = Enum.map_join(sorts, ", ", &"#{&1.sql} #{&1.dir}")

    sql = """
    SELECT #{Enum.join(select, ", ")}
    #{from} AND #{Enum.join([cond | after_sql], " AND ")}
    ORDER BY #{order} LIMIT #{size} OFFSET #{offset}
    """

    rows = ctx.run.(sql, st.params)
    width = length(doc_select(ctx.index))
    explicit? = body["sort"] != nil

    hits =
      Enum.map(rows, fn row ->
        {doc_row, sort_vals} = Enum.split(row, width)
        hit = hit(ctx, doc_row, body)

        if explicit?,
          do: Map.merge(hit, %{_score: nil, sort: Enum.map(sort_vals, &sort_out/1)}),
          else: hit
      end)

    {hits, st}
  end

  defp sort_out(v) when is_binary(v) do
    case Integer.parse(v) do
      {n, ""} -> n
      _ -> v
    end
  end

  defp sort_out(v), do: v

  defp total(false, _from, _cond, _st, _ctx), do: nil

  defp total(true, from, cond, st, ctx),
    do: %{value: count(ctx, "SELECT count() #{from} AND #{cond}", st), relation: "eq"}

  defp total(track, from, cond, st, ctx) do
    cap =
      case track do
        n when is_integer(n) and n >= 0 -> n
        nil -> 10_000
        _ -> Query.fail("[track_total_hits] must be a boolean or a number")
      end

    sql = "SELECT count() FROM (SELECT 1 AS one #{from} AND #{cond} LIMIT #{cap + 1}) AS t"
    n = count(ctx, sql, st)
    if n > cap, do: %{value: cap, relation: "gte"}, else: %{value: n, relation: "eq"}
  end

  defp count(ctx, sql, st) do
    case ctx.run.(sql, st.params) do
      [[n] | _] -> to_int(n)
      _ -> 0
    end
  end

  defp top_hits_select(p, st, ctx) do
    {sorts, st} = sorts(p["sort"], st)
    order = Enum.map_join(sorts, ", ", &"#{&1.sql} #{&1.dir}")
    to_hit = fn row -> hit(ctx, row, p) end
    {Enum.join(doc_select(ctx.index), ", "), order, to_hit, st}
  end

  # the document columns: _id, the fixed fields (dates as unix ms), the dynamic sources
  defp doc_select(index) do
    fixed =
      Enum.map(Indices.fields(index), fn
        {_n, :date, sql} -> "toUnixTimestamp64Milli(#{sql})"
        {_n, _t, sql} -> sql
      end)

    dynamic =
      Enum.flat_map(Indices.dynamic(index), fn
        {_p, col, :json} -> [col]
        {_p, col, :map} -> ["mapKeys(#{col})", "mapValues(#{col})"]
      end)

    [Indices.id_sql(index) | fixed ++ dynamic]
  end

  defp hit(ctx, [id | rest], body) do
    doc = document(ctx, rest)

    out = %{
      _index: ctx.index,
      _id: id_out(ctx.index, id),
      _score: 1.0,
      _source: source(doc, body["_source"])
    }

    with_fields(out, doc, body["docvalue_fields"] || body["fields"])
  end

  defp id_out("ket-requests", uuid), do: request_id(uuid)
  defp id_out(_index, id), do: to_string(id)

  defp request_id(uuid) do
    case Ecto.UUID.dump(to_string(uuid)) do
      {:ok, bin} -> Ket.ID.encode("req", bin)
      :error -> to_string(uuid)
    end
  end

  defp document(ctx, values) do
    fields = Indices.fields(ctx.index)
    {fixed, rest} = Enum.split(values, length(fields))
    pii = if ctx.masked, do: Indices.pii_fields(ctx.index), else: []

    doc =
      fields
      |> Enum.zip(fixed)
      |> Map.new(fn {{name, type, _}, v} ->
        {name, field_value(ctx.index, name, type, v, pii)}
      end)

    {dyn, _} =
      Enum.reduce(Indices.dynamic(ctx.index), {%{}, rest}, fn
        {prefix, _col, :json}, {acc, [text | rest]} ->
          {Map.merge(acc, prefixed(prefix, decode(text), ctx.masked)), rest}

        {prefix, _col, :map}, {acc, [ks, vs | rest]} ->
          {Map.merge(
             acc,
             prefixed(prefix, Map.new(Enum.zip(List.wrap(ks), List.wrap(vs))), ctx.masked)
           ), rest}
      end)

    doc |> Map.merge(dyn) |> Map.reject(fn {_k, v} -> v in ["", nil] end)
  end

  defp field_value("ket-requests", "request.id", _type, v, _pii), do: request_id(v)

  defp field_value(_index, name, _type, v, pii) when v not in ["", nil] do
    if name in pii, do: Query.masked_text(), else: plain(name, v)
  end

  defp field_value(_index, _name, _type, v, _pii), do: v

  defp plain("@timestamp", v),
    do: v |> to_int() |> DateTime.from_unix!(:millisecond) |> DateTime.to_iso8601()

  defp plain(_name, v), do: v

  defp prefixed(prefix, map, masked) do
    Map.new(map, fn {k, v} ->
      v = if masked && MapSet.member?(masked, k), do: Query.masked_text(), else: v
      {prefix <> "." <> k, v}
    end)
  end

  defp decode(text) when is_binary(text) and text != "" do
    case Jason.decode(text) do
      {:ok, %{} = m} -> m
      _ -> %{}
    end
  end

  defp decode(_), do: %{}

  # `_source`: true/false, a pattern, a list, or {includes, excludes}
  defp source(doc, nil), do: doc
  defp source(doc, true), do: doc
  defp source(_doc, false), do: %{}

  defp source(doc, p) when is_binary(p) or is_list(p),
    do: source(doc, %{"includes" => List.wrap(p)})

  defp source(doc, %{} = spec) do
    incl = List.wrap(spec["includes"] || spec["include"])
    excl = List.wrap(spec["excludes"] || spec["exclude"])

    Map.filter(doc, fn {k, _} ->
      (incl == [] or Enum.any?(incl, &path_match?(&1, k))) and
        not Enum.any?(excl, &path_match?(&1, k))
    end)
  end

  defp path_match?(pattern, k),
    do: Indices.glob?(pattern, k) or String.starts_with?(k, pattern <> ".")

  defp with_fields(hit, _doc, nil), do: hit

  defp with_fields(hit, doc, fields) when is_list(fields) do
    names =
      Enum.map(fields, fn
        %{"field" => f} -> f
        f -> to_string(f)
      end)

    found = for {k, v} <- doc, Enum.any?(names, &Indices.glob?(&1, k)), into: %{}, do: {k, [v]}
    Map.put(hit, :fields, found)
  end

  defp with_fields(hit, _doc, _fields), do: hit

  # ---- mapping and field caps ----

  @doc "The mappings of the indices an expression names: `{:ok, %{index => %{mappings: %{properties}}}}`."
  @spec mapping(String.t(), String.t(), keyword()) :: {:ok, map()} | {:error, Error.t()}
  def mapping(env_id, index_expr, opts \\ []) do
    with {:ok, indices} <- many(index_expr), {:ok, ed} <- TraceQL.ed(env_id, opts) do
      guarded(fn ->
        Map.new(indices, &{&1, %{mappings: %{properties: properties(&1, ed, opts)}}})
      end)
    end
  end

  @doc "`_field_caps` of the indices an expression names, for the field patterns `fields` (comma separated)."
  @spec field_caps(String.t(), String.t(), String.t() | nil, keyword()) ::
          {:ok, map()} | {:error, Error.t()}
  def field_caps(env_id, index_expr, fields, opts \\ []) do
    patterns = (fields || "*") |> String.split(",", trim: true) |> Enum.map(&String.trim/1)

    with {:ok, indices} <- many(index_expr), {:ok, ed} <- TraceQL.ed(env_id, opts) do
      guarded(fn -> %{indices: indices, fields: caps(indices, patterns, ed, opts)} end)
    end
  end

  defp caps(indices, patterns, ed, opts) do
    for index <- indices,
        {name, type} <- flat_fields(index, ed, opts),
        Enum.any?(patterns, &Indices.glob?(&1, name)),
        t = to_string(type),
        reduce: %{} do
      acc -> Map.update(acc, name, %{t => cap(t)}, &Map.put_new(&1, t, cap(t)))
    end
  end

  defp cap(t), do: %{type: t, metadata_field: false, searchable: true, aggregatable: t != "text"}

  defp many(expr) do
    case Indices.resolve(expr) do
      {:ok, indices} -> {:ok, indices}
      :error -> {:error, es_error(:index_not_found_exception, "no such index [#{expr}]")}
    end
  end

  defp flat_fields(index, ed, opts) do
    fixed = Enum.map(Indices.fields(index), fn {n, t, _} -> {n, t} end)

    fixed ++
      for {prefix, keys} <- dynamic_keys(index, ed, opts),
          k <- keys,
          do: {prefix <> "." <> k, :keyword}
  end

  defp properties(index, ed, opts) do
    fixed =
      Enum.reduce(Indices.fields(index), %{}, fn {name, type, _}, acc ->
        put_path(acc, String.split(name, "."), %{type: to_string(type)})
      end)

    Enum.reduce(dynamic_keys(index, ed, opts), fixed, fn {prefix, keys}, acc ->
      Map.put(acc, prefix, %{properties: Map.new(keys, &{&1, %{type: "keyword"}})})
    end)
  end

  defp put_path(acc, [leaf], v), do: Map.put(acc, leaf, v)

  defp put_path(acc, [head | rest], v) do
    inner = acc |> Map.get(head, %{properties: %{}}) |> Map.get(:properties, %{})
    Map.put(acc, head, %{properties: put_path(inner, rest, v)})
  end

  # attribute and property keys seen in the last 7 days (at most 1000 per prefix)
  defp dynamic_keys(index, {env, db}, opts) do
    since = (opts[:now_ms] || System.os_time(:millisecond)) - 7 * 86_400_000

    Enum.map(Indices.dynamic(index), fn {prefix, col, kind} ->
      stmt = %{
        sql: keys_sql(index, db, col, kind),
        params: %{"env" => env, "since" => since},
        settings: []
      }

      {prefix, opts |> rows!(stmt) |> Enum.map(&to_string(hd(&1)))}
    end)
  end

  @doc false
  def keys_sql(index, db, col, :json) do
    d = Ket.Analytics.dialect()

    """
    SELECT DISTINCT k FROM (
      SELECT #{d.unnest(d.json_keys(col))} AS k FROM #{db}.#{Indices.table(index)}
      WHERE env_id = {env:UUID} AND ts >= fromUnixTimestamp64Milli({since:Int64}, 'UTC') AND #{col} != '' AND #{col} != '{}'
    ) AS x
    ORDER BY k LIMIT 1000
    """
  end

  def keys_sql(index, db, col, :map) do
    """
    SELECT DISTINCT k FROM #{db}.#{Indices.table(index)} #{Ket.Analytics.dialect().array_join("mapKeys(#{col})", "k")}
    WHERE env_id = {env:UUID} AND ts >= fromUnixTimestamp64Milli({since:Int64}, 'UTC')
    ORDER BY k LIMIT 1000
    """
  end

  defp to_int(n) when is_integer(n), do: n
  defp to_int(n) when is_float(n), do: trunc(n)
  defp to_int(s) when is_binary(s), do: String.to_integer(s)
  defp to_int(_), do: 0
end
