defmodule Ket.Query.KetQL do
  @moduledoc """
  KetQL (02 §10.7): ClickHouse `SELECT` plus HogQL-style sugar, translated to plain ClickHouse SQL, and the shape
  checks of raw mode (the active analytics backend's own dialect: `"clickhouse"`, or `"duckdb"`, whose engine reads
  KetQL output through its ClickHouse function shim, 11 §3.4).

  Isolation is not here: every query runs as the environment's own ClickHouse user (`Ket.Analytics.CH.Editor`), or
  through the DuckDB editor's parse-tree check (`Ket.Analytics.DuckDB.Editor`), so a translation bug can only
  produce a wrong query over that environment's views. These checks are defense in depth.

  ## Front end

  `Ket.Query.KetQL.Lexer` tokenizes and nests brackets. Expressions are not parsed into an AST: function names,
  operators and literals pass through and ClickHouse validates them. What is analyzed, per `SELECT` scope
  (`UNION` members, subqueries and CTE bodies are their own scopes): the clauses, the `FROM` sources (views, aliases,
  subqueries, table functions, joins), CTE names and `AS` aliases. Sugar is rewritten only where name resolution
  binds it to a `ket_sql` view source of that scope, so a CTE, alias or table named `properties`, `user`,
  `person`, `session` or `groups` is left alone.

  ## Checks (both dialects)

  One statement (a trailing `;` is dropped), starting with `SELECT`, `WITH` or `(`; no `SETTINGS` (the 25.8
  analyzer skips settings constraints inside subqueries, spike S3), `FORMAT`, `INTO OUTFILE` or `EXPLAIN` anywhere;
  #{Ket.Query.KetQL.Lexer.max_bytes()} bytes, nesting depth 64; every `{name:Type}` parameter needs a value (names
  `p<N>` and the dashboard variables are reserved). KetQL also caps 16 inserted joins and 50 user, kv and group keys.

  ## Sugar (02 §10.7.2)

    * `properties.$os` -> the promoted column; `properties.plan.tier` -> `properties.plan.tier` (dots inside a
      quoted key escaped as `%2E`), cast to the type in `:prop_types` (`%{"event" => %{"plan.tier" => "String"}}`)
    * `user.properties.k` / `person.properties.k`, `user.kv.k`, `groups.<type>.properties.k`: one `LEFT JOIN` per
      scope over `user_properties_latest`, `user_kv_latest`, `groups` (`:group_types`, name -> index 0..4)
    * `session.<column>`: `LEFT JOIN sessions AS __s`
    * `inCohort('coh_…' | 'name')` (names from `:cohorts`, `[%{id, name}]`)
    * `'usr_…'`, `'ses_…'`, `'dev_…'`, `'cli_…'`, `'krm_…'` compared with a UUID column -> a UUID parameter
    * `{tz}` (15 §3.8): the viewer's or project's IANA zone, from `:variables` or else `:timezone` (else UTC), a
      bound string, so `toDayOfWeek(timestamp, 0, {tz})` works in every dialect's translation
    * `{date_from}`, `{date_to}` (ISO 8601), `{interval}`, `{filters}` from `:variables`: insight filter ASTs,
      AND-ed. `event` scope compiles as in insights (`Ket.Query.Filter`, unqualified columns); `user`, `kv`,
      `cohort`, `session` and `group` (with `group_type`, or a type index as `prop` for the group key) become an
      `IN (SELECT …)` over the env's own views (`user_properties_latest`, `user_kv_latest`, `cohort_members`,
      `sessions`, `groups`) on the scope's events-like source, so they need no base table and no `ket_canon`
  """
  alias Ket.Error
  alias Ket.Query.{Ast, Channels, Ctx, Filter, Limits, Params, Prop, Vocab}
  alias Ket.Query.KetQL.Lexer

  @events [:props, :promoted, :user, :session, :groups]
  @views %{
    "events" => @events,
    "events_all" => @events,
    "crashes" => [:props, :user, :session],
    "feedback" => [:props, :user, :session],
    "ai_requests" => [:props, :user],
    "sessions" => [:user, :session],
    "users" => [:user],
    "user_properties_latest" => [:user],
    "user_kv_latest" => [:user],
    "user_event_counts" => [:user],
    "user_devices" => [:user],
    "cohort_members" => [:user],
    "flag_exposures" => [:user],
    "heatmap_points" => [:user, :session],
    "revenue" => [:user],
    "behavior_vectors" => [:user],
    "policy_assignments" => [:user],
    "request_traces" => [:user],
    "ad_spend" => [],
    "krm_samples" => [],
    "krm_rollups" => [],
    "krm_series" => [],
    "groups" => [],
    "user_id_overrides" => []
  }

  @max_joins 16
  @max_keys 50
  @vars ~w(date_from date_to interval filters tz)
  @forbidden %{
    "SETTINGS" => "SETTINGS is not allowed: the environment's ClickHouse limits are fixed",
    "INTO" => "INTO OUTFILE is not allowed",
    "OUTFILE" => "INTO OUTFILE is not allowed",
    "EXPLAIN" => "EXPLAIN is not allowed"
  }
  @tail ~w(PREWHERE WHERE GROUP HAVING WINDOW QUALIFY ORDER LIMIT OFFSET FETCH)
  @join_words ~w(LEFT RIGHT FULL INNER OUTER CROSS ANY ALL SEMI ANTI ASOF GLOBAL PASTE)
  @uuid_cols ~w(user_id session_id device_id client_id from_user_id to_user_id monitor_id)
  @id_literal ~r/\A(usr|ses|dev|cli|krm)_[0-9a-z]{26}\z/
  @key ~r/\A[\p{L}\p{N}_$@:\/+\- .]{1,128}\z/u
  @word ~r/\A[A-Za-z_][A-Za-z0-9_]*\z/
  @prop_types ["String", "Float64", "Bool", "DateTime64(3)"]

  @doc "The visible `ket_sql` view names."
  def views, do: @views |> Map.keys() |> Enum.sort()

  @doc "The sugar a view supports as a `FROM` source (`:props`, `:promoted`, `:user`, `:session`, `:groups`)."
  def caps(view), do: Map.get(@views, view, [])

  @doc """
  Translates (KetQL) or checks (raw) one query. Options: `:dialect` (`"ketql"` default, or the active analytics backend's own name: `"clickhouse"`, `"duckdb"`, `"doris"`), `:database`
  (the env's view database, qualifies generated joins), `:params` (values of `{name:Type}` parameters),
  `:variables`, `:prop_types`, `:group_types`, `:cohorts`.

  Returns `%{sql, params, referenced_views, source_map}`; `source_map` is `[{sql_offset, source_offset}]`. Errors
  are `invalid_input` with `details.position` (byte offset), `line` and `column`.
  """
  @spec translate(term, keyword) :: {:ok, map} | {:error, Error.t()}
  def translate(src, opts \\ []) do
    dialect = Keyword.get(opts, :dialect, "ketql")

    st = %{
      params: %Params{},
      user: %{},
      opts: Map.new(opts),
      db: opts[:database],
      joins: 0,
      keys: 0,
      views: MapSet.new(),
      scope: nil
    }

    with :ok <- dialect(dialect),
         {:ok, toks} <- located(Lexer.tokens(src, dialect), src),
         {:ok, tree} <- located(Lexer.tree(toks), src) do
      run(dialect, src, tree, st)
    end
  catch
    {:ketql, msg, pos} -> {:error, error(msg, pos, src)}
  end

  defp run("ketql", _src, tree, st) do
    {tree, _cut} = shape(tree)
    st = Enum.reduce(flat(tree), st, &check_param(&1, &2, true))
    {tree, st} = query(tree, MapSet.new(), st)
    {sql, map} = print(tree)

    {:ok,
     %{
       sql: sql,
       params: Map.merge(st.user, st.params.map),
       referenced_views: Enum.sort(st.views),
       source_map: map
     }}
  end

  defp run(_raw, src, tree, st) do
    {tree, cut} = shape(tree)
    st = Enum.reduce(flat(tree), st, &check_param(&1, &2, false))

    {:ok,
     %{
       sql: binary_part(src, 0, cut || byte_size(src)),
       params: st.user,
       referenced_views: [],
       source_map: [{0, 0}]
     }}
  end

  @doc "`%{position, line, column}` of byte offset `pos` in `src`."
  @spec location(String.t(), non_neg_integer) :: map
  def location(src, pos) do
    pos = pos |> max(0) |> min(byte_size(src))
    pre = binary_part(src, 0, pos)
    line = pre |> String.split("\n") |> List.last() |> String.length()
    %{position: pos, line: length(:binary.matches(pre, "\n")) + 1, column: line + 1}
  end

  @doc "The source offset for an offset in the translated SQL."
  @spec source_offset([{non_neg_integer, non_neg_integer}], non_neg_integer) :: non_neg_integer
  def source_offset(map, off) do
    Enum.reduce_while(map, off, fn {o, s}, acc ->
      if o <= off, do: {:cont, s + off - o}, else: {:halt, acc}
    end)
  end

  # raw SQL is the active analytics backend's own (11 §3.4): another backend's dialect is refused, naming this one
  defp dialect("ketql"), do: :ok

  defp dialect(d) do
    active = Atom.to_string(Ket.Analytics.name())

    if d == active,
      do: :ok,
      else:
        {:error,
         Error.new(:invalid_input, "dialect must be ketql or #{active}", %{
           dialect: if(is_binary(d), do: String.slice(d, 0, 32)),
           active: active
         })}
  end

  defp located({:error, msg, pos}, src), do: {:error, error(msg, pos, src)}
  defp located(ok, _), do: ok

  defp error(msg, pos, src) when is_binary(src),
    do: Error.new(:invalid_input, msg, location(src, pos))

  defp error(msg, _, _), do: Error.new(:invalid_input, msg)

  defp fail(msg, pos), do: throw({:ketql, msg, pos})

  # ---- statement shape (both dialects) ----

  defp shape(tree) do
    {body, cut} =
      case tree |> Enum.reverse() |> Enum.drop_while(&ws?/1) do
        [{:op, ";", p, _} | before] -> {Enum.reverse(before), p}
        _ -> {tree, nil}
      end

    case Enum.find(body, &(not ws?(&1))) do
      nil -> fail("query is empty", 0)
      first -> if not (word(first) in ~w(SELECT WITH) or paren?(first)), do: only_select(first)
    end

    sig = body |> flat() |> Enum.reject(&ws?/1)
    Enum.each(Enum.zip(sig, tl(sig) ++ [nil]), &forbid/1)
    {body, cut}
  end

  defp only_select(t),
    do: fail("only a single SELECT (or WITH … SELECT) query is allowed", pos(t))

  defp forbid({{:op, ";", p, _}, _}), do: fail("only one statement is allowed", p)

  defp forbid({t, next}) do
    case word(t) do
      "FORMAT" -> if not match?({:op, "(", _, _}, next), do: fail("FORMAT is not allowed", pos(t))
      w -> if msg = @forbidden[w], do: fail(msg, pos(t))
    end
  end

  # ---- parameters ----

  # every typed parameter needs a value, checked once over all tokens; KetQL expands the variables while walking
  defp check_param({:param, _, _, {name, nil}}, st, true) when name in @vars, do: st

  defp check_param({:param, _, p, {name, nil}}, _, _),
    do: fail("parameter {#{name}} needs a type, e.g. {#{name}:String}", p)

  defp check_param({:param, _, _, _} = t, st, _), do: user_param(t, st)
  defp check_param(_, st, _), do: st

  defp param({:param, _, p, {name, nil}}, st) when name in @vars, do: variable(name, p, st)
  defp param(t, st), do: {t, st}

  defp user_param({:param, _, p, {name, _type}}, st) do
    values = Map.new(st.opts[:params] || %{}, fn {k, v} -> {to_string(k), v} end)

    cond do
      # a typed `{tz:String}` stays the user's own parameter (saved SQL from before `{tz}` existed)
      (name in @vars and name != "tz") or Regex.match?(~r/\Ap\d+\z/, name) ->
        fail("parameter name #{name} is reserved", p)

      not Map.has_key?(values, name) ->
        fail("no value for parameter #{name}", p)

      not param_value?(values[name]) ->
        fail("parameter #{name} must be a string, number, boolean or a list of them", p)

      true ->
        %{st | user: Map.put(st.user, name, values[name])}
    end
  end

  defp param_value?(v) when is_list(v), do: Enum.all?(v, &scalar?/1)
  defp param_value?(v), do: scalar?(v)
  defp scalar?(v), do: is_binary(v) or is_number(v) or is_boolean(v)

  defp variable(name, p, st) do
    vars = Map.new(st.opts[:variables] || %{}, fn {k, v} -> {to_string(k), v} end)

    case Map.fetch(vars, name) do
      {:ok, v} when not is_nil(v) -> variable(name, v, p, st)
      # the zone defaults to the project's (`:timezone`), then UTC
      _ when name == "tz" -> variable(name, st.opts[:timezone] || "UTC", p, st)
      _ -> fail("no value for {#{name}}", p)
    end
  end

  defp variable("tz", v, p, st) do
    if is_binary(v) and Ctx.timezone(v) == :ok do
      {ph, params} = Params.bind(st.params, v, "String")
      {gen(ph, p), %{st | params: params}}
    else
      fail("{tz} must be an IANA time zone name", p)
    end
  end

  defp variable(d, v, p, st) when d in ["date_from", "date_to"] do
    case instant_ms(v) do
      {:ok, ms} ->
        {ph, params} = Params.bind(st.params, ms, "Int64")
        {gen("fromUnixTimestamp64Milli(#{ph}, 'UTC')", p), %{st | params: params}}

      :error ->
        fail("{#{d}} must be an ISO 8601 date or datetime", p)
    end
  end

  defp variable("interval", v, p, st) do
    if v in Vocab.intervals() do
      {ph, params} = Params.bind(st.params, v, "String")
      {gen(ph, p), %{st | params: params}}
    else
      fail("{interval} must be one of #{Enum.join(Vocab.intervals(), ", ")}", p)
    end
  end

  defp variable("filters", fs, p, st) when is_list(fs) do
    {preds, st} = Enum.map_reduce(fs, st, &filter(&1, p, &2))
    {gen(if(preds == [], do: "1", else: "(#{Enum.join(preds, " AND ")})"), p), st}
  end

  defp variable("filters", _, p, _), do: fail("{filters} must be a list of filters", p)

  defp filter(f, p, st) do
    with {:ok, %Ast.Filter{} = f} <- cast_filter(f),
         {:ok, f} <- check_filter(f) do
      scoped_filter(f, p, st)
    else
      {:error, %Error{message: m}} -> fail("{filters}: #{m}", p)
      _ -> fail("{filters}: invalid filter", p)
    end
  end

  @session_cols ~w(duration duration_ms bounce event_count pageview_count screen_count autocapture_count
    rageclick_count entry_url exit_url entry_pathname referring_domain utm_source utm_medium utm_campaign
    country_code device_type os browser app_version)

  # session and kv keys are not insight-filterable yet (`Ket.Query.Prop`): their values are checked as event ones
  defp check_filter(%{scope: s} = f) when s in ~w(session kv) do
    cond do
      s == "session" and f.prop not in @session_cols ->
        {:error, Error.new(:invalid_input, "unknown session column #{inspect(f.prop)}")}

      s == "kv" and not (is_binary(f.prop) and Regex.match?(@key, f.prop)) ->
        {:error, Error.new(:invalid_input, "invalid kv key")}

      true ->
        with {:ok, c} <- Filter.check(%{f | scope: "event", prop: "x"}, Limits.defaults()),
             do: {:ok, %{c | scope: s, prop: f.prop}}
    end
  end

  defp check_filter(f), do: Filter.check(f, Limits.defaults())

  defp scoped_filter(%{scope: "event"} = f, _p, st) do
    {sql, params} = Filter.sql(f, nil, st.params)
    {sql, %{st | params: params}}
  end

  defp scoped_filter(%{scope: "group", group_type: nil} = f, _p, st) do
    {sql, params} = Filter.sql(f, nil, st.params)
    {sql, %{st | params: params}}
  end

  defp scoped_filter(%{scope: "cohort"} = f, p, st) do
    src = primary!(st.scope, :user, p, "{filters} on cohorts")
    {c, params} = Params.bind(st.params, f.value, "UUID")
    neg = if f.op == "nin", do: "NOT ", else: ""

    sql =
      "(#{q(src.alias)}.`user_id` #{neg}IN (SELECT `user_id` FROM #{table(st, "cohort_members")} " <>
        "WHERE `cohort_id` = #{c} AND `is_deleted` = 0))"

    {sql, %{st | params: params, views: MapSet.put(st.views, "cohort_members")}}
  end

  defp scoped_filter(%{scope: "user"} = f, p, st) do
    src = primary!(st.scope, :user, p, "{filters} on user properties")
    {k, params} = Params.bind(st.params, f.prop, "String")
    sx = "if(`value_type` IN ('string', 'datetime'), JSONExtractString(`value`), `value`)"
    where = "`key` = #{k} AND `value_type` != 'null'"

    sub_filter(f, src, "user_id", "user_id", "user_properties_latest", where, sx, %{
      st
      | params: params
    })
  end

  defp scoped_filter(%{scope: "kv"} = f, p, st) do
    src = primary!(st.scope, :user, p, "{filters} on the User Store")
    {k, params} = Params.bind(st.params, f.prop, "String")
    sx = "if(JSONType(`value`) = 'String', JSONExtractString(`value`), `value`)"

    sub_filter(f, src, "user_id", "user_id", "user_kv_latest", "`key` = #{k}", sx, %{
      st
      | params: params
    })
  end

  defp scoped_filter(%{scope: "session"} = f, p, st) do
    src = primary!(st.scope, :session, p, "{filters} on sessions")
    sx = "toString(#{q(f.prop)})"
    sub_filter(f, src, "session_id", "session_id", "sessions", "1", sx, st)
  end

  defp scoped_filter(%{scope: "group", group_type: t} = f, p, st) do
    src = primary!(st.scope, :groups, p, "{filters} on group properties")

    i =
      case get_in(st.opts, [:group_types, t]) do
        i when i in 0..4 -> i
        _ -> fail("unknown group type #{t}", p)
      end

    {k, params} = Params.bind(st.params, f.prop, "String")
    sx = "if(`value_type` IN ('string', 'datetime'), JSONExtractString(`value`), `value`)"
    where = "`group_type_index` = #{i} AND `key` = #{k} AND `value_type` != 'null'"
    sub_filter(f, src, "group_#{i}", "group_key", "groups", where, sx, %{st | params: params})
  end

  # `<src>.<col> [NOT] IN (SELECT <key> FROM <view> WHERE <where> AND <value predicate>)`
  defp sub_filter(f, src, col, key, view, where, sx, st) do
    {pred, neg, params} = Filter.value_pred(f, {sx, "1", Prop.numeric(sx)}, st.params)

    sql =
      "(#{q(src.alias)}.#{q(col)} #{if neg, do: "NOT ", else: ""}IN (SELECT #{q(key)} FROM " <>
        "#{table(st, view)} WHERE #{where} AND #{pred}))"

    {sql, %{st | params: params, views: MapSet.put(st.views, view)}}
  end

  defp cast_filter(%Ast.Filter{} = f), do: {:ok, f}
  defp cast_filter(f) when is_map(f), do: OpenApiSpex.cast_value(f, Ast.Filter.schema())
  defp cast_filter(_), do: :error

  defp instant_ms(v) when is_binary(v) do
    case DateTime.from_iso8601(v) do
      {:ok, dt, _} -> {:ok, DateTime.to_unix(dt, :millisecond)}
      _ -> date_ms(v)
    end
  end

  defp instant_ms(_), do: :error

  defp date_ms(v) do
    case Date.from_iso8601(v) do
      {:ok, d} -> {:ok, d |> DateTime.new!(~T[00:00:00]) |> DateTime.to_unix(:millisecond)}
      _ -> :error
    end
  end

  # ---- scopes ----

  defp query(seq, ctes, st) do
    {parts, st} =
      seq
      |> setops([], [])
      |> Enum.map_reduce(st, fn
        {:part, toks}, st -> select(toks, ctes, st)
        {:sep, toks}, st -> {toks, st}
      end)

    {Enum.concat(parts), st}
  end

  defp setops([], cur, acc), do: Enum.reverse([{:part, Enum.reverse(cur)} | acc])

  defp setops([t | rest], cur, acc) do
    if word(t) in ~w(UNION EXCEPT INTERSECT) do
      {mods, rest} = set_mods(Enum.split_while(rest, &ws?/1))
      setops(rest, [], [{:sep, [t | mods]}, {:part, Enum.reverse(cur)} | acc])
    else
      setops(rest, [t | cur], acc)
    end
  end

  defp set_mods({ws, [m | r] = rest}),
    do: if(word(m) in ~w(ALL DISTINCT), do: {ws ++ [m], r}, else: {ws, rest})

  defp set_mods({ws, []}), do: {ws, []}

  # a parenthesized member (`(SELECT …) UNION ALL (SELECT …)`) is a query of its own
  defp select(toks, ctes, st) do
    case Enum.find(toks, &(not ws?(&1))) do
      {:group, o, ch, c} = g ->
        {ch, st} = if subquery?(ch), do: query(ch, ctes, st), else: {ch, st}
        {Enum.map(toks, &if(&1 == g, do: {:group, o, ch, c}, else: &1)), st}

      _ ->
        scope(toks, ctes, st)
    end
  end

  defp scope(toks, ctes, st) do
    clauses = clauses(toks)
    with_toks = for {:with, t} <- clauses, t <- t, do: t
    ctes = MapSet.union(ctes, cte_names(with_toks))

    segs =
      case List.keyfind(clauses, :from, 0) do
        {:from, [_from | rest]} -> segments(rest, :source, [])
        nil -> []
      end

    sources = sources(segs, ctes)
    parent = st.scope

    sc = %{
      ctes: ctes,
      sources: sources,
      aliases: aliases(toks),
      joins: %{up: [], ukv: [], s: false, g: %{}}
    }

    views = for %{view: v} <- sources, v, into: st.views, do: v
    st = %{st | scope: sc, views: views}

    {clauses, st} =
      Enum.map_reduce(clauses, st, fn
        {:from, [from | _]}, st ->
          {toks, st} = rewrite_segments(segs, st)
          {{:from, [from | toks]}, st}

        {name, t}, st ->
          {t, st} = walk(t, st)
          {{name, t}, st}
      end)

    {extra, st} = joins(st)

    clauses =
      Enum.map(clauses, fn
        {:from, t} -> {:from, insert(t, extra)}
        c -> c
      end)

    {Enum.flat_map(clauses, &elem(&1, 1)), %{st | scope: parent}}
  end

  defp clauses(toks) do
    {cur, acc, name} =
      Enum.reduce(toks, {[], [], :head}, fn t, {cur, acc, name} ->
        case next_clause(word(t), name) do
          nil -> {[t | cur], acc, name}
          new -> {[t], [{name, Enum.reverse(cur)} | acc], new}
        end
      end)

    Enum.reverse([{name, Enum.reverse(cur)} | acc])
  end

  defp next_clause("WITH", :head), do: :with
  defp next_clause("SELECT", n) when n in [:head, :with], do: :select
  defp next_clause("FROM", :select), do: :from
  defp next_clause(w, n) when w in @tail and n in [:select, :from], do: :tail
  defp next_clause(_, _), do: nil

  # `WITH name AS (SELECT …)`
  defp cte_names(toks) do
    toks
    |> Enum.reject(&ws?/1)
    |> Enum.chunk_every(3, 1, :discard)
    |> Enum.flat_map(fn
      [{:path, _, _, [{n, _, _}]}, as, {:group, _, ch, _}] ->
        if word(as) == "AS" and subquery?(ch), do: [n], else: []

      _ ->
        []
    end)
    |> MapSet.new()
  end

  defp aliases(toks) do
    toks
    |> Enum.reject(&ws?/1)
    |> Enum.chunk_every(2, 1, :discard)
    |> Enum.flat_map(fn
      [as, {:path, _, _, [{n, _, _}]}] -> if word(as) == "AS", do: [n], else: []
      _ -> []
    end)
    |> MapSet.new()
  end

  # ---- FROM: sources, aliases, joins ----

  defp segments([], _, acc), do: Enum.reverse(acc)

  defp segments([t | rest], :source, acc) do
    if ws?(t), do: segments(rest, :source, push(acc, :kw, t)), else: source(t, rest, acc)
  end

  defp segments([t | rest], state, acc) do
    {kind, state} = step(class(t, rest), state)
    acc = if kind == :alias, do: name_source(acc, t), else: push(acc, kind, t)
    segments(rest, state, acc)
  end

  defp source({:group, _, ch, _} = g, rest, acc) do
    kind = if subquery?(ch), do: :subquery, else: :opaque
    segments(rest, :after, [{:src, [g], %{kind: kind, name: nil}} | acc])
  end

  defp source({:path, _, _, parts} = t, rest, acc) do
    {ws, after_ws} = Enum.split_while(rest, &ws?/1)

    case after_ws do
      # a table function
      [{:group, {:op, "(", _, _}, _, _} = g | rest] ->
        segments(rest, :after, [{:src, [t | ws] ++ [g], %{kind: :opaque, name: nil}} | acc])

      _ ->
        segments(rest, :after, [{:src, [t], %{kind: :table, name: parts}} | acc])
    end
  end

  defp source(t, rest, acc), do: segments(rest, :source, push(acc, :expr, t))

  defp class({:ws, _, _, _}, _), do: :ws
  defp class({:op, ",", _, _}, _), do: :comma
  defp class({:path, _, _, [_]} = t, rest), do: word_class(word(t), rest)
  defp class(_, _), do: :other

  defp word_class("JOIN", _), do: :join
  defp word_class("ARRAY", rest), do: if(next_word(rest) == "JOIN", do: :array, else: :word)
  defp word_class(w, rest) when w in @join_words, do: if(call?(rest), do: :word, else: :joinmod)
  defp word_class(w, _) when w in ~w(ON USING SAMPLE), do: :on
  defp word_class("FINAL", _), do: :final
  defp word_class("AS", _), do: :as
  defp word_class(_, _), do: :word

  # {segment kind, next state}; states: :source, :after (a source was read), :alias, :expr (ON/USING/SAMPLE),
  # :array_kw / :array (ARRAY JOIN and its list)
  defp step(:ws, s) when s in [:expr, :array], do: {:expr, s}
  defp step(:ws, s), do: {:kw, s}
  defp step(:join, :array_kw), do: {:kw, :array}
  defp step(:join, _), do: {:kw, :source}
  defp step(:array, _), do: {:kw, :array_kw}
  defp step(:joinmod, _), do: {:kw, :after}
  defp step(_, :array), do: {:expr, :array}
  defp step(:on, _), do: {:kw, :expr}
  defp step(:comma, _), do: {:kw, :source}
  defp step(_, :expr), do: {:expr, :expr}
  defp step(:final, _), do: {:kw, :after}
  defp step(:as, _), do: {:kw, :alias}
  defp step(:word, s) when s in [:after, :alias], do: {:alias, :after}
  defp step(_, _), do: {:expr, :after}

  defp push([{:expr, toks, nil} | acc], :expr, t), do: [{:expr, toks ++ [t], nil} | acc]
  defp push(acc, kind, t), do: [{kind, [t], nil} | acc]

  defp name_source(acc, {:path, _, _, [{n, _, _}]} = t) do
    case Enum.split_while(acc, &(elem(&1, 0) != :src)) do
      {before, [{:src, toks, i} | rest]} ->
        [{:kw, [t], nil} | before] ++ [{:src, toks, Map.put(i, :alias, n)} | rest]

      _ ->
        push(acc, :expr, t)
    end
  end

  defp sources(segs, ctes) do
    for {:src, _, i} <- segs do
      view = view_of(i.name, ctes)
      default = if i.name, do: i.name |> List.last() |> elem(0)
      %{alias: Map.get(i, :alias, default), view: view, caps: Map.get(@views, view, [])}
    end
  end

  defp view_of([{n, _, _}], ctes),
    do: if(Map.has_key?(@views, n) and not MapSet.member?(ctes, n), do: n)

  defp view_of(_, _), do: nil

  defp rewrite_segments(segs, st) do
    {toks, st} =
      Enum.map_reduce(segs, st, fn
        {:src, [{:group, o, ch, c}], %{kind: :subquery}}, st ->
          {ch, st} = query(ch, st.scope.ctes, st)
          {[{:group, o, ch, c}], st}

        {:expr, toks, _}, st ->
          walk(toks, st)

        {_, toks, _}, st ->
          {toks, st}
      end)

    {Enum.concat(toks), st}
  end

  defp insert(toks, []), do: toks

  defp insert(toks, extra) do
    {trail, lead} = toks |> Enum.reverse() |> Enum.split_while(&ws?/1)
    Enum.reverse(lead) ++ extra ++ Enum.reverse(trail)
  end

  # ---- expressions ----

  defp walk(toks, st) do
    {toks, st} = ids(toks, st)
    walk(toks, st, [])
  end

  defp walk([], st, acc), do: {Enum.reverse(acc), st}

  defp walk([{:path, _, _, _} = t | rest], st, acc) do
    {ws, after_ws} = Enum.split_while(rest, &ws?/1)
    path(t, word(t), ws, after_ws, rest, st, acc)
  end

  defp walk([{:group, o, ch, c} | rest], st, acc) do
    {ch, st} = if subquery?(ch), do: query(ch, st.scope.ctes, st), else: walk(ch, st)
    walk(rest, st, [{:group, o, ch, c} | acc])
  end

  defp walk([{:param, _, _, _} = t | rest], st, acc) do
    {t, st} = param(t, st)
    walk(rest, st, [t | acc])
  end

  defp walk([t | rest], st, acc), do: walk(rest, st, [t | acc])

  # `AS alias` is never rewritten; `name(…)` is a function call (only inCohort is sugar)
  defp path(t, "AS", ws, [{:path, _, _, _} = a | rest], _, st, acc),
    do: walk(rest, st, [a | Enum.reverse(ws, [t | acc])])

  defp path(t, _, ws, [{:group, {:op, "(", _, _}, _, _} = g | rest2], rest, st, acc) do
    if incohort?(t) do
      {r, st} = cohort(t, g, st)
      walk(rest2, st, [r | Enum.reverse(ws, acc)])
    else
      walk(rest, st, [t | acc])
    end
  end

  defp path(t, _, _, _, rest, st, acc) do
    {t, st} = resolve(t, st)
    walk(rest, st, [t | acc])
  end

  defp incohort?({:path, _, _, [{n, false, _}]}), do: String.downcase(n) == "incohort"
  defp incohort?(_), do: false

  # a path whose first part is a FROM alias is a column of that source; otherwise it may be sugar
  defp resolve({:path, _, _, parts} = t, st) do
    names = for {n, q, _} <- parts, do: if(q, do: {:quoted, n}, else: n)
    first = parts |> hd() |> elem(0)

    case Enum.find(st.scope.sources, &(&1.alias == first)) do
      nil -> sugar(names, t, st)
      src -> qualified(names, src, t, st)
    end
  end

  defp qualified([_, "properties", _ | _], src, {:path, _, _, parts} = t, st),
    do: if(:props in src.caps, do: prop(src, Enum.drop(parts, 2), st), else: {t, st})

  defp qualified(_, _, t, st), do: {t, st}

  defp sugar(["properties", _ | _], {:path, _, _, parts} = t, st),
    do: unless_shadowed("properties", t, st, fn -> unqualified_prop(t, parts, st) end)

  defp sugar([u, "properties", _ | _], {:path, _, p, parts} = t, st) when u in ["user", "person"],
    do: unless_shadowed(u, t, st, fn -> keyed(:up, Enum.drop(parts, 2), p, st) end)

  defp sugar(["user", "kv", _ | _], {:path, _, p, parts} = t, st),
    do: unless_shadowed("user", t, st, fn -> keyed(:ukv, Enum.drop(parts, 2), p, st) end)

  defp sugar(["session", col], {:path, _, p, _} = t, st),
    do: unless_shadowed("session", t, st, fn -> session(col, p, st) end)

  defp sugar(["groups", type, "properties", _ | _], {:path, _, p, parts} = t, st),
    do: unless_shadowed("groups", t, st, fn -> group(type, Enum.drop(parts, 3), p, st) end)

  defp sugar(_, t, st), do: {t, st}

  defp unless_shadowed(name, t, st, fun),
    do: if(shadowed?(name, st.scope), do: {t, st}, else: fun.())

  defp shadowed?(name, sc),
    do:
      MapSet.member?(sc.aliases, name) or MapSet.member?(sc.ctes, name) or
        Enum.any?(sc.sources, &(&1.alias == name))

  defp unqualified_prop(t, [_ | rest], st) do
    case Enum.find(st.scope.sources, &(:props in &1.caps)) do
      nil -> {t, st}
      src -> prop(src, rest, st)
    end
  end

  defp prop(src, parts, st) do
    names = for {n, _, _} <- parts, do: n
    {_, _, p} = hd(parts)

    case {:promoted in src.caps, names} do
      {true, [one]} ->
        case Prop.resolve("event", one) do
          {:ok, {:column, c}} -> {gen("#{q(src.alias)}.#{q(c)}", p), st}
          {:ok, {:expr, _}} -> {gen(channel(q(src.alias)), p), st}
          _ -> json_prop(src, parts, st)
        end

      _ ->
        json_prop(src, parts, st)
    end
  end

  # `$channel_type` (the only `{:expr, _}` event prop), over the source's own columns
  defp channel(a),
    do:
      Channels.sql(
        "#{a}.`referring_domain`",
        "#{a}.`utm_source`",
        "#{a}.`utm_medium`",
        Channels.event_click_sql("#{a}.`properties`")
      )

  defp json_prop(src, parts, st) do
    for {n, _, p} <- parts, not Regex.match?(@key, n), do: fail("invalid property key", p)
    names = for {n, _, _} <- parts, do: n
    {_, _, p} = hd(parts)

    path =
      "#{q(src.alias)}.`properties`." <>
        Enum.map_join(names, ".", &q(String.replace(&1, ".", "%2E")))

    case type(st, "event", Enum.join(names, ".")) do
      nil -> {gen(path, p), st}
      t -> {gen("(#{path}::#{t})", p), st}
    end
  end

  defp type(st, scope, key) do
    t = get_in(st.opts, [:prop_types, scope, key])
    if t in @prop_types, do: t
  end

  # user.properties.k / user.kv.k: one join per scope, one column per key
  defp keyed(kind, parts, p, st) do
    primary!(st.scope, :user, p, "user properties")
    key = Enum.map_join(parts, ".", &elem(&1, 0))
    if not Regex.match?(@key, key), do: fail("invalid property key", p)
    alias_name = if kind == :up, do: "__up", else: "__ukv"
    {gen("`#{alias_name}`.#{q(key)}", p), add_key(st, [kind], key, p)}
  end

  defp session(col, p, st) do
    primary!(st.scope, :session, p, "session.*")
    col = with {:quoted, n} <- col, do: n
    if not Regex.match?(@word, col), do: fail("invalid session column", p)
    {gen("`__s`.#{q(col)}", p), put_in(st.scope.joins.s, true)}
  end

  defp group(type, parts, p, st) do
    primary!(st.scope, :groups, p, "groups.*")
    type = with {:quoted, n} <- type, do: n

    i =
      case get_in(st.opts, [:group_types, type]) do
        i when i in 0..4 -> i
        _ -> fail("unknown group type #{type}", p)
      end

    key = Enum.map_join(parts, ".", &elem(&1, 0))
    if not Regex.match?(@key, key), do: fail("invalid property key", p)
    {gen("`__g#{i}`.#{q(key)}", p), add_key(st, [:g, i], key, p)}
  end

  defp add_key(st, path, key, p) do
    path = [:scope, :joins | path]
    keys = get_in(st, path) || []

    cond do
      key in keys -> st
      st.keys >= @max_keys -> fail("more than #{@max_keys} user, kv and group keys", p)
      true -> %{put_in(st, path, keys ++ [key]) | keys: st.keys + 1}
    end
  end

  defp primary!(sc, cap, p, what) do
    Enum.find(sc.sources, &(cap in &1.caps)) ||
      fail(
        "#{what} needs a FROM over an events-like view (#{Enum.join(views_with(cap), ", ")})",
        p
      )
  end

  defp views_with(cap), do: for({v, caps} <- @views, cap in caps, do: v) |> Enum.sort()

  defp cohort(t, {:group, _, ch, _}, st) do
    case Enum.reject(ch, &ws?/1) do
      [{:string, text, sp, _}] ->
        uuid = cohort_uuid(Lexer.unescape(binary_part(text, 1, byte_size(text) - 2), ?'), sp, st)
        src = primary!(st.scope, :user, pos(t), "inCohort")
        {ph, params} = Params.bind(st.params, uuid, "UUID")

        sql =
          "(#{q(src.alias)}.`user_id` IN (SELECT `user_id` FROM #{table(st, "cohort_members")} " <>
            "WHERE `cohort_id` = #{ph} AND `is_deleted` = 0))"

        {gen(sql, pos(t)), %{st | params: params, views: MapSet.put(st.views, "cohort_members")}}

      _ ->
        fail("inCohort takes one string: a cohort id or name", pos(t))
    end
  end

  defp cohort_uuid("coh_" <> _ = id, p, _st) do
    with {:ok, bin} <- Ket.ID.decode(id, "coh"),
         {:ok, uuid} <- Ecto.UUID.load(bin) do
      uuid
    else
      _ -> fail("invalid cohort id", p)
    end
  end

  defp cohort_uuid(name, p, st) do
    case for(c <- st.opts[:cohorts] || [], c.name == name, do: c.id) do
      [id] -> if String.starts_with?(id, "coh_"), do: cohort_uuid(id, p, st), else: id
      [] -> fail("unknown cohort #{inspect(name)}", p)
      _ -> fail("ambiguous cohort name #{inspect(name)}", p)
    end
  end

  # 'usr_…' next to `=`, `!=`, `<>` or inside `IN (…)` with a UUID column on the other side
  defp ids(toks, st) do
    arr = List.to_tuple(toks)
    sig = for {t, i} <- Enum.with_index(toks), not ws?(t), do: i
    sigt = List.to_tuple(sig)
    at = fn k -> if k >= 0 and k < tuple_size(sigt), do: elem(arr, elem(sigt, k)) end

    {changes, st} =
      sig
      |> Enum.with_index()
      |> Enum.reduce({%{}, st}, fn {i, k}, {changes, st} ->
        case id_change(elem(arr, i), Enum.map([-3, -2, -1, 1, 2], &at.(k + &1)), st) do
          nil -> {changes, st}
          {t, st} -> {Map.put(changes, i, t), st}
        end
      end)

    {toks |> Enum.with_index() |> Enum.map(fn {t, i} -> Map.get(changes, i, t) end), st}
  end

  @cmp ["=", "==", "!=", "<>"]

  defp id_change({:string, _, _, _} = t, [_, p2, p1, n1, n2], st) do
    if (op?(p1, @cmp) and uuid_col?(p2)) or (op?(n1, @cmp) and uuid_col?(n2)), do: id_param(t, st)
  end

  defp id_change({:group, {:op, "(", _, _} = o, ch, c}, [p3, p2, p1, _, _], st) do
    if word(p1) == "IN" and (uuid_col?(p2) or (word(p2) == "NOT" and uuid_col?(p3))) do
      {ch, st} = Enum.map_reduce(ch, st, &in_item/2)
      {{:group, o, ch, c}, st}
    end
  end

  defp id_change(_, _, _), do: nil

  defp in_item({:string, _, _, _} = t, st), do: id_param(t, st) || {t, st}
  defp in_item(t, st), do: {t, st}

  defp id_param({:string, text, p, _}, st) do
    v = binary_part(text, 1, byte_size(text) - 2)

    with true <- Regex.match?(@id_literal, v),
         [prefix, _] <- String.split(v, "_"),
         {:ok, bin} <- Ket.ID.decode(v, prefix),
         {:ok, uuid} <- Ecto.UUID.load(bin) do
      {ph, params} = Params.bind(st.params, uuid, "UUID")
      {gen(ph, p), %{st | params: params}}
    else
      _ -> nil
    end
  end

  defp op?({:op, o, _, _}, ops), do: o in ops
  defp op?(_, _), do: false

  defp uuid_col?({:path, _, _, parts}), do: elem(List.last(parts), 0) in @uuid_cols
  defp uuid_col?(_), do: false

  # ---- inserted joins ----

  defp joins(st) do
    sc = st.scope
    j = sc.joins

    parts =
      [
        if(j.up != [], do: {:keyed, "__up", "user_properties_latest", j.up, "user_id", nil}),
        if(j.ukv != [], do: {:keyed, "__ukv", "user_kv_latest", j.ukv, "user_id", nil}),
        if(j.s, do: :session)
      ] ++
        for({i, keys} <- Enum.sort(j.g), do: {:keyed, "__g#{i}", "groups", keys, "group_key", i})

    parts = Enum.reject(parts, &is_nil/1)
    st = %{st | joins: st.joins + length(parts)}
    if st.joins > @max_joins, do: fail("more than #{@max_joins} inserted joins", 0)
    {sqls, st} = Enum.map_reduce(parts, st, &join_sql/2)
    {Enum.map(sqls, &gen(" " <> &1, 0)), st}
  end

  defp join_sql(:session, st) do
    src = Enum.find(st.scope.sources, &(:session in &1.caps))

    {"LEFT JOIN #{table(st, "sessions")} AS `__s` ON `__s`.`session_id` = #{q(src.alias)}.`session_id`",
     %{st | views: MapSet.put(st.views, "sessions")}}
  end

  defp join_sql({:keyed, name, view, keys, on, group}, st) do
    cap = if group, do: :groups, else: :user
    src = Enum.find(st.scope.sources, &(cap in &1.caps))
    scope = if view == "user_properties_latest", do: "user", else: nil

    {cols, st} =
      Enum.map_reduce(keys, st, fn k, st ->
        {ph, params} = Params.bind(st.params, k, "String")
        t = (scope && type(st, scope, k)) || "Dynamic"

        {{"JSONExtract(anyIf(`value`, `key` = #{ph}), '#{t}') AS #{q(k)}", ph},
         %{st | params: params}}
      end)

    where = if group, do: "`group_type_index` = #{group} AND ", else: ""
    right = if group, do: "group_#{group}", else: on

    sql =
      "LEFT JOIN (SELECT `#{on}`, #{Enum.map_join(cols, ", ", &elem(&1, 0))} FROM #{table(st, view)} " <>
        "WHERE #{where}`key` IN (#{Enum.map_join(cols, ", ", &elem(&1, 1))}) GROUP BY `#{on}`) AS `#{name}` " <>
        "ON `#{name}`.`#{on}` = #{q(src.alias)}.`#{right}`"

    {sql, %{st | views: MapSet.put(st.views, view)}}
  end

  defp table(%{db: nil}, view), do: q(view)
  defp table(%{db: db}, view), do: "#{q(db)}.#{q(view)}"

  # ---- printing ----

  defp print(tree) do
    {io, map, _} =
      Enum.reduce(flat(tree), {[], [], 0}, fn t, {io, map, off} ->
        text = text(t)
        map = if ws?(t), do: map, else: [{off, pos(t)} | map]
        {[io | text], map, off + byte_size(text)}
      end)

    {IO.iodata_to_binary(io), Enum.reverse(map)}
  end

  defp text({:path, _, _, parts}), do: Enum.map_join(parts, ".", &part_text/1)
  defp text({_, text, _, _}), do: text

  defp part_text({n, false, _}) when is_binary(n) do
    if Regex.match?(@word, n) or Regex.match?(~r/\A\d+\z/, n), do: n, else: q(n)
  end

  defp part_text({n, _, _}), do: q(n)

  defp q(name),
    do: "`" <> (name |> String.replace("\\", "\\\\") |> String.replace("`", "\\`")) <> "`"

  defp gen(text, p), do: {:gen, text, p, nil}

  # ---- token helpers ----

  defp flat(toks),
    do:
      Enum.flat_map(toks, fn
        {:group, o, ch, c} -> [o | flat(ch)] ++ [c]
        t -> [t]
      end)

  defp ws?({:ws, _, _, _}), do: true
  defp ws?(_), do: false

  defp paren?({:group, {:op, "(", _, _}, _, _}), do: true
  defp paren?(_), do: false

  defp pos({:group, o, _, _}), do: pos(o)
  defp pos({_, _, p, _}), do: p

  defp word({:path, _, _, [{n, false, _}]}), do: String.upcase(n)
  defp word(_), do: nil

  defp next_word(rest), do: rest |> Enum.find(&(not ws?(&1))) |> word()
  defp call?(rest), do: rest |> Enum.find(&(not ws?(&1))) |> paren?()

  defp subquery?(ch) do
    case Enum.find(ch, &(not ws?(&1))) do
      {:group, _, inner, _} -> subquery?(inner)
      t -> word(t) in ~w(SELECT WITH)
    end
  end
end
