defmodule Ket.Messaging.Broadcasts.SendTime do
  @moduledoc """
  Send time of broadcast run recipients (22 §7.3, #419), computed per planning page by
  `Ket.Messaging.Broadcasts.Runs`:

    * `absolute`: every slot is the run's `at`.
    * `recipient_local`: the wall-clock time of `at` in the project's zone, in each recipient's zone (`$timezone`
      user property → the last device zone of the last 90 days → the project's zone → UTC). A time that already
      passed on the day of the phase start goes to the next day when `schedule.sto.window_ms` allows, else the
      phase start. A DST gap moves to its end, an ambiguous time takes the first instant.
    * `sto`: per user an hour-of-week histogram (168 bins, Monday 00:00 first, in the user's zone) of the env's
      `messaging.sto` signal events of the last 90 days (opens marked `$machine` excluded), each weighted and
      decayed with a 30-day half-life; the slot is the highest-scoring 15-minute step of `[start, start +
      window_ms]` (ties: earliest). Users with fewer than `min_signals` signal events get the audience's aggregate
      histogram (`audience_best`, from a deterministic sample of #{2_000} audience members) or the start (`at`).

  The phase start is `at`, except the remainder of `test_then_winner`, which starts `ab.decide_after_ms` later
  (`window_ms + decide_after_ms` later under `recipient_local`, whose test slots spread over the window). The
  test phase never uses STO (22 §7.3): under `sto` its slots are `at`. Holdout slots are `at`. Quiet hours and caps
  still apply at send (`Ket.Messaging.Send`).

  As built: the histogram SQL groups the signal events per user and UTC hour (one query per page of 1 000 users on
  ClickHouse, DuckDB and Doris); the zone binning and decay run here, because ClickHouse takes a constant zone only.
  An hour bucket counts in the local hour of its start (zones with a 30 or 45 minute offset shift by that much).
  """

  alias Ket.Messaging.{Audience, BroadcastRun, QuietHours, Settings}
  alias Ket.Messaging.Journeys.Engine
  alias Ket.Query.Prop

  @quarter_ms 900_000
  @hour_ms 3_600_000
  @day_ms 86_400_000
  @lookback_ms 90 * @day_ms
  @half_life_ms 30 * @day_ms
  @sample 2_000
  @utc "Etc/UTC"

  @type ctx :: map()

  # --- per run ------------------------------------------------------------------------------------------------------

  @doc """
  The send time context of run `r` (computed once per plan job). `best` is the audience histogram an earlier page
  computed (`best/1` of the context goes into the continuation's args), nil to compute it now.
  """
  @spec prepare(BroadcastRun.t(), map(), [number()] | nil) ::
          {:ok, ctx()} | {:error, Ket.Error.t()}
  def prepare(%BroadcastRun{} = r, st, best) do
    s = r.config["schedule"] || %{}
    time = s["time"] || "absolute"
    sto = s["sto"] || %{}

    ctx = %{
      time: time,
      at: r.at,
      window_ms: sto["window_ms"] || @day_ms,
      min_signals: sto["min_signals"] || 3,
      fallback: sto["fallback"] || "audience_best",
      test_then_winner: get_in(r.config, ["ab", "mode"]) == "test_then_winner",
      decide_after_ms: get_in(r.config, ["ab", "decide_after_ms"]) || 14_400_000,
      now: Engine.now(),
      best: nil
    }

    if time == "absolute", do: {:ok, ctx}, else: zoned(r, st, ctx, best)
  end

  defp zoned(r, st, ctx, best) do
    env = Ket.Tenancy.get_environment(r.env_id)
    project_tz = env && project_tz(env.project_id)
    zone = Enum.find([project_tz], &QuietHours.zone?/1) || @utc
    events = Settings.get(env)["sto"]["events"]
    ctx = Map.merge(ctx, %{project_tz: zone, events: events})

    cond do
      ctx.time != "sto" or ctx.fallback != "audience_best" -> {:ok, ctx}
      is_list(best) -> {:ok, %{ctx | best: list_hist(best)}}
      true -> audience_best(r, st, ctx)
    end
  end

  defp project_tz(project_id) do
    case Ket.Tenancy.get_project(project_id) do
      %{timezone: tz} -> tz
      _ -> nil
    end
  end

  defp audience_best(r, st, ctx) do
    with {:ok, ids} <- Audience.sample(r.env_id, r.config["audience"], @sample),
         {:ok, hists} <- hists(st, ctx, ids) do
      {:ok, %{ctx | best: Enum.reduce(hists, %{}, fn {_u, {h, _n}}, acc -> add(acc, h) end)}}
    end
  end

  defp add(a, b), do: Map.merge(a, b, fn _bin, x, y -> x + y end)

  @doc "The audience histogram as a 168-number list (for job args), nil when none."
  @spec best(ctx()) :: [float()] | nil
  def best(%{best: nil}), do: nil
  def best(%{best: h}), do: for(b <- 0..167, do: Map.get(h, b, 0.0))

  defp list_hist(l), do: l |> Enum.with_index() |> Map.new(fn {x, i} -> {i, x} end)

  # --- per page -----------------------------------------------------------------------------------------------------

  @doc """
  Slots of one planning page: `assigned` is `[{usr, {phase, variant}}]`; `{:ok, %{usr => DateTime}}` (a user
  missing from the map sends at `at`).
  """
  @spec slots(ctx(), map(), [{String.t(), {String.t(), String.t()}}]) ::
          {:ok, %{String.t() => DateTime.t()}} | {:error, Ket.Error.t()}
  def slots(%{time: "absolute"}, _st, _assigned), do: {:ok, %{}}
  def slots(_ctx, _st, []), do: {:ok, %{}}

  def slots(ctx, st, assigned) do
    timed = for {u, {phase, _}} <- assigned, phase != "holdout", do: {u, phase}

    with {:ok, zones} <- zones(st, ctx, Enum.map(timed, &elem(&1, 0))),
         {:ok, hists} <- sto_hists(st, ctx, timed, zones) do
      {:ok, Map.new(timed, fn {u, phase} -> {u, slot(ctx, phase, zones[u], hists[u])} end)}
    end
  end

  defp sto_hists(st, %{time: "sto"} = ctx, timed, zones),
    do: hists(st, ctx, for({u, p} <- timed, p != "test", do: u), zones)

  defp sto_hists(_st, _ctx, _timed, _zones), do: {:ok, %{}}

  defp slot(ctx, phase, tz, hist) do
    from = start(ctx, phase)

    case ctx.time do
      "recipient_local" -> local_slot(from, wall(ctx), tz, ctx.window_ms)
      "sto" when phase == "test" -> ctx.at
      "sto" -> sto_slot(ctx, from, tz, hist)
    end
  end

  defp start(%{test_then_winner: true} = ctx, "remainder"),
    do: DateTime.add(ctx.at, remainder_delay(ctx), :millisecond)

  defp start(ctx, _phase), do: ctx.at

  # recipient_local test slots spread over `window_ms` and the decision waits for the last of them
  defp remainder_delay(%{time: "recipient_local"} = ctx), do: ctx.window_ms + ctx.decide_after_ms
  defp remainder_delay(ctx), do: ctx.decide_after_ms

  defp wall(ctx), do: ctx.at |> DateTime.shift_zone!(ctx.project_tz) |> DateTime.to_time()

  defp sto_slot(ctx, from, tz, {h, n}) when n >= ctx.min_signals,
    do: best_slot(h, from, ctx.window_ms, tz)

  defp sto_slot(%{fallback: "audience_best", best: best} = ctx, from, tz, _sparse)
       when is_map(best),
       do: best_slot(best, from, ctx.window_ms, tz)

  defp sto_slot(_ctx, from, _tz, _sparse), do: from

  # --- the model (pure) ---------------------------------------------------------------------------------------------

  @doc "The hour-of-week bin (0..167, Monday 00:00 = 0) of instant `t` in zone `tz`."
  @spec bin(DateTime.t(), String.t()) :: 0..167
  def bin(t, tz) do
    local = DateTime.shift_zone!(t, tz)
    (Date.day_of_week(local) - 1) * 24 + local.hour
  end

  @doc """
  A user's histogram from `[{hour_start_ms, weight, count}]` (UTC hour buckets) in zone `tz` at `now`:
  `{%{bin => decayed score}, signal count}`.
  """
  @spec histogram([{integer(), number(), integer()}], String.t(), DateTime.t()) ::
          {%{(0..167) => float()}, non_neg_integer()}
  def histogram(rows, tz, now) do
    now_ms = DateTime.to_unix(now, :millisecond)

    Enum.reduce(rows, {%{}, 0}, fn {h, w, n}, {acc, total} ->
      score = w * :math.pow(0.5, max(now_ms - h, 0) / @half_life_ms)
      bin = bin(DateTime.from_unix!(h, :millisecond), tz)
      {Map.update(acc, bin, score, &(&1 + score)), total + n}
    end)
  end

  @doc """
  The best slot of histogram `h` in `[from, from + window_ms]` in zone `tz`: the earliest 15-minute step (from
  `from` rounded up) whose local hour scores highest.
  """
  @spec best_slot(map(), DateTime.t(), pos_integer(), String.t()) :: DateTime.t()
  def best_slot(h, from, window_ms, tz) do
    from_ms = DateTime.to_unix(from, :millisecond)
    first = ceil_quarter(from_ms)

    {ms, _, _} =
      first
      |> Stream.iterate(&(&1 + @quarter_ms))
      |> Stream.take_while(&(&1 <= from_ms + window_ms))
      |> Enum.reduce({first, -1.0, %{}}, fn t, {best_t, best_s, offs} ->
        {b, offs} = quarter_bin(t, tz, offs)
        s = Map.get(h, b, 0.0)
        if s > best_s, do: {t, s, offs}, else: {best_t, best_s, offs}
      end)

    DateTime.from_unix!(ms, :millisecond)
  end

  # the bin of `t` with one zone lookup per UTC hour boundary (`offs` caches them); an hour whose two boundaries
  # differ holds an offset change, so its quarters take the exact zone shift
  defp quarter_bin(t, tz, offs) do
    h0 = div(t, @hour_ms) * @hour_ms
    {o0, offs} = offset_at(h0, tz, offs)
    {o1, offs} = offset_at(h0 + @hour_ms, tz, offs)

    if o0 == o1,
      do: {local_bin(t + o0), offs},
      else: {bin(DateTime.from_unix!(t, :millisecond), tz), offs}
  end

  defp offset_at(ms, tz, offs) do
    case offs do
      %{^ms => o} ->
        {o, offs}

      _ ->
        l = ms |> DateTime.from_unix!(:millisecond) |> DateTime.shift_zone!(tz)
        o = (l.utc_offset + l.std_offset) * 1000
        {o, Map.put(offs, ms, o)}
    end
  end

  # 1970-01-01 was a Thursday (bin day 3)
  defp local_bin(local_ms),
    do: rem(div(local_ms, @day_ms) + 3, 7) * 24 + rem(div(local_ms, @hour_ms), 24)

  defp ceil_quarter(ms), do: div(ms + @quarter_ms - 1, @quarter_ms) * @quarter_ms

  @doc """
  `recipient_local`: wall-clock time `wall` in zone `tz` on the local date of `from`; if that already passed, the
  next day when it is within `window_ms` of `from`, else `from`.
  """
  @spec local_slot(DateTime.t(), Time.t(), String.t(), pos_integer()) :: DateTime.t()
  def local_slot(from, wall, tz, window_ms) do
    date = from |> DateTime.shift_zone!(tz) |> DateTime.to_date()
    today = at_local(date, wall, tz)

    if DateTime.compare(today, from) != :lt do
      today
    else
      next = at_local(Date.add(date, 1), wall, tz)
      if DateTime.diff(next, from, :millisecond) <= window_ms, do: next, else: from
    end
  end

  defp at_local(date, wall, tz) do
    case DateTime.new(date, wall, tz) do
      {:ok, dt} -> dt
      {:ambiguous, first, _} -> first
      {:gap, _, after_gap} -> after_gap
    end
    |> DateTime.shift_zone!(@utc)
  end

  # --- analytics ----------------------------------------------------------------------------------------------------

  # usr => zone: `$timezone` → last device zone (90 days) → the project's zone
  defp zones(_st, _ctx, []), do: {:ok, %{}}

  defp zones(st, ctx, users) do
    d = Ket.Analytics.dialect()
    db = st.ctx.database
    canon = st.ctx.canon_fn
    us = "#{d.in_list("#{canon}(user_id)", "{us:Array(UUID)}")}"

    props = """
    SELECT #{d.str("eu")}, pv FROM (
      SELECT #{canon}(user_id) AS eu, #{Prop.latest(Prop.typed_value())} AS pv, #{Prop.latest("is_deleted")} AS del
      FROM #{db}.user_properties
      WHERE env_id = {env:UUID} AND key = #{d.lit("$timezone")} AND #{us}
      GROUP BY eu
    ) WHERE del = 0
    """

    device = """
    SELECT #{d.str("eu")}, tz FROM (
      SELECT #{canon}(user_id) AS eu, #{d.arg_max("timezone", "ts", "timezone != ''")} AS tz
      FROM #{db}.events
      WHERE env_id = {env:UUID} AND ts >= #{d.from_unix_ms("{from:Int64}")} AND timezone != ''
        AND #{d.in_list("#{canon}(user_id)", "{rest:Array(UUID)}")}
      GROUP BY eu
    )
    """

    params = %{
      "env" => st.ctx.env_id,
      "us" => Enum.map(users, &Audience.uuid!(&1, "usr")),
      "from" => DateTime.to_unix(ctx.now, :millisecond) - @lookback_ms
    }

    with {:ok, p} <- Audience.query(st, props, params),
         p = Map.new(p, fn [u, z] -> {Audience.usr(u), z} end),
         {:ok, dv} <-
           device_zones(st, device, params, Enum.reject(users, &QuietHours.zone?(p[&1]))) do
      {:ok, Map.new(users, &{&1, zone([p[&1], dv[&1]], ctx.project_tz)})}
    end
  end

  # the events scan only for users without a valid `$timezone`
  defp device_zones(_st, _sql, _params, []), do: {:ok, %{}}

  defp device_zones(st, sql, params, rest) do
    params =
      params
      |> Map.take(["env", "from"])
      |> Map.put("rest", Enum.map(rest, &Audience.uuid!(&1, "usr")))

    with {:ok, dv} <- Audience.query(st, sql, params),
         do: {:ok, Map.new(dv, fn [u, z] -> {Audience.usr(u), z} end)}
  end

  defp zone(candidates, fallback), do: Enum.find(candidates, &QuietHours.zone?/1) || fallback

  # usr => {histogram, signal count} for `users` (`zones` nil: read them); users without signals are missing
  defp hists(st, ctx, users, zones \\ nil)
  defp hists(_st, _ctx, [], _zones), do: {:ok, %{}}

  defp hists(st, ctx, users, zones) do
    with {:ok, rows} <- signal_rows(st, ctx, users),
         {:ok, zones} <- if(zones, do: {:ok, zones}, else: zones(st, ctx, Map.keys(rows))) do
      {:ok, Map.new(rows, fn {u, rs} -> {u, histogram(rs, zones[u], ctx.now)} end)}
    end
  end

  defp signal_rows(st, ctx, users) do
    d = Ket.Analytics.dialect()
    canon = st.ctx.canon_fn
    events = ctx.events
    names = for {_e, i} <- Enum.with_index(events), do: "e#{i}"

    weight =
      events
      |> Enum.with_index()
      |> Enum.flat_map(fn {e, i} -> ["event = {e#{i}:String}", num(e["weight"])] end)
      |> Kernel.++(["0.0"])
      |> d.multi_if()

    {:ok, ref} = Prop.resolve("event", "$machine")
    {machine, _present, _numeric} = Prop.exprs(ref)

    sql = """
    SELECT #{d.str("eu")}, h, w, n FROM (
      SELECT #{canon}(user_id) AS eu, #{d.time_ms(d.floor_hour("ts"))} AS h, #{d.to_float("sum(#{weight})")} AS w, count(*) AS n
      FROM #{st.ctx.database}.events
      WHERE env_id = {env:UUID} AND #{d.in_list("event", "{evs:Array(String)}")} AND is_bot = 0
        AND ts >= #{d.from_unix_ms("{from:Int64}")} AND ts < #{d.from_unix_ms("{to:Int64}")}
        AND #{d.in_list("#{canon}(user_id)", "{us:Array(UUID)}")}
        AND NOT (event = #{d.lit("$message_opened")} AND #{machine} IN ('true', '1'))
      GROUP BY eu, h
    )
    """

    now_ms = DateTime.to_unix(ctx.now, :millisecond)

    params =
      Map.merge(
        %{
          "env" => st.ctx.env_id,
          "evs" => Enum.map(events, & &1["event"]),
          "from" => now_ms - @lookback_ms,
          "to" => now_ms,
          "us" => Enum.map(users, &Audience.uuid!(&1, "usr"))
        },
        Map.new(Enum.zip(names, Enum.map(events, & &1["event"])))
      )

    with {:ok, rows} <- Audience.query(st, sql, params) do
      {:ok,
       Enum.group_by(
         rows,
         fn [u | _] -> Audience.usr(u) end,
         fn [_, h, w, n] -> {int(h), float(w), int(n)} end
       )}
    end
  end

  defp num(w), do: :erlang.float_to_binary(w * 1.0, decimals: 6)

  defp int(n) when is_integer(n), do: n
  defp int(n) when is_float(n), do: trunc(n)
  defp int(n) when is_binary(n), do: String.to_integer(n)

  defp float(x) when is_number(x), do: x * 1.0
  defp float(%Decimal{} = x), do: Decimal.to_float(x)

  defp float(x) when is_binary(x) do
    {f, _} = Float.parse(x)
    f
  end
end
