defmodule Ket.Behavior.Compute do
  @moduledoc """
  The ClickHouse side of behavior vectors (02 §9.6): the per-user raw feature map, the normalization statistics
  pass, the fit sample and the `INSERT … SELECT` into `user_behavior_vectors`.

  Per user (canonical id, `ket_canon`), over the window `[end − window_days, end)`:

    * raw value `r_k` of every dim: event counts from `user_event_counts` (named events by `transform`, the rest
      by `murmurHash3_32(event) % buckets` unless excluded), property sums from `events` (bots excluded), session
      metrics from `sessions` (bots excluded, by session start), active days from `user_event_counts`, and the
      latest User Store value from `user_kv_changes`; rates are multiplied by `scale_k = 1 / window_days`;
    * `f_k = sign(r_k) · log1p(|r_k|)` (`log1p*` transforms) or `r_k` (`tfidf_l2`);
    * `z_k = (f_k − mu_k) / sigma_k` with the model's frozen `mu`/`sigma` (`log1p`: 0 and 1; `tfidf_l2`: 0 and
      1 / idf_k, then the row is L2-normalized);
    * the PCA projection `y_j = Σ_k (z_k − mean_k) · components_jk` when the model has one, else `y = z`;
    * `cluster` = 1 + the index of the nearest centroid (squared Euclidean, ties to the lower), 0 without clusters.

  Users need at least `min_events` events in the window (`user_event_counts`). Statistics: `mu`/`sigma` are the
  mean and population standard deviation of `f` over every such user (`sigma` 0 → 1), `idf_k = ln((1 + N) /
  (1 + df_k)) + 1`. Model artifacts are inlined into the statement as literals (≤ 64 × 256 values each).
  """
  alias Ket.Behavior.Definition
  alias Ket.Error
  alias Ket.Query.{Executor, Prop}

  @settings [max_execution_time: 1800, max_query_size: 16_000_000]
  @timeout 1_830_000

  @type ctx :: %{conn: term(), database: String.t(), canon_fn: String.t(), env_id: String.t()}
  @type window :: %{start: Date.t(), end: Date.t(), since: integer() | nil}

  # ---- the raw feature map ----

  @doc "Dims of a normalized definition: `{feature, first 1-based index}` per feature, and the per-dim scale."
  @spec layout(Definition.t()) :: {[{map(), pos_integer()}], [float()]}
  def layout(d) do
    days = d["window_days"]

    {feats, _} =
      Enum.map_reduce(d["features"], 1, fn f, i -> {{f, i}, i + length(Definition.names([f]))} end)

    scale =
      Enum.flat_map(d["features"], fn f ->
        n = length(Definition.names([f]))
        List.duplicate(if(rate?(f), do: 1 / days, else: 1.0), n)
      end)

    {feats, scale}
  end

  defp rate?(%{"kind" => k}) when k in ~w(event_rate event_hash property_sum), do: true
  defp rate?(%{"kind" => "session", "metric" => "sessions_per_day"}), do: true
  defp rate?(_), do: false

  @doc "`{sql, params}`: one row per user with `u` (canonical UUID), `m` (sumMap of dim → raw sum), `n` (events)."
  @spec inner(Definition.t(), ctx(), window()) :: {String.t(), map()}
  def inner(d, ctx, w) do
    {feats, _} = layout(d)
    %{database: db, canon_fn: canon} = ctx
    uf = fn expr -> if w.since, do: " AND #{expr} IN (#{active(ctx)})", else: "" end
    window = "{start:Date} AND day < {end:Date}"

    {named, params} = named_events(feats)

    events = """
    SELECT #{canon}(user_id) AS u, toUInt16(#{event_key(feats, named)}) AS k, toFloat64(sum(count)) AS v,
      toUInt64(sum(count)) AS p
    FROM #{db}.user_event_counts
    WHERE env_id = {env:UUID} AND day >= #{window}#{uf.("#{canon}(user_id)")}
    GROUP BY u, k
    """

    {props, params} =
      feats
      |> Enum.filter(&match?({%{"kind" => "property_sum"}, _}, &1))
      |> Enum.with_index()
      |> Enum.map_reduce(params, fn {{f, i}, j}, params ->
        {:ok, ref} = Prop.resolve("event", f["property"])
        {_, _, num} = Prop.exprs(ref)

        sql = """
        SELECT #{canon}(user_id) AS u, toUInt16(#{i}) AS k, toFloat64(sum(ifNull(#{num}, 0))) AS v, toUInt64(0) AS p
        FROM #{db}.events
        WHERE env_id = {env:UUID} AND event = {pe#{j}:String} AND toDate(ts) >= {start:Date}
          AND toDate(ts) < {end:Date} AND is_bot = 0#{uf.("#{canon}(user_id)")}
        GROUP BY u
        """

        {sql, Map.put(params, "pe#{j}", f["event"])}
      end)

    {kv, params} = kv_source(feats, ctx, uf, params)

    sources =
      [events] ++
        props ++ session_source(feats, ctx, uf) ++ active_days(feats, ctx, uf, window) ++ kv

    sql = """
    SELECT u, sumMap([k], [v]) AS m, sum(p) AS n FROM (
    #{Enum.join(sources, "UNION ALL\n")}) GROUP BY u HAVING n >= {min:UInt64}
    """

    params =
      Map.merge(params, %{
        "env" => ctx.env_id,
        "start" => w.start,
        "end" => w.end,
        "min" => d["min_events"]
      })

    {sql, if(w.since, do: Map.put(params, "since", w.since), else: params)}
  end

  # canonical users with an event received since `since` (ms): the incremental pass
  defp active(%{database: db, canon_fn: canon}) do
    "SELECT #{canon}(user_id) FROM #{db}.events WHERE env_id = {env:UUID} AND toDate(ts) >= {start:Date} " <>
      "AND received_at >= fromUnixTimestamp64Milli({since:Int64})"
  end

  defp named_events(feats) do
    named = for {%{"kind" => "event_rate", "event" => e}, i} <- feats, do: {e, i}

    {named,
     %{
       "evn" => Enum.map(named, &elem(&1, 0)),
       "evi" => Enum.map(named, &elem(&1, 1)),
       "hx" => hash_exclude(feats)
     }}
  end

  defp hash_exclude(feats) do
    case Enum.find(feats, &match?({%{"kind" => "event_hash"}, _}, &1)) do
      {f, _} -> f["exclude"]
      nil -> []
    end
  end

  # the dim of an event: its event_rate dim, else its hash bucket (unless excluded), else 0 (counted, no dim)
  defp event_key(feats, named) do
    default =
      case Enum.find(feats, &match?({%{"kind" => "event_hash"}, _}, &1)) do
        {f, base} ->
          "toUInt16(if(has({hx:Array(String)}, event), 0, #{base} + murmurHash3_32(event) % #{f["buckets"]}))"

        nil ->
          "toUInt16(0)"
      end

    if named == [],
      do: default,
      else:
        "transform(CAST(event, 'String'), {evn:Array(String)}, {evi:Array(UInt16)}, #{default})"
  end

  @session_aggs %{
    "sessions_per_day" => "count()",
    "avg_duration_s" => "avg(dateDiff('millisecond', s, e)) / 1000",
    "bounce_rate" => "avg(toFloat64(views <= 1 AND dateDiff('millisecond', s, e) < 10000))"
  }

  defp session_source(feats, %{database: db, canon_fn: canon}, uf) do
    tuples =
      for {%{"kind" => "session", "metric" => m}, i} <- feats,
          m != "active_days",
          do: "(toUInt16(#{i}), toFloat64(#{@session_aggs[m]}))"

    if tuples == [] do
      []
    else
      [
        """
        SELECT u, t.1 AS k, t.2 AS v, toUInt64(0) AS p FROM (
          SELECT #{canon}(uid) AS u, [#{Enum.join(tuples, ", ")}] AS ts FROM (
            SELECT session_id, any(user_id) AS uid, min(start_ts) AS s, max(end_ts) AS e,
              sum(pageview_count) + sum(screen_count) AS views, max(is_bot) AS bot
            FROM #{db}.sessions WHERE env_id = {env:UUID}
              -- key-aligned pre-filter (the UUIDv7 time is the session start); HAVING decides exactly
              AND toDate(UUIDv7ToDateTime(session_id)) >= {start:Date} - 1
              AND toDate(UUIDv7ToDateTime(session_id)) < {end:Date} + 1
            GROUP BY session_id
            HAVING bot = 0 AND toDate(s) >= {start:Date} AND toDate(s) < {end:Date}
          ) WHERE 1#{uf.("#{canon}(uid)")}
          GROUP BY u
        ) ARRAY JOIN ts AS t
        """
      ]
    end
  end

  defp active_days(feats, %{database: db, canon_fn: canon}, uf, window) do
    for {%{"kind" => "session", "metric" => "active_days"}, i} <- feats do
      """
      SELECT #{canon}(user_id) AS u, toUInt16(#{i}) AS k, toFloat64(uniqExact(day)) AS v, toUInt64(0) AS p
      FROM #{db}.user_event_counts
      WHERE env_id = {env:UUID} AND day >= #{window}#{uf.("#{canon}(user_id)")}
      GROUP BY u
      """
    end
  end

  # the latest User Store value per (user, key): onehot dims match its JSON text, number dims parse it
  defp kv_source(feats, %{database: db, canon_fn: canon}, uf, params) do
    case for({%{"kind" => "kv"} = f, i} <- feats, do: {f, i}) do
      [] ->
        {[], params}

      kvs ->
        {cases, params} =
          kvs |> Enum.with_index() |> Enum.map_reduce(params, &kv_case/2)

        k = "multiIf(" <> Enum.map_join(cases, ", ", fn {c, e, _} -> "#{c}, #{e}" end) <> ", 0)"
        v = "multiIf(" <> Enum.map_join(cases, ", ", fn {c, _, e} -> "#{c}, #{e}" end) <> ", 0)"

        sql = """
        SELECT u, toUInt16(#{k}) AS k, toFloat64(#{v}) AS v, toUInt64(0) AS p FROM (
          SELECT #{canon}(user_id) AS u, key, argMax(value, version) AS val FROM #{db}.user_kv_changes
          WHERE env_id = {env:UUID} AND key IN {kvk:Array(String)}#{uf.("#{canon}(user_id)")}
          GROUP BY u, key
        ) WHERE k > 0
        """

        {[sql], Map.put(params, "kvk", Enum.map(kvs, fn {f, _} -> f["key"] end))}
    end
  end

  # {condition, dim, value} of one kv feature
  defp kv_case({{%{"encode" => "number"} = f, base}, j}, params),
    do:
      {{"key = {kk#{j}:String}", "#{base}", "ifNotFinite(toFloat64OrZero(val), 0)"},
       Map.put(params, "kk#{j}", f["key"])}

  defp kv_case({{%{"encode" => "onehot"} = f, base}, j}, params) do
    ix = "indexOf({kv#{j}:Array(String)}, val)"

    params =
      Map.merge(params, %{
        "kk#{j}" => f["key"],
        "kv#{j}" => Enum.map(f["values"], &Jason.encode!/1)
      })

    {{"key = {kk#{j}:String}", "if(#{ix} > 0, #{base - 1} + #{ix}, 0)", "1"}, params}
  end

  # ---- the layers over the raw map ----

  # r_ (scaled raw values) and f_ (the transform's f)
  defp raw_layers(d) do
    {_, scale} = layout(d)
    dims = length(scale)

    # clamped and finite: end-user sums can overflow to ±inf, which f32 vectors and the kernels refuse
    "arrayMap((i, s) -> ifNotFinite(least(greatest(coalesce(m.2[indexOf(m.1, toUInt16(i))], 0) * s, -3.0e38), 3.0e38), 0), " <>
      "range(1, #{dims + 1}), #{lit(scale)}) AS r_, " <>
      "#{f_layer(d)} AS f_"
  end

  defp f_layer(d) do
    if d["transform"] in ~w(log1p_zscore log1p),
      do: "arrayMap(v -> sign(v) * log1p(abs(v)), r_)",
      else: "r_"
  end

  # z_, x_ (normalized), y_ (reduced) and c_ (cluster) with a model's frozen stats; `raw` replaces r_ and f_
  defp model_layers(stats, raw \\ nil) do
    z = "arrayMap((v, a, b) -> (v - a) / b, f_, #{lit(stats["mu"])}, #{lit(stats["sigma"])})"

    x =
      if stats["l2"],
        do: "if(L2Norm(z_) = 0, z_, arrayMap(v -> v / L2Norm(z_), z_))",
        else: "z_"

    y =
      case stats["pca"] do
        %{"mean" => mean, "components" => comps} ->
          "arrayMap(c -> arraySum(arrayMap((v, a, w) -> (v - a) * w, x_, #{lit(mean)}, c)), #{lit(comps)})"

        _ ->
          "x_"
      end

    c =
      case stats["clusters"] do
        %{"centroids" => cents} when cents != [] ->
          # no alias inside the expression (DuckDB has none there): the distances are written twice
          ds = "arrayMap(c -> L2SquaredDistance(y_, c), #{lit(cents)})"
          "toUInt16(indexOf(#{ds}, arrayMin(#{ds})))"

        _ ->
          "toUInt16(0)"
      end

    "#{raw || raw_layers(stats["definition"])}, #{z} AS z_, #{x} AS x_, #{y} AS y_, #{c} AS c_"
  end

  @doc "Float literals (shortest round-trip form) of a list or a list of lists."
  @spec lit([number()] | [[number()]]) :: String.t()
  def lit([l | _] = rows) when is_list(l), do: "[" <> Enum.map_join(rows, ", ", &lit/1) <> "]"
  def lit(vals) when is_list(vals), do: "[" <> Enum.map_join(vals, ", ", &num/1) <> "]"

  defp num(v) when is_number(v) do
    f = v * 1.0
    # NaN and infinities never reach here: kernels and statistics refuse or replace them
    :erlang.float_to_binary(f, [:short])
  end

  # ---- statements ----

  @doc """
  Normalization statistics of the window (the first pass): `n` users, and `mu`, `sigma` (with `idf` for
  `tfidf_l2`) as the model stores them; `l2` true for `tfidf_l2`.
  """
  @spec stats(Definition.t(), ctx(), window()) :: {:ok, map()} | {:error, Error.t()}
  def stats(d, ctx, w) do
    {inner, params} = inner(d, ctx, w)

    sql = """
    SELECT count(), avgForEach(f_), stddevPopStableForEach(f_), sumForEach(arrayMap(v -> toFloat64(v > 0), r_))
    FROM (SELECT #{raw_layers(d)} FROM (#{inner}))
    """

    with {:ok, %{rows: [[n, avg, sd, df]]}} <- query(ctx, sql, params) do
      dims = length(Definition.names(d))
      {:ok, normalization(d["transform"], n, pad(avg, dims), pad(sd, dims), pad(df, dims))}
    end
  end

  defp pad(l, dims) when length(l) == dims, do: Enum.map(l, &finite/1)
  defp pad(_, dims), do: List.duplicate(0.0, dims)

  defp finite(v) when is_float(v), do: v
  defp finite(v) when is_integer(v), do: v * 1.0
  defp finite(_), do: 0.0

  @doc false
  def normalization("log1p_zscore", n, avg, sd, _df),
    do: %{
      "n" => n,
      "mu" => avg,
      "sigma" => Enum.map(sd, &if(&1 > 0, do: &1, else: 1.0)),
      "l2" => false
    }

  def normalization("log1p", n, avg, _sd, _df),
    do: %{
      "n" => n,
      "mu" => Enum.map(avg, fn _ -> 0.0 end),
      "sigma" => Enum.map(avg, fn _ -> 1.0 end),
      "l2" => false
    }

  def normalization("tfidf_l2", n, avg, _sd, df) do
    idf = Enum.map(df, &(:math.log((1 + n) / (1 + &1)) + 1))

    %{
      "n" => n,
      "mu" => Enum.map(avg, fn _ -> 0.0 end),
      "sigma" => Enum.map(idf, &(1 / &1)),
      "idf" => idf,
      "l2" => true
    }
  end

  @doc """
  The fit sample: up to `limit` users (deterministic, by `cityHash64` of the id) as packed f32 rows of the
  normalized `x` (`stats` without PCA and clusters).
  """
  @spec sample(map(), ctx(), window(), pos_integer()) ::
          {:ok, binary(), non_neg_integer()} | {:error, Error.t()}
  def sample(stats, ctx, w, limit) do
    d = stats["definition"]
    dims = length(Definition.names(d))
    {inner, params} = inner(d, ctx, w)
    cols = Enum.map_join(1..dims, ", ", &"toFloat32(x_[#{&1}])")

    sql = """
    SELECT #{cols} FROM (SELECT u, #{model_layers(Map.drop(stats, ["pca", "clusters"]))} FROM (#{inner}))
    ORDER BY cityHash64(u), u LIMIT {limit:UInt64}
    """

    with {:ok, %{rows: data}} <-
           query(ctx, sql, Map.put(params, "limit", limit), format: "RowBinary", decode: false) do
      bin = packed(data)
      {:ok, bin, div(byte_size(bin), 4 * dims)}
    end
  end

  # ClickHouse returns the RowBinary bytes undecoded; a backend without the format returns rows of floats
  defp packed([row | _] = rows) when is_list(row),
    do: for(r <- rows, v <- r, into: <<>>, do: <<v::float-32-little>>)

  defp packed(data), do: IO.iodata_to_binary(data)

  @doc """
  Writes the vectors of every user of the window (or, with `since`, of users active since then); the count. A full
  write then deletes the space's older rows in the env (users who left the window, merged ids).
  """
  @spec insert(map(), ctx(), window(), %{space: String.t(), model_version: pos_integer()}) ::
          {:ok, non_neg_integer()} | {:error, Error.t()}
  def insert(stats, ctx, w, %{space: space, model_version: mv}) do
    {inner, params} = inner(stats["definition"], ctx, w)

    sql = """
    INSERT INTO #{ctx.database}.user_behavior_vectors
      (env_id, space_id, model_version, window_end, user_id, vec, cluster, version)
    SELECT {env:UUID}, {space:UUID}, {mv:UInt32}, {end:Date}, u, arrayMap(v -> toFloat32(v), y_), c_, {ver:UInt64}
    FROM (SELECT u, #{model_layers(stats)} FROM (#{inner}))
    """

    params = Map.merge(params, %{"space" => space, "mv" => mv})

    count = """
    SELECT count() FROM #{ctx.database}.user_behavior_vectors
    WHERE env_id = {env:UUID} AND space_id = {space:UUID} AND version = {ver:UInt64}
    """

    with {:ok, ver} <- next_version(ctx, params),
         params = Map.put(params, "ver", ver),
         {:ok, _} <- query(ctx, sql, params),
         {:ok, %{rows: [[n]]}} <- query(ctx, count, Map.take(params, ["env", "space", "ver"])),
         :ok <- drop_older(ctx, w, params) do
      {:ok, n}
    end
  end

  # above every stored row of the space, so a job node whose clock lags still wins FINAL and drop_older
  defp next_version(ctx, params) do
    sql = """
    SELECT max(version) FROM #{ctx.database}.user_behavior_vectors
    WHERE env_id = {env:UUID} AND space_id = {space:UUID}
    """

    with {:ok, %{rows: [[top]]}} <- query(ctx, sql, Map.take(params, ["env", "space"])),
         do: {:ok, max((top || 0) + 1, System.os_time(:microsecond))}
  end

  # a full run rewrote every user of the window: older rows are users who left it or merged ids
  defp drop_older(_ctx, %{since: since}, _params) when is_integer(since), do: :ok

  defp drop_older(ctx, _w, params) do
    sql = """
    DELETE FROM #{ctx.database}.user_behavior_vectors
    WHERE env_id = {env:UUID} AND space_id = {space:UUID} AND version < {ver:UInt64}
    """

    with {:ok, _} <- query(ctx, sql, Map.take(params, ["env", "space", "ver"])), do: :ok
  end

  # ---- per-unit windows (policy deltas, 05 §8.6.3) ----

  # session averages keep their numerator at the dim and their session count at dim + @den until the window cut
  @den 32_768

  @doc """
  `{sql, params}`: one row per row of `units` (a table expression of the caller's statement with `u` canonical
  UUID, `wk` UInt32 key, `s`/`e` Dates) with `u`, `wk`, `vec` (Array(Float64): the model's normalized and reduced
  vector of the user's behavior in `[s, e)`) and `cl` (its cluster, 0 without clusters). Rates are per day of the
  unit's own window (`e − s` days), User Store dims take the latest value written before `e`, and a unit without
  an event in its window gets the vector of zero raw values (no `min_events`). Only data in `[w.lo, w.hi)` is
  read (Dates covering every window). `params` holds `env` and the window parameters; the caller adds its own.
  """
  @spec windowed(map(), ctx(), String.t(), %{lo: Date.t(), hi: Date.t()}) :: {String.t(), map()}
  def windowed(stats, ctx, units, w) do
    d = stats["definition"]
    {feats, _} = layout(d)
    %{database: db, canon_fn: canon} = ctx
    {named, params} = named_events(feats)
    mine = "u IN (SELECT u FROM #{units})"

    events = """
    SELECT #{canon}(user_id) AS u, day, toUInt16(#{event_key(feats, named)}) AS k, toFloat64(sum(count)) AS v
    FROM #{db}.user_event_counts
    WHERE env_id = {env:UUID} AND day >= {wlo:Date} AND day < {whi:Date}
    GROUP BY u, day, k HAVING #{mine}
    """

    {props, params} =
      feats
      |> Enum.filter(&match?({%{"kind" => "property_sum"}, _}, &1))
      |> Enum.with_index()
      |> Enum.map_reduce(params, fn {{f, i}, j}, params ->
        {:ok, ref} = Prop.resolve("event", f["property"])
        {_, _, num} = Prop.exprs(ref)

        sql = """
        SELECT #{canon}(user_id) AS u, toDate(ts) AS day, toUInt16(#{i}) AS k,
          toFloat64(sum(ifNull(#{num}, 0))) AS v
        FROM #{db}.events
        WHERE env_id = {env:UUID} AND event = {wpe#{j}:String} AND toDate(ts) >= {wlo:Date}
          AND toDate(ts) < {whi:Date} AND is_bot = 0
        GROUP BY u, day HAVING #{mine}
        """

        {sql, Map.put(params, "wpe#{j}", f["event"])}
      end)

    additive =
      [events] ++ props ++ windowed_sessions(feats, ctx, mine) ++ windowed_days(feats, ctx, mine)

    {kv, params} = windowed_kv(feats, ctx, units, params)

    raw = """
    SELECT ou, ow, sumMap([k], [v]) AS m FROM (
      SELECT pu.u AS ou, pu.wk AS ow, t.k AS k, t.v AS v
      FROM (#{Enum.join(additive, "UNION ALL\n")}) AS t
      INNER JOIN #{units} AS pu ON t.u = pu.u
      WHERE t.day >= pu.s AND t.day < pu.e
    #{kv}) GROUP BY ou, ow
    """

    sql = """
    SELECT u, wk, arrayMap(v -> toFloat64(v), y_) AS vec, c_ AS cl FROM (
      SELECT u, wk, #{model_layers(stats, windowed_raw(d, feats))}
      FROM (
        SELECT pu.u AS u, pu.wk AS wk, r.m AS m, toFloat64(greatest(dateDiff('day', pu.s, pu.e), 1)) AS wd_
        FROM #{units} AS pu
        LEFT JOIN (#{raw}) AS r ON r.ou = pu.u AND r.ow = pu.wk
      )
    )
    """

    {sql, Map.merge(params, %{"env" => ctx.env_id, "wlo" => w.lo, "whi" => w.hi})}
  end

  # r_ and f_ over a window's map: rates per day of the unit's window, session averages from their two parts
  defp windowed_raw(d, feats) do
    rates =
      Enum.flat_map(d["features"], &List.duplicate(rate?(&1), length(Definition.names([&1]))))

    # a missing dim is 0 (ClickHouse's out-of-range element; DuckDB's is NULL, which least/greatest skip)
    get = fn i -> "coalesce(m.2[indexOf(m.1, toUInt16(#{i}))], 0)" end

    avg =
      for {%{"kind" => "session", "metric" => mt}, i} <- feats,
          mt in ~w(avg_duration_s bounce_rate),
          into: MapSet.new(),
          do: i

    exprs =
      rates
      |> Enum.with_index(1)
      |> Enum.map(fn {rate, i} ->
        v =
          cond do
            MapSet.member?(avg, i) ->
              "if(#{get.(i + @den)} = 0, 0, #{get.(i)} / #{get.(i + @den)})"

            rate ->
              "#{get.(i)} / wd_"

            true ->
              get.(i)
          end

        "ifNotFinite(least(greatest(toFloat64(#{v}), -3.0e38), 3.0e38), 0)"
      end)

    "[#{Enum.join(exprs, ", ")}] AS r_, #{f_layer(d)} AS f_"
  end

  # per session (bots excluded, by start day): the session count, the duration and bounce numerators and their
  # session counts
  defp windowed_sessions(feats, %{database: db, canon_fn: canon}, mine) do
    tuples =
      Enum.flat_map(feats, fn
        {%{"kind" => "session", "metric" => "sessions_per_day"}, i} ->
          ["(toUInt16(#{i}), toFloat64(1))"]

        {%{"kind" => "session", "metric" => "avg_duration_s"}, i} ->
          [
            "(toUInt16(#{i}), toFloat64(dateDiff('millisecond', s, e) / 1000))",
            "(toUInt16(#{i + @den}), toFloat64(1))"
          ]

        {%{"kind" => "session", "metric" => "bounce_rate"}, i} ->
          [
            "(toUInt16(#{i}), toFloat64(views <= 1 AND dateDiff('millisecond', s, e) < 10000))",
            "(toUInt16(#{i + @den}), toFloat64(1))"
          ]

        _ ->
          []
      end)

    if tuples == [] do
      []
    else
      [
        """
        SELECT u, day, t.1 AS k, toFloat64(sum(t.2)) AS v FROM (
          SELECT #{canon}(uid) AS u, toDate(s) AS day, [#{Enum.join(tuples, ", ")}] AS ts FROM (
            SELECT session_id, any(user_id) AS uid, min(start_ts) AS s, max(end_ts) AS e,
              sum(pageview_count) + sum(screen_count) AS views, max(is_bot) AS bot
            FROM #{db}.sessions WHERE env_id = {env:UUID}
              AND toDate(UUIDv7ToDateTime(session_id)) >= {wlo:Date} - 1
              AND toDate(UUIDv7ToDateTime(session_id)) < {whi:Date} + 1
            GROUP BY session_id
            HAVING bot = 0 AND toDate(s) >= {wlo:Date} AND toDate(s) < {whi:Date}
          ) WHERE #{mine}
        ) ARRAY JOIN ts AS t
        GROUP BY u, day, k
        """
      ]
    end
  end

  defp windowed_days(feats, %{database: db, canon_fn: canon}, mine) do
    for {%{"kind" => "session", "metric" => "active_days"}, i} <- feats do
      """
      SELECT #{canon}(user_id) AS u, day, toUInt16(#{i}) AS k, toFloat64(1) AS v
      FROM #{db}.user_event_counts
      WHERE env_id = {env:UUID} AND day >= {wlo:Date} AND day < {whi:Date}
      GROUP BY u, day HAVING #{mine}
      """
    end
  end

  # the latest User Store value per (unit, key) written before the window's end: a UNION ALL branch of `raw`
  defp windowed_kv(feats, %{database: db, canon_fn: canon}, units, params) do
    case for({%{"kind" => "kv"} = f, i} <- feats, do: {f, i}) do
      [] ->
        {"", params}

      kvs ->
        {cases, params} = kvs |> Enum.with_index() |> Enum.map_reduce(params, &kv_case/2)
        k = "multiIf(" <> Enum.map_join(cases, ", ", fn {c, e, _} -> "#{c}, #{e}" end) <> ", 0)"
        v = "multiIf(" <> Enum.map_join(cases, ", ", fn {c, _, e} -> "#{c}, #{e}" end) <> ", 0)"

        sql = """
        UNION ALL
        SELECT ou, ow, toUInt16(#{k}) AS k, toFloat64(#{v}) AS v FROM (
          SELECT pu.u AS ou, pu.wk AS ow, t.key AS key, argMax(t.value, t.version) AS val
          FROM (
            SELECT #{canon}(user_id) AS u, key, value, version, toDate(ts) AS day FROM #{db}.user_kv_changes
            WHERE env_id = {env:UUID} AND key IN {kvk:Array(String)} AND toDate(ts) < {whi:Date}
          ) AS t
          INNER JOIN #{units} AS pu ON t.u = pu.u
          WHERE t.day < pu.e
          GROUP BY ou, ow, key
        ) WHERE k > 0
        """

        {sql, Map.put(params, "kvk", Enum.map(kvs, fn {f, _} -> f["key"] end))}
    end
  end

  @doc "Removes every vector of a space in the env (a deleted space)."
  @spec purge(ctx(), String.t()) :: :ok | {:error, Error.t()}
  def purge(ctx, space) do
    sql =
      "DELETE FROM #{ctx.database}.user_behavior_vectors WHERE env_id = {env:UUID} AND space_id = {space:UUID}"

    with {:ok, _} <- query(ctx, sql, %{"env" => ctx.env_id, "space" => space}), do: :ok
  end

  @insert ~r/\A\s*INSERT INTO\s+(\S+)\s*\(([^)]*)\)\s*(.*)\z/s
  @delete ~r/\A\s*DELETE FROM\s+(\S+)\s+WHERE\s+(.*)\z/s

  @doc """
  Runs a statement of this module or `Ket.Policies` on `ctx.conn`. `INSERT INTO t (cols) …` and `DELETE FROM t
  WHERE …` go through `Ket.Analytics.insert_select/3` and `delete/3`, so each backend writes them its way
  (DuckDB's read connections run SELECTs only; its writer keeps the table layout).
  """
  def query(ctx, sql, params, opts \\ []) do
    case run({sql, params}, [conn: ctx.conn] ++ [settings: @settings, timeout: @timeout] ++ opts) do
      {:ok, _} = ok -> ok
      :ok -> {:ok, %{rows: [], num_rows: nil}}
      {:error, %Ket.Analytics.Error{} = e} -> {:error, Executor.map_error(e)}
      {:error, e} -> {:error, Error.ch_unavailable(__MODULE__, e)}
    end
  catch
    :exit, e -> {:error, Error.ch_unavailable(__MODULE__, {:exit, e})}
  end

  defp run({sql, params}, opts) do
    cond do
      m = Regex.run(@insert, sql) ->
        [_, table, cols, body] = m
        columns = cols |> String.split(",") |> Enum.map(&String.trim/1)
        Ket.Analytics.insert_select(table, {body, params}, [columns: columns] ++ opts)

      m = Regex.run(@delete, sql) ->
        [_, table, where] = m
        Ket.Analytics.delete(table, {where, params}, opts)

      true ->
        Ket.Analytics.query({sql, params}, opts)
    end
  end
end
