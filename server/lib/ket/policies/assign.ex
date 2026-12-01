defmodule Ket.Policies.Assign do
  @moduledoc """
  One assignment run of a policy (05 §8.6.2, B4): a ClickHouse `INSERT … SELECT` over `user_behavior_vectors` (the
  vectors of the policy model's space model version) scores every user with the model's linear scorers
  (`Ket.Policies.Score`; cosine policies are scored directly) and writes one `policy_assignments` row per user; then
  the users whose assignment changed get the reserved User Store entry `$policy.<key>` =
  `{"m": model version, "a": {flag: variant}, "at": ms}` (`Ket.UserKV.put_reserved/5`, idempotent per run). No
  per-user scoring in Elixir.

  Per user, with `g` the scorers' gains and `σ` their uncertainties: the best scorer with `g > 0` and
  `g > min_margin_z · σ`, else control. Caps (`caps`: max share of the run's users per `flag.variant`): users whose
  best holds a capped variant are ranked by margin and those past the cap take their best scorer without a capped
  variant (else control). shortcut: caps are enforced within one run (a full run covers everyone; an hourly run only
  its new users), and a capped user's second choice is not re-checked against other caps' fill.

  Hysteresis against the previous assignment (the latest row up to the last completed run, `done_ms`): a user
  switches only when the current assignment is older than `min_dwell_days` and the new margin beats the current
  one's (under the new model) by `hysteresis` × |current|, or at once when the current one is no longer servable
  (not in the scorer set) or the user has none. `since` keeps when the current assignment began. Only users whose
  assignment key changed are written to the User Store; a user without an entry whose assignment is control keeps
  getting the rule's fallback.

  The `policies.decide:<key>` hook (`spec.decide`, 03 §6.2): the changed users go to it in batches of
  1000 (`userId`, `dims` (the vector by dim name), `current` (the previous assignment or nil), `scores`: the
  model's best 8 `{assignment, margin}` on the vector) before their User Store write. It returns overrides by user
  id: an assignment (`{flag: variant}`, candidate flags and variants only, missing flags keep the model's choice)
  or nil (the rule's fallback: the entry's `a` is `{}`); an override that adds a capped variant past its cap
  (`cap × users of the run`), names an unknown flag, variant or user is ignored (`invalid`). Overrides are written
  as a correction row at the run's time + 1 ms (`done_ms`), so hysteresis, `latest/4` and explain see them. A
  failed hook fails the run (the job retries) unless `spec.last_attempt`, then the model's choice stands
  (`failed` batches).

  Modes: `:full` (every user; a previous non-control assignment of a user who has no vector any more becomes
  control) and `:incremental` (only vectors newer than the watermark, the hourly run for newly scored users).
  """
  alias Ket.Behavior.Compute
  alias Ket.Policies.Score

  @page 5000
  @decide_page 1000
  @zero "00000000-0000-0000-0000-000000000000"
  @concurrency 16
  @none "-1e300"

  @type summary :: %{
          run_ms: integer(),
          scored: non_neg_integer(),
          changed: non_neg_integer(),
          written: non_neg_integer(),
          skipped: non_neg_integer(),
          watermark: non_neg_integer(),
          decide: map() | nil
        }

  @doc """
  Runs one assignment. `spec`: `env_id` (Ket id), `policy` (`Ket.Policies.Policy`), `model` (`Ket.Policies.Model`
  with `scorers`), `mode`, `done_ms` (the last completed run, 0 = none), `watermark` (vector version scored up to),
  `now_ms`, and `write_kv: false` (the B4 harness: the ClickHouse part only). `ctx`: the ClickHouse context.
  """
  @spec run(map(), Compute.ctx()) :: {:ok, summary()} | {:error, Ket.Error.t()}
  def run(spec, ctx) do
    meta = spec.model.diagnostics["scoring"] || %{}
    by = Enum.group_by(spec.model.scorers || [], & &1["cluster"])
    params = params(spec, ctx)

    with {:ok, wmax} <- watermark(ctx, params),
         params = Map.put(params, "wmax", wmax),
         {:ok, _} <- Compute.query(ctx, insert_scored(spec, ctx, meta, by), params),
         {:ok, _} <- stale(spec, ctx, meta, params),
         {:ok, scored, changed} <- counts(ctx, params),
         {:ok, kv} <-
           if(spec[:write_kv] == false,
             do: {:ok, %{written: 0, skipped: 0}},
             else: write_kv(spec, ctx, params)
           ) do
      {:ok,
       %{
         run_ms: spec.now_ms,
         done_ms: if(kv[:overridden], do: spec.now_ms + 1, else: spec.now_ms),
         scored: scored,
         changed: changed,
         written: kv.written,
         skipped: kv.skipped,
         watermark: max(wmax, spec.watermark || 0),
         decide: kv[:decide]
       }}
    end
  end

  defp params(spec, ctx) do
    d = spec.policy.definition

    %{
      "env" => ctx.env_id,
      "space" => uuid(d["space"], "bsp"),
      "pol" => uuid(spec.policy.id, "pol"),
      "mv" => spec.model.space_model_version,
      "model" => spec.model.version,
      "run" => spec.now_ms,
      "done" => spec.done_ms || 0,
      "wmin" => if(spec.mode == :incremental, do: spec.watermark || 0, else: 0),
      "z" => d["min_margin_z"] * 1.0,
      "h" => d["hysteresis"] * 1.0,
      "dwell" => d["min_dwell_days"] * 86_400_000
    }
  end

  defp watermark(ctx, params) do
    sql = """
    SELECT max(version) FROM #{ctx.database}.user_behavior_vectors FINAL
    WHERE env_id = {env:UUID} AND space_id = {space:UUID} AND model_version = {mv:UInt32}
    """

    with {:ok, %{rows: [[w]]}} <- Compute.query(ctx, sql, params), do: {:ok, w || 0}
  end

  # ---- the scored users ----

  defp vectors(ctx) do
    """
    SELECT user_id AS u, arrayMap(x -> toFloat64(x), vec) AS vec, cluster
    FROM #{ctx.database}.user_behavior_vectors FINAL
    WHERE env_id = {env:UUID} AND space_id = {space:UUID} AND model_version = {mv:UInt32}
      AND version > {wmin:UInt64} AND version <= {wmax:UInt64}
    """
  end

  defp prev(ctx, only_scored?) do
    scope = if only_scored?, do: "AND user_id IN (SELECT u FROM vu)", else: ""

    """
    SELECT user_id AS u, argMax(assignment, ts) AS pa, argMax(since, ts) AS psince, toUInt8(1) AS ph
    FROM #{ctx.database}.policy_assignments
    WHERE env_id = {env:UUID} AND policy_id = {pol:UUID}
      AND ts <= fromUnixTimestamp64Milli({done:Int64}, 'UTC') #{scope}
    GROUP BY u
    """
  end

  defp insert_scored(spec, ctx, meta, by) do
    flags = meta["flags"] || []
    controls = meta["controls"] || %{}
    clusters = meta["clusters"] || [0]
    global = Map.get(by, 0, [])
    keys = Enum.map(global, & &1["key"])
    ctrl_key = Score.key(flags, controls)
    caps = caps(spec.policy.definition["caps"] || %{}, global)
    unc = uncapped(caps, length(global))

    # no previous row: ph is 0 (an outer join gives NULL on DuckDB, which also binds a bare `ph` to the column
    # p.ph before the alias, hence coalesce(p.ph, 0) in place)
    """
    INSERT INTO #{ctx.database}.policy_assignments
      (env_id, policy_id, model_version, ts, user_id, assignment, margin, sigma, cluster, changed, since)
    WITH vu AS (#{vectors(ctx)}),
    sc AS (
      SELECT u, cluster, g_, s_, mg_,
        if(arrayMax(mg_) > #{@none}, indexOf(mg_, arrayMax(mg_)), 0) AS best,
        arrayMap((g, k) -> if(k = 1, g, #{@none}), mg_, #{ints(unc)}) AS ug_,
        if(arrayMax(ug_) > #{@none}, indexOf(ug_, arrayMax(ug_)), 0) AS best_unc
      FROM (
        SELECT u, cluster, g_, s_,
          arrayMap((g, s) -> if(g > 0 AND g > {z:Float64} * s, g, #{@none}), g_, s_) AS mg_
        FROM (
          SELECT u, cluster, greatest(indexOf(#{ints(clusters)}, cluster), 1) AS ci,
            #{gains(meta, clusters, by)}
          FROM vu
        )
      )
    ),
    cp AS (#{capped(caps)}),
    pv AS (#{prev(ctx, spec.mode == :incremental)}),
    fin AS (
      SELECT c.u AS u, c.cluster AS cluster, c.g_ AS g_, c.s_ AS s_, c.fidx AS fidx, coalesce(p.ph, 0) AS ph,
        p.psince AS psince, arrayStringConcat(arrayMap(f -> p.pa[f], #{strs(flags)}), '|') AS pkey,
        if(coalesce(p.ph, 0) = 0, #{str(ctrl_key)}, pkey) AS ckey,
        indexOf(#{strs(keys)}, ckey) AS pidx,
        if(ckey = #{str(ctrl_key)}, 0, if(pidx = 0, #{@none}, arrayElement(c.g_, pidx))) AS gcur,
        if(c.fidx = 0, 0, arrayElement(c.g_, c.fidx)) AS gnew,
        coalesce(p.ph, 0) = 0 OR (ckey != #{str(ctrl_key)} AND pidx = 0)
          OR (toUnixTimestamp64Milli(p.psince) <= {run:Int64} - {dwell:Int64}
            AND gnew >= gcur + {h:Float64} * abs(gcur)) AS sw,
        if(sw, c.fidx, pidx) AS widx,
        arrayElement(#{strs([ctrl_key | keys])}, widx + 1) AS wkey
      FROM cp AS c
      LEFT JOIN pv AS p ON p.u = c.u
    )
    SELECT {env:UUID}, {pol:UUID}, {model:UInt32}, fromUnixTimestamp64Milli({run:Int64}, 'UTC'), u,
      arrayElement(#{maps(flags, [controls | Enum.map(global, & &1["assignment"])])}, widx + 1),
      toFloat32(if(widx = 0, 0, arrayElement(g_, widx))), toFloat32(if(widx = 0, 0, arrayElement(s_, widx))),
      cluster, toUInt8(wkey != ckey),
      if(wkey != ckey OR ph = 0, fromUnixTimestamp64Milli({run:Int64}, 'UTC'), psince)
    FROM fin
    """
  end

  # g_ and s_ per scorer of the user's cluster
  defp gains(meta, clusters, by) do
    per = for c <- clusters, do: Map.get(by, c, [])

    if Enum.all?(per, &(&1 == [])),
      do: "CAST([], 'Array(Float64)') AS g_, CAST([], 'Array(Float64)') AS s_",
      else: distance_gains(meta["distance"], meta, per)
  end

  defp distance_gains("cosine", meta, per) do
    tg = cos_targets(meta)
    x = "arrayMap((xv, xd) -> xv + xd, vec, d)"
    deltas = field(per, "delta")

    """
    arrayMap((d, l) -> arraySum(arrayMap((c1, c0, a1) -> a1 * (c1 - c0), #{cos(tg, x)}, #{cos(tg, "vec")},
        #{lit(tg.al)})) - l,
      arrayElement(#{deltas}, ci), arrayElement(#{field(per, "lambda")}, ci)) AS g_,
    arrayMap((d, e) -> sqrt(arraySum(arrayMap((gk, ek) -> gk * gk * ek * ek, #{grad(x, tg)}, e))),
      arrayElement(#{deltas}, ci), arrayElement(#{field(per, "se")}, ci)) AS s_
    """
  end

  defp distance_gains(_distance, _meta, per) do
    """
    arrayMap((b, cc) -> -arraySum(arrayMap((x, y) -> x * y, vec, b)) - cc,
      arrayElement(#{field(per, "beta")}, ci), arrayElement(#{field(per, "c")}, ci)) AS g_,
    arrayMap((a, b) -> sqrt(arraySum(arrayMap((x, p, q) -> (p * x + q) * (p * x + q), vec, a, b))),
      arrayElement(#{field(per, "sa")}, ci), arrayElement(#{field(per, "sb")}, ci)) AS s_
    """
  end

  # one scorer field per cluster, per scorer: a nested literal indexed by the user's cluster
  defp field(per, f), do: lit(Enum.map(per, fn l -> Enum.map(l, & &1[f]) end))

  # the cosine targets: u_jk = w_k m_jk, t_j, |t_j| (weighted) and α_j
  defp cos_targets(meta) do
    targets = meta["targets"] || []
    w = meta["w"] || []
    u = Enum.map(targets, &Enum.zip_with(w, &1["m"], fn a, b -> a * b end))
    t = Enum.map(targets, & &1["t"])
    nt = Enum.zip_with(u, t, fn uj, tj -> :math.sqrt(dot(uj, Enum.map(tj, &(&1 * &1)))) end)
    %{u: u, t: t, nt: nt, al: Enum.map(targets, & &1["weight"])}
  end

  # cos_j(x) per target, as an array expression over x
  defp cos(tg, x) do
    norm = "arraySum(arrayMap((au, ax) -> au * ax * ax, uj, #{x}))"

    "arrayMap((uj, tj, nj) -> if(nj = 0 OR #{norm} = 0, 0, " <>
      "arraySum(arrayMap((bu, bx, bt) -> bu * bx * bt, uj, #{x}, tj)) / (sqrt(#{norm}) * nj)), " <>
      "#{lit(tg.u)}, #{lit(tg.t)}, #{lit(tg.nt)})"
  end

  # ∂G/∂x_k = Σ_j α_j (u_jk t_jk / (|x|_j |t|_j) − cos_j(x) u_jk x_k / |x|_j²), per dim, as an array expression
  defp grad(x, tg) do
    terms =
      for {{uj, tj}, {nj, a}} <- Enum.zip(Enum.zip(tg.u, tg.t), Enum.zip(tg.nt, tg.al)) do
        nx = "sqrt(arraySum(arrayMap((nu, nv) -> nu * nv * nv, #{lit(uj)}, #{x})))"

        cosj =
          "arraySum(arrayMap((cu, cv, ct) -> cu * cv * ct, #{lit(uj)}, #{x}, #{lit(tj)})) / " <>
            "(#{nx} * #{num(nj)})"

        "arrayMap((gu, gx, gt) -> if(#{num(nj)} = 0 OR #{nx} = 0, 0, #{num(a)} * (gu * gt / (#{nx} * " <>
          "#{num(nj)}) - #{cosj} * gu * gx / (#{nx} * #{nx}))), #{lit(uj)}, #{x}, #{lit(tj)})"
      end

    case terms do
      [] ->
        "arrayMap(zv -> toFloat64(0), #{x})"

      [one] ->
        one

      many ->
        args = Enum.map_join(1..length(many), ", ", &"t#{&1}")
        sum = Enum.map_join(1..length(many), " + ", &"t#{&1}")
        "arrayMap((#{args}) -> #{sum}, #{Enum.join(many, ", ")})"
    end
  end

  # the capped variants: users whose best scorer holds one are ranked by margin; past the cap, the best uncapped
  defp capped([]),
    do: "SELECT u, cluster, g_, s_, best AS fidx FROM sc"

  defp capped(caps) do
    hs =
      caps
      |> Enum.with_index(1)
      |> Enum.map_join(", ", fn {{_, _, mask}, j} ->
        "toUInt8(best > 0 AND arrayElement(#{ints(mask)}, best) = 1) AS h#{j}"
      end)

    rs =
      caps
      |> Enum.with_index(1)
      |> Enum.map_join(", ", fn {_, j} ->
        "row_number() OVER (PARTITION BY h#{j} ORDER BY gb DESC, u) AS r#{j}"
      end)

    over =
      caps
      |> Enum.with_index(1)
      |> Enum.map_join(" OR ", fn {{_, share, _}, j} ->
        "(h#{j} = 1 AND r#{j} > #{num(share)} * n_all)"
      end)

    """
    SELECT u, cluster, g_, s_, if(#{over}, best_unc, best) AS fidx FROM (
      SELECT *, #{rs}, count() OVER () AS n_all FROM (
        SELECT u, cluster, g_, s_, best, best_unc, if(best = 0, 0, arrayElement(g_, best)) AS gb, #{hs} FROM sc
      )
    )
    """
  end

  # [{"flag.variant", share, mask over the global scorers}]
  defp caps(caps, scorers) do
    for {fv, share} <- Enum.sort(caps) do
      [flag, variant] = String.split(fv, ".", parts: 2)
      {fv, share, Enum.map(scorers, &if(&1["assignment"][flag] == variant, do: 1, else: 0))}
    end
  end

  # 1 for the scorers that hold no capped variant
  defp uncapped([], n), do: List.duplicate(1, n)

  defp uncapped(caps, _n),
    do:
      caps
      |> Enum.map(&elem(&1, 2))
      |> Enum.zip_with(fn ms -> if(Enum.any?(ms, &(&1 == 1)), do: 0, else: 1) end)

  # ---- full runs: users who lost their vector ----

  defp stale(%{mode: :incremental}, _ctx, _meta, _params), do: {:ok, :skipped}

  defp stale(_spec, ctx, meta, params) do
    flags = meta["flags"] || []
    controls = meta["controls"] || %{}
    ctrl_key = Score.key(flags, controls)

    sql = """
    INSERT INTO #{ctx.database}.policy_assignments
      (env_id, policy_id, model_version, ts, user_id, assignment, margin, sigma, cluster, changed, since)
    WITH pv AS (#{prev(ctx, false)})
    SELECT {env:UUID}, {pol:UUID}, {model:UInt32}, fromUnixTimestamp64Milli({run:Int64}, 'UTC'), u,
      #{map_lit(flags, controls)}, toFloat32(0), toFloat32(0), toUInt16(0), toUInt8(1),
      fromUnixTimestamp64Milli({run:Int64}, 'UTC')
    FROM pv
    WHERE arrayStringConcat(arrayMap(f -> pa[f], #{strs(flags)}), '|') != #{str(ctrl_key)}
      AND u NOT IN (
        SELECT user_id FROM #{ctx.database}.user_behavior_vectors FINAL
        WHERE env_id = {env:UUID} AND space_id = {space:UUID} AND model_version = {mv:UInt32}
      )
    """

    Compute.query(ctx, sql, params)
  end

  defp counts(ctx, params) do
    sql = """
    SELECT count(), countIf(changed = 1) FROM #{ctx.database}.policy_assignments
    WHERE env_id = {env:UUID} AND policy_id = {pol:UUID} AND ts = fromUnixTimestamp64Milli({run:Int64}, 'UTC')
    """

    with {:ok, %{rows: [[n, c]]}} <- Compute.query(ctx, sql, params), do: {:ok, n, c}
  end

  # ---- the User Store writes, for changed users only ----

  defp write_kv(%{decide: decide} = spec, ctx, params) when is_function(decide, 1) do
    with {:ok, caps} <- cap_counts(spec, ctx, params) do
      c = Score.compile(spec.model.scorers, spec.model.diagnostics["scoring"])
      dims = spec[:dims] || []

      st = %{
        written: 0,
        skipped: 0,
        caps: caps,
        compiled: c,
        dims: dims,
        rows: [],
        overridden: false
      }

      st = Map.put(st, :decide, %{batches: 0, overridden: 0, invalid: 0, failed: 0})

      with {:ok, st} <- decide_pages(spec, ctx, params, nil, st) do
        {:ok,
         %{written: st.written, skipped: st.skipped, decide: st.decide, overridden: st.overridden}}
      end
    end
  end

  defp write_kv(spec, ctx, params) do
    with {:ok, {w, s}} <- write_kv(spec, ctx, params, nil, {0, 0}),
         do: {:ok, %{written: w, skipped: s}}
  end

  defp write_kv(spec, ctx, params, after_u, {acc, skip}) do
    sql = """
    SELECT toString(user_id), mapKeys(assignment), mapValues(assignment) FROM #{ctx.database}.policy_assignments
    WHERE env_id = {env:UUID} AND policy_id = {pol:UUID} AND ts = fromUnixTimestamp64Milli({run:Int64}, 'UTC')
      AND changed = 1 AND user_id > {after:UUID}
    ORDER BY user_id
    LIMIT #{@page}
    """

    params = Map.put(params, "after", after_u || "00000000-0000-0000-0000-000000000000")

    with {:ok, %{rows: rows}} <- Compute.query(ctx, sql, params),
         {:ok, s} <-
           put_all(spec, Enum.map(rows, fn [u, ks, vs] -> {u, Map.new(Enum.zip(ks, vs))} end)) do
      tot = {acc + length(rows) - s, skip + s}

      if length(rows) == @page,
        do: write_kv(spec, ctx, params, hd(List.last(rows)), tot),
        else: {:ok, tot}
    end
  end

  # a user the write can never succeed for (User Store quota, invalid value) is skipped and counted; any other
  # failure (unavailable, timeout) fails the run so the job retries it
  defp put_all(spec, entries) do
    key = "$policy." <> spec.policy.key
    idem = "policy:#{spec.policy.id}:#{spec.now_ms}"

    res =
      entries
      |> Task.async_stream(
        fn {u, a} ->
          usr = Ket.ID.encode("usr", Ecto.UUID.dump!(u))
          value = %{"m" => spec.model.version, "a" => a, "at" => spec.now_ms}

          Ket.UserKV.put_reserved(spec.env_id, usr, key, value, idem: idem)
        end,
        max_concurrency: @concurrency,
        ordered: false,
        timeout: 60_000,
        on_timeout: :kill_task
      )
      |> Enum.frequencies_by(fn
        {:ok, {:ok, _}} -> :ok
        {:ok, {:error, %Ket.Error{code: :invalid_input}}} -> :skipped
        _ -> :failed
      end)

    failed = Map.get(res, :failed, 0)

    if failed == 0,
      do: {:ok, Map.get(res, :skipped, 0)},
      else:
        {:error,
         Ket.Error.new(:unavailable, "#{failed} User Store writes of the assignment run failed")}
  end

  # ---- the policies.decide hook ----

  defp decide_pages(spec, ctx, params, after_u, st) do
    params = Map.put(params, "after", after_u || @zero)

    with {:ok, %{rows: rows}} <- Compute.query(ctx, decide_sql(ctx), params),
         {:ok, entries, st} <- decide_batch(spec, rows, st),
         # each page's overrides are flushed now (at run + 1 ms, which no later page reads), not held for the run
         {:ok, _} <- corrections(spec, ctx, st.rows),
         {:ok, s} <- put_all(spec, entries) do
      st = %{
        st
        | written: st.written + length(entries) - s,
          skipped: st.skipped + s,
          rows: [],
          overridden: st.overridden or st.rows != []
      }

      if length(rows) == @decide_page,
        do: decide_pages(spec, ctx, params, hd(List.last(rows)), st),
        else: {:ok, st}
    end
  end

  # one page of the run's changed users with their vector and previous assignment
  defp decide_sql(ctx) do
    """
    WITH pg AS (
      SELECT user_id, assignment, cluster FROM #{ctx.database}.policy_assignments
      WHERE env_id = {env:UUID} AND policy_id = {pol:UUID} AND ts = fromUnixTimestamp64Milli({run:Int64}, 'UTC')
        AND changed = 1 AND user_id > {after:UUID}
      ORDER BY user_id
      LIMIT #{@decide_page}
    )
    SELECT toString(pg.user_id), mapKeys(pg.assignment), mapValues(pg.assignment), pg.cluster, v.vec,
      mapKeys(pv.pa), mapValues(pv.pa), pv.ph
    FROM pg
    LEFT JOIN (
      SELECT user_id, arrayMap(x -> toFloat64(x), vec) AS vec FROM #{ctx.database}.user_behavior_vectors FINAL
      WHERE env_id = {env:UUID} AND space_id = {space:UUID} AND model_version = {mv:UInt32}
        AND user_id IN (SELECT user_id FROM pg)
    ) AS v ON v.user_id = pg.user_id
    LEFT JOIN (
      SELECT user_id AS u, argMax(assignment, ts) AS pa, toUInt8(1) AS ph FROM #{ctx.database}.policy_assignments
      WHERE env_id = {env:UUID} AND policy_id = {pol:UUID} AND ts <= fromUnixTimestamp64Milli({done:Int64}, 'UTC')
        AND user_id IN (SELECT user_id FROM pg)
      GROUP BY u
    ) AS pv ON pv.u = pg.user_id
    ORDER BY pg.user_id
    """
  end

  defp decide_batch(_spec, [], st), do: {:ok, [], st}

  defp decide_batch(spec, rows, st) do
    users =
      for [u, ks, vs, cl, vec, pks, pvs, ph] <- rows do
        %{
          u: u,
          usr: Ket.ID.encode("usr", Ecto.UUID.dump!(u)),
          a: Map.new(Enum.zip(ks, vs)),
          cluster: cl,
          # nil: no vector (an outer join's NULL; ClickHouse fills [])
          vec: vec || [],
          prev: if(ph == 1, do: Map.new(Enum.zip(pks, pvs)))
        }
      end

    batch = Enum.map(users, &hook_user(&1, st))
    st = update_in(st, [:decide, :batches], &(&1 + 1))

    case spec.decide.(batch) do
      {:ok, overrides} when is_map(overrides) ->
        apply_overrides(spec, users, overrides, st)

      {:error, e} ->
        if spec[:last_attempt] == false,
          do: {:error, e},
          else:
            {:ok, Enum.map(users, &{&1.u, &1.a}), update_in(st, [:decide, :failed], &(&1 + 1))}

      _ ->
        {:ok, Enum.map(users, &{&1.u, &1.a}), update_in(st, [:decide, :invalid], &(&1 + 1))}
    end
  end

  defp hook_user(u, st) do
    scores =
      if u.vec != [] and length(u.vec) == length(st.compiled.prep.w),
        do:
          Score.scores(st.compiled, u.vec, u.cluster)
          |> Enum.sort_by(&(-&1.margin))
          |> Enum.take(8)
          |> Enum.map(&%{assignment: &1.assignment, margin: &1.margin}),
        else: []

    %{
      userId: u.usr,
      dims: Map.new(Enum.zip(st.dims, u.vec)),
      current: u.prev,
      scores: scores
    }
  end

  # validated overrides replace the model's choice; nil = the fallback (an empty assignment in the entry)
  defp apply_overrides(spec, users, overrides, st) do
    by = Map.new(users, &{&1.usr, &1})
    invalid = Enum.count(Map.keys(overrides), &(not Map.has_key?(by, &1)))
    cands = Map.new(spec.policy.definition["candidates"], &{&1["flag"], &1["variants"]})
    controls = spec.model.diagnostics["scoring"]["controls"] || %{}

    {chosen, st} =
      Enum.map_reduce(users, update_in(st, [:decide, :invalid], &(&1 + invalid)), fn u, st ->
        case Map.fetch(overrides, u.usr) do
          :error -> {{u, u.a, nil}, st}
          {:ok, o} -> override(u, o, cands, controls, st)
        end
      end)

    rows = for {u, _a, {row, _}} <- chosen, do: {u, row}
    entries = for {u, a, extra} <- chosen, do: {u.u, if(extra, do: elem(extra, 1), else: a)}
    {:ok, entries, %{st | rows: rows}}
  end

  defp override(u, nil, _cands, controls, st) do
    st = st |> uncap(u.a) |> update_in([:decide, :overridden], &(&1 + 1))
    {{u, u.a, {Map.merge(u.a, controls), %{}}}, st}
  end

  defp override(u, o, cands, _controls, st) when is_map(o) do
    full = Map.merge(u.a, o)

    valid? =
      Enum.all?(o, fn {f, v} -> is_binary(v) and v in Map.get(cands, f, []) end) and
        map_size(o) > 0

    case valid? && recap(st, u.a, full) do
      {:ok, st} when full != u.a ->
        {{u, u.a, {full, full}}, update_in(st, [:decide, :overridden], &(&1 + 1))}

      {:ok, st} ->
        {{u, u.a, nil}, st}

      _ ->
        {{u, u.a, nil}, update_in(st, [:decide, :invalid], &(&1 + 1))}
    end
  end

  defp override(u, _o, _cands, _controls, st),
    do: {{u, u.a, nil}, update_in(st, [:decide, :invalid], &(&1 + 1))}

  # cap fill (05 §8.6.2): `{held, limit}` per capped `flag.variant` over the run's users
  defp recap(st, old, new) do
    Enum.reduce_while(st.caps, {:ok, st}, fn {fv, {held, limit}}, {:ok, acc} ->
      [f, v] = String.split(fv, ".", parts: 2)

      case {old[f] == v, new[f] == v} do
        {false, true} when held + 1 > limit -> {:halt, :capped}
        {false, true} -> {:cont, {:ok, put_in(acc, [:caps, fv], {held + 1, limit})}}
        {true, false} -> {:cont, {:ok, put_in(acc, [:caps, fv], {held - 1, limit})}}
        _ -> {:cont, {:ok, acc}}
      end
    end)
  end

  defp uncap(st, old) do
    Enum.reduce(st.caps, st, fn {fv, {held, limit}}, acc ->
      [f, v] = String.split(fv, ".", parts: 2)
      if old[f] == v, do: put_in(acc, [:caps, fv], {held - 1, limit}), else: acc
    end)
  end

  defp cap_counts(spec, ctx, params) do
    caps = Enum.sort(spec.policy.definition["caps"] || %{})

    if caps == [] do
      {:ok, %{}}
    else
      held =
        Enum.map_join(caps, ", ", fn {fv, _} ->
          [f, v] = String.split(fv, ".", parts: 2)
          "countIf(assignment[#{str(f)}] = #{str(v)})"
        end)

      sql = """
      SELECT count(), [#{held}] FROM #{ctx.database}.policy_assignments
      WHERE env_id = {env:UUID} AND policy_id = {pol:UUID} AND ts = fromUnixTimestamp64Milli({run:Int64}, 'UTC')
      """

      with {:ok, %{rows: [[n, counts]]}} <- Compute.query(ctx, sql, params) do
        {:ok,
         Map.new(Enum.zip(caps, counts), fn {{fv, share}, h} -> {fv, {h, floor(share * n)}} end)}
      end
    end
  end

  # the overridden users' rows, 1 ms after the run's: the latest row up to the completed run is the override
  defp corrections(_spec, _ctx, []), do: {:ok, :none}

  defp corrections(spec, ctx, rows) do
    flags = spec.model.diagnostics["scoring"]["flags"] || []

    values =
      Enum.map_join(rows, ", ", fn {u, a} ->
        "({env:UUID}, {pol:UUID}, {model:UInt32}, fromUnixTimestamp64Milli({run1:Int64}, 'UTC'), " <>
          "toUUID(#{str(u.u)}), #{map_lit(flags, a)}, toFloat32(0), toFloat32(0), toUInt16(#{u.cluster}), " <>
          "toUInt8(1), fromUnixTimestamp64Milli({run:Int64}, 'UTC'))"
      end)

    sql = """
    INSERT INTO #{ctx.database}.policy_assignments
      (env_id, policy_id, model_version, ts, user_id, assignment, margin, sigma, cluster, changed, since)
    VALUES #{values}
    """

    Compute.query(ctx, sql, Map.merge(params(spec, ctx), %{"run1" => spec.now_ms + 1}))
  end

  # ---- reads ----

  @doc """
  The user's latest row up to the completed run `done_ms`: `%{assignment, margin, sigma, cluster, since, changed,
  model_version, at}` or nil. `usr` is a `usr_` id (merged ids resolve).
  """
  @spec latest(Compute.ctx(), map(), String.t(), integer()) ::
          {:ok, map() | nil} | {:error, Ket.Error.t()}
  def latest(ctx, policy, usr, done_ms) do
    sql = """
    SELECT mapKeys(assignment), mapValues(assignment), margin, sigma, cluster, toUnixTimestamp64Milli(since), changed,
      model_version, toUnixTimestamp64Milli(ts)
    FROM #{ctx.database}.policy_assignments
    WHERE env_id = {env:UUID} AND policy_id = {pol:UUID} AND user_id = #{ctx.canon_fn}({u:UUID})
      AND ts <= fromUnixTimestamp64Milli({done:Int64}, 'UTC')
    ORDER BY ts DESC
    LIMIT 1
    """

    params = %{
      "env" => ctx.env_id,
      "pol" => uuid(policy.id, "pol"),
      "u" => uuid(usr, "usr"),
      "done" => done_ms
    }

    case Compute.query(ctx, sql, params) do
      {:ok, %{rows: [[ks, vs, margin, sigma, cl, since, changed, mv, at]]}} ->
        {:ok,
         %{
           assignment: Map.new(Enum.zip(ks, vs)),
           margin: margin,
           sigma: sigma,
           cluster: cl,
           since: DateTime.from_unix!(since, :millisecond),
           changed: changed == 1,
           model_version: mv,
           at: DateTime.from_unix!(at, :millisecond)
         }}

      {:ok, _} ->
        {:ok, nil}

      error ->
        error
    end
  end

  @doc "A deterministic sample of `n` current vectors of the model's space model: `[{usr_ id, cluster, vec}]`."
  @spec sample(Compute.ctx(), map(), map(), pos_integer()) ::
          {:ok, [{String.t(), non_neg_integer(), [float()]}]} | {:error, Ket.Error.t()}
  def sample(ctx, policy, model, n) do
    sql = """
    SELECT toString(user_id), cluster, arrayMap(v -> toFloat64(v), vec)
    FROM #{ctx.database}.user_behavior_vectors FINAL
    WHERE env_id = {env:UUID} AND space_id = {space:UUID} AND model_version = {mv:UInt32}
    ORDER BY cityHash64(user_id), user_id
    LIMIT {n:UInt64}
    """

    params = %{
      "env" => ctx.env_id,
      "space" => uuid(policy.definition["space"], "bsp"),
      "mv" => model.space_model_version,
      "n" => n
    }

    with {:ok, %{rows: rows}} <- Compute.query(ctx, sql, params) do
      {:ok, for([u, c, vec] <- rows, do: {Ket.ID.encode("usr", Ecto.UUID.dump!(u)), c, vec})}
    end
  end

  # ---- literals ----

  defp lit(l), do: Compute.lit(l)

  defp num(v), do: Compute.lit([v]) |> String.slice(1..-2//1)

  defp dot(a, b), do: Enum.sum(Enum.zip_with(a, b, &(&1 * &2)))

  defp ints([]), do: "CAST([], 'Array(UInt8)')"
  defp ints(l), do: "[" <> Enum.map_join(l, ", ", &Integer.to_string/1) <> "]"

  defp str(s), do: "'" <> (s |> String.replace("\\", "\\\\") |> String.replace("'", "\\'")) <> "'"

  defp strs([]), do: "CAST([], 'Array(String)')"
  defp strs(l), do: "[" <> Enum.map_join(l, ", ", &str/1) <> "]"

  defp map_lit(flags, a),
    do: "map(" <> Enum.map_join(flags, ", ", &"#{str(&1)}, #{str(a[&1] || "")}") <> ")"

  defp maps(flags, list), do: "[" <> Enum.map_join(list, ", ", &map_lit(flags, &1)) <> "]"

  defp uuid(id, prefix) do
    {:ok, bin} = Ket.ID.decode(id, prefix)
    {:ok, u} = Ecto.UUID.load(bin)
    u
  end
end
