defmodule Ket.Railway.Autoscale do
  @moduledoc """
  Ket-driven horizontal autoscaling of Railway services (27 §16 idea 7, #574). Railway scales vertically only; a
  rule (`Ket.Railway.AutoscaleRule`, at most 20 per install, off until `enabled`) changes the replicas through the
  scale path of #571 (`Ket.Railway.Scale.apply_layout/4`: the same preflight, an `rsc_` change and its watch), and
  every action is also an audit row (`railway_autoscale.action`, actor `system`).

  - **Metric rules** read any KRM or Railway metric (`metric`: `metric`, `agg` of `Ket.Krm.Read`, `combine` across
    the matching series `avg | max | min | sum`, `monitor_id` (default the service's Railway monitor), `labels`) at
    one-minute steps. When every point of the last `for_s` seconds (ending at the newest point, which must be at
    most 3 minutes old) is above `scale_out_above`, each region of `regions` (empty: the service's regions now)
    gains `step` replicas up to `max`; when every point is below `scale_in_below`, each loses `step` down to `min`.
  - **Schedule rules** (`schedule`: `timezone`, `windows` of `{days (1 = Monday), from, to ("HH:MM", to before from
    wraps past midnight), replicas}`, `default`) set each region to the replicas of the window in force, bounded by
    `min` and `max` ("4 replicas 08:00–20:00 Europe/Rome, else 2").
  - **Bounds.** Never below `min` (≥ 1) or above `max` (≤ 64) per region; the plan maximum is the preflight's. A
    metric rule that scales out needs `max`. An action waits `cooldown_s` (≥ 300) after the last action of any rule
    on the same service; nothing is sent while a change of the service is
    in flight. Warnings of the preflight are accepted (the admin enabled the rule); refusals skip the action and are
    kept in `last_evaluation`.
  - **Evaluation.** `Ket.Railway.Jobs.Autoscale` runs `tick/1` every minute on a jobs node, next to the alert
    evaluator. A metric rule calls Railway only when it would act; a schedule rule when its target changes or its
    last read is 15 minutes old. `dry_run/3` (`railway_autoscale.evaluate`) replays a rule over the last hour from
    the layout now, sending nothing.

  Rules act on Ket's own service (`service_id` nil) or on a tracked service whose writes are allowed (§16 idea 8).
  """
  import Ecto.Query, only: [from: 2]

  require Logger

  alias Ket.Error
  alias Ket.Integrations.Integration
  alias Ket.Krm.Read
  alias Ket.Railway
  alias Ket.Railway.{AutoscaleRule, Env, Monitors, Poller, Scale, Services}
  alias Ket.Repo

  @max_rules 20
  @name ~r/\A[a-z0-9][a-z0-9_-]{0,62}\z/
  @region ~r/\A[a-z0-9][a-z0-9-]{0,62}\z/
  @hhmm ~r/\A([01]\d|2[0-3]):([0-5]\d)\z/
  @combine ~w(avg max min sum)
  @fields ~w(service_id enabled kind metric scale_out_above scale_in_below for_s schedule min max step cooldown_s regions)a
  @fresh_ms 180_000
  @resync_ms 900_000
  @minute 60_000
  @dry_run_ms 3_600_000

  # --- rules --------------------------------------------------------------------------------------------------------

  @doc "The rules of install `i`, by name."
  @spec list(Integration.t()) :: [AutoscaleRule.t()]
  def list(%Integration{id: id}),
    do: Repo.all(from r in AutoscaleRule, where: r.integration_id == ^id, order_by: r.name)

  @doc "Rule `name` of install `i`, or `not_found`."
  @spec fetch(Integration.t(), String.t()) :: {:ok, AutoscaleRule.t()} | {:error, Error.t()}
  def fetch(%Integration{id: id}, name) do
    case is_binary(name) && Repo.get_by(AutoscaleRule, integration_id: id, name: name) do
      %AutoscaleRule{} = r -> {:ok, r}
      _ -> {:error, Error.new(:not_found, "No autoscale rule #{inspect(name)}")}
    end
  end

  @doc """
  Creates rule `attrs.name` of install `i` (the fields of `Ket.Railway.AutoscaleRule`; defaults: off, `for_s` 300,
  `min` 1, `step` 1, `cooldown_s` 600, `regions` []). `{:ok, rule}`, `invalid_input` for a bad rule, `conflict`
  for a taken name or the 21st rule.
  """
  @spec create(Integration.t(), map(), String.t()) ::
          {:ok, AutoscaleRule.t()} | {:error, Error.t()}
  def create(%Integration{} = i, attrs, created_by) do
    base = %AutoscaleRule{integration_id: i.id, name: attrs[:name], created_by: created_by}

    cond do
      not (is_binary(attrs[:name]) and attrs[:name] =~ @name) ->
        invalid("name: lower-case letters, digits, - and _, at most 63")

      match?({:ok, _}, fetch(i, attrs[:name])) ->
        {:error,
         Error.new(:conflict, "An autoscale rule #{attrs[:name]} exists", %{reason: "taken"})}

      length(list(i)) >= @max_rules ->
        {:error, Error.new(:conflict, "An install has at most #{@max_rules} autoscale rules")}

      true ->
        with {:ok, rule} <- build(i, base, attrs), do: {:ok, Repo.insert!(rule)}
    end
  end

  @doc "Changes rule `name` of `i` (absent fields keep their value). `{:ok, {old, new}}`."
  @spec update(Integration.t(), String.t(), map()) ::
          {:ok, {AutoscaleRule.t(), AutoscaleRule.t()}} | {:error, Error.t()}
  def update(%Integration{} = i, name, attrs) do
    with {:ok, old} <- fetch(i, name),
         {:ok, rule} <- build(i, old, attrs) do
      changes = Map.take(Map.from_struct(rule), @fields)
      {:ok, {old, old |> Ecto.Changeset.change(changes) |> Repo.update!()}}
    end
  end

  @doc "Deletes rule `name` of `i`; its `rsc_` changes stay. `{:ok, rule}`."
  @spec delete(Integration.t(), String.t()) :: {:ok, AutoscaleRule.t()} | {:error, Error.t()}
  def delete(%Integration{} = i, name) do
    with {:ok, r} <- fetch(i, name), do: {:ok, Repo.delete!(r)}
  end

  defp build(i, base, attrs) do
    rule =
      Enum.reduce(@fields, base, fn f, r ->
        case Map.fetch(attrs, f) do
          {:ok, nil} when f not in [:service_id, :max, :scale_out_above, :scale_in_below] -> r
          {:ok, v} -> Map.put(r, f, cast(f, v))
          :error -> r
        end
      end)

    rule = %{rule | metric: metric_defaults(rule), schedule: schedule_defaults(rule)}

    case errors(rule) do
      [] -> with :ok <- target_ok(i, rule.service_id), do: {:ok, rule}
      [e | _] -> invalid(e)
    end
  end

  defp cast(:kind, "metric"), do: :metric
  defp cast(:kind, "schedule"), do: :schedule
  defp cast(f, v) when f in [:metric, :schedule] and is_map(v), do: stringify(v)
  defp cast(f, v) when f in [:scale_out_above, :scale_in_below] and is_integer(v), do: v * 1.0
  defp cast(_f, v), do: v

  defp stringify(%{} = m), do: Map.new(m, fn {k, v} -> {to_string(k), stringify(v)} end)
  defp stringify(l) when is_list(l), do: Enum.map(l, &stringify/1)
  defp stringify(v), do: v

  defp metric_defaults(%{kind: :metric, metric: %{} = m}),
    do: Map.merge(%{"agg" => "avg", "combine" => "avg", "labels" => %{}, "monitor_id" => nil}, m)

  defp metric_defaults(%{kind: :metric}), do: nil
  defp metric_defaults(_r), do: nil

  defp schedule_defaults(%{kind: :schedule, schedule: %{} = s}) do
    windows =
      for w <- List.wrap(s["windows"]),
          do: if(is_map(w), do: Map.put_new(w, "days", Enum.to_list(1..7)), else: w)

    Map.merge(%{"timezone" => "Etc/UTC"}, Map.put(s, "windows", windows))
  end

  defp schedule_defaults(_r), do: nil

  @doc false
  # every problem of a rule, in order
  def errors(r) do
    List.flatten([
      kind_errors(r),
      bound_errors(r),
      if(r.kind == :metric, do: metric_errors(r), else: []),
      if(r.kind == :schedule, do: schedule_errors(r.schedule), else: []),
      region_errors(r.regions)
    ])
  end

  defp kind_errors(r) do
    [
      {r.kind not in [:metric, :schedule], "kind: metric or schedule"},
      {not is_boolean(r.enabled), "enabled: true or false"},
      {not (is_nil(r.service_id) or (is_binary(r.service_id) and byte_size(r.service_id) in 1..64)),
       "service_id: a tracked Railway service id"}
    ]
    |> failing()
  end

  defp bound_errors(r) do
    [
      {not int_in?(r.min, 1, 64), "min: 1..64 replicas per region"},
      {not (is_nil(r.max) or (int_in?(r.max, 1, 64) and is_integer(r.min) and r.max >= r.min)),
       "max: min..64 replicas per region"},
      {r.kind == :metric and is_number(r.scale_out_above) and is_nil(r.max),
       "max: required when scale_out_above is set"},
      {not int_in?(r.step, 1, 16), "step: 1..16 replicas"},
      {not int_in?(r.cooldown_s, 300, 86_400), "cooldown_s: 300..86400 seconds"},
      {not int_in?(r.for_s, 60, 3_600), "for_s: 60..3600 seconds"}
    ]
    |> failing()
  end

  defp metric_errors(%{metric: nil}),
    do: ["metric: {metric, agg, combine, monitor_id, labels} is required"]

  defp metric_errors(r) do
    m = r.metric

    [
      {not (is_binary(m["metric"]) and byte_size(m["metric"]) in 1..200),
       "metric.metric: a metric name"},
      {m["agg"] not in Read.aggs(), "metric.agg: one of #{Enum.join(Read.aggs(), ", ")}"},
      {m["combine"] not in @combine, "metric.combine: one of #{Enum.join(@combine, ", ")}"},
      {not (is_nil(m["monitor_id"]) or
              (is_binary(m["monitor_id"]) and String.starts_with?(m["monitor_id"], "krm_"))),
       "metric.monitor_id: a krm_ monitor id"},
      {not labels?(m["labels"]), "metric.labels: at most 20 label → value strings"}
    ]
    |> failing()
    |> Kernel.++(threshold_errors(r.scale_out_above, r.scale_in_below))
  end

  defp threshold_errors(out, inn) do
    [
      {is_nil(out) and is_nil(inn), "scale_out_above or scale_in_below is required"},
      {not (is_nil(out) or is_number(out)) or not (is_nil(inn) or is_number(inn)),
       "thresholds are numbers"},
      {is_number(out) and is_number(inn) and inn >= out,
       "scale_in_below must be below scale_out_above"}
    ]
    |> failing()
  end

  defp labels?(l),
    do:
      is_map(l) and map_size(l) <= 20 and
        Enum.all?(l, fn {k, v} -> is_binary(k) and is_binary(v) end)

  defp schedule_errors(nil), do: ["schedule: {timezone, windows, default} is required"]

  defp schedule_errors(s) do
    windows = s["windows"]

    [
      {not tz?(s["timezone"]), "schedule.timezone: an IANA time zone such as Europe/Rome"},
      {not int_in?(s["default"], 1, 64), "schedule.default: 1..64 replicas outside the windows"},
      {not (is_list(windows) and length(windows) in 1..20), "schedule.windows: 1..20 windows"}
    ]
    |> failing()
    |> Kernel.++(if is_list(windows), do: Enum.flat_map(windows, &window_errors/1), else: [])
  end

  defp window_errors(%{} = w) do
    [
      {not (is_list(w["days"]) and w["days"] != [] and Enum.all?(w["days"], &(&1 in 1..7))),
       "schedule.windows.days: days 1 (Monday) .. 7"},
      {not (is_binary(w["from"]) and w["from"] =~ @hhmm), "schedule.windows.from: HH:MM"},
      {not (is_binary(w["to"]) and w["to"] =~ @hhmm), "schedule.windows.to: HH:MM"},
      {not int_in?(w["replicas"], 1, 64), "schedule.windows.replicas: 1..64"}
    ]
    |> failing()
  end

  defp window_errors(_w), do: ["schedule.windows: objects {days, from, to, replicas}"]

  defp region_errors(regions) do
    if is_list(regions) and length(regions) <= 16 and
         Enum.all?(regions, &(is_binary(&1) and &1 =~ @region)),
       do: [],
       else: ["regions: at most 16 Railway region names"]
  end

  defp failing(checks), do: for({true, message} <- checks, do: message)

  defp int_in?(v, lo, hi), do: is_integer(v) and v >= lo and v <= hi

  defp tz?(tz),
    do: is_binary(tz) and match?({:ok, _}, DateTime.shift_zone(DateTime.utc_now(), tz))

  # another service must be tracked with writes allowed
  defp target_ok(_i, nil), do: :ok

  defp target_ok(i, sid) do
    if Railway.own?(i.id, sid),
      do: :ok,
      else: with({:ok, _} <- Services.writable(i, sid), do: :ok)
  end

  @doc "A rule as the Ops show it."
  @spec view(AutoscaleRule.t()) :: map()
  def view(%AutoscaleRule{} = r) do
    %{
      name: r.name,
      service_id: r.service_id,
      enabled: r.enabled,
      kind: to_string(r.kind),
      metric: r.metric,
      scale_out_above: r.scale_out_above,
      scale_in_below: r.scale_in_below,
      for_s: r.for_s,
      schedule: r.schedule,
      min: r.min,
      max: r.max,
      step: r.step,
      cooldown_s: r.cooldown_s,
      regions: r.regions || [],
      last_action_at: iso(r.last_action_at),
      last_change_id: r.last_change_id,
      last_evaluation: if(r.last_evaluation in [nil, %{}], do: nil, else: r.last_evaluation),
      created_by: r.created_by,
      inserted_at: iso(r.inserted_at),
      updated_at: iso(r.updated_at)
    }
  end

  # --- decisions ----------------------------------------------------------------------------------------------------

  @doc """
  What a metric rule's points say at `now` (ms): `{:out | :in | :hold, newest_value}` or `{:no_data, nil}` when
  the window is not covered (missing minutes or a newest point older than 3 minutes).
  """
  @spec trend(AutoscaleRule.t(), [{integer(), number()}], integer()) :: {atom(), number() | nil}
  def trend(rule, points, now) do
    case window(points, rule.for_s, now) do
      {:ok, values} ->
        last = List.last(values)

        cond do
          is_number(rule.scale_out_above) and Enum.all?(values, &(&1 > rule.scale_out_above)) ->
            {:out, last}

          is_number(rule.scale_in_below) and Enum.all?(values, &(&1 < rule.scale_in_below)) ->
            {:in, last}

          true ->
            {:hold, last}
        end

      :no_data ->
        {:no_data, nil}
    end
  end

  # the values of the last `for_s` seconds ending at the newest point at or before `now`, every minute present
  defp window(points, for_s, now) do
    points = Enum.filter(points, fn {ts, v} -> ts <= now and is_number(v) end)

    case List.last(points) do
      {newest, _} when now - newest <= @fresh_ms ->
        inside = for {ts, v} <- points, ts > newest - for_s * 1000, do: v
        if length(inside) >= max(1, div(for_s, 60)), do: {:ok, inside}, else: :no_data

      _ ->
        :no_data
    end
  end

  @doc "The replicas a schedule asks for at `now` (ms): the first window in force, else `default`."
  @spec target(map(), integer()) :: pos_integer()
  def target(schedule, now) do
    local =
      now
      |> DateTime.from_unix!(:millisecond)
      |> DateTime.shift_zone!(schedule["timezone"] || "Etc/UTC")

    day = Date.day_of_week(local)
    minute = local.hour * 60 + local.minute

    case Enum.find(schedule["windows"] || [], &in_window?(&1, day, minute)) do
      %{"replicas" => n} -> n
      nil -> schedule["default"]
    end
  end

  defp in_window?(w, day, minute) do
    from = minutes(w["from"])
    to = minutes(w["to"])
    days = w["days"]

    cond do
      from == to -> day in days
      from < to -> day in days and minute >= from and minute < to
      true -> overnight?(days, day, minute, from, to)
    end
  end

  # a window from before midnight to after it: tonight's part, or the morning part of yesterday's window
  defp overnight?(days, day, minute, from, to),
    do: (day in days and minute >= from) or (yesterday(day) in days and minute < to)

  defp yesterday(1), do: 7
  defp yesterday(day), do: day - 1

  defp minutes(hhmm) do
    [h, m] = String.split(hhmm, ":")
    String.to_integer(h) * 60 + String.to_integer(m)
  end

  @doc """
  The layout rule `rule` wants from `layout` for `signal` (`:out`, `:in` or `{:set, replicas}`), bounded by `min`
  and `max` per region of `regions` (empty: the regions of `layout`).
  """
  @spec desired(AutoscaleRule.t(), map(), :out | :in | {:set, pos_integer()}) :: map()
  def desired(rule, layout, signal) do
    regions = if rule.regions in [nil, []], do: Map.keys(layout), else: rule.regions
    cap = rule.max || 64

    # scaling in never adds a region the layout lacks
    regions = if signal == :in, do: Enum.filter(regions, &Map.has_key?(layout, &1)), else: regions

    changed =
      for r <- regions, into: %{} do
        cur = Map.get(layout, r, 0)

        n =
          case signal do
            :out -> cur + rule.step
            :in -> cur - rule.step
            {:set, n} -> n
          end

        {r, n |> max(rule.min) |> min(cap)}
      end

    Map.merge(layout, changed)
  end

  # --- the evaluator ------------------------------------------------------------------------------------------------

  @doc """
  One evaluation of every enabled rule of the instance connection (`Ket.Railway.Jobs.Autoscale`). `opts`: `now`
  (ms), `read` (the series reader, default `Ket.Krm.Read.query/2`). Returns the decisions by rule name.
  """
  @spec tick(keyword()) :: %{String.t() => String.t()}
  def tick(opts \\ []) do
    now = Keyword.get_lazy(opts, :now, fn -> System.system_time(:millisecond) end)

    case Railway.connection() do
      nil ->
        %{}

      i ->
        for r <- list(i), r.enabled, into: %{} do
          e = evaluate(i, r, now, opts)
          {r.name, e["decision"]}
        end
    end
  end

  @doc "Evaluates rule `r` of `i` at `now` and acts; the evaluation stored in `last_evaluation`."
  @spec evaluate(Integration.t(), AutoscaleRule.t(), integer(), keyword()) :: map()
  def evaluate(i, r, now, opts) do
    e =
      try do
        decide(i, r, now, opts)
      rescue
        err ->
          Logger.warning("Railway autoscale #{r.name}: #{Exception.message(err)}")
          %{"decision" => "error", "error" => "evaluation failed"}
      end

    e = Map.put(e, "at", iso_ms(now))
    record(i, r, e, now)
    e
  end

  defp decide(i, r, now, opts) do
    with {:ok, signal, value} <- signal(i, r, now, opts),
         :ok <- quiet(r, signal, now),
         {:ok, t} <- Railway.service_target(r.service_id, true),
         :ok <- not_in_flight(t),
         :ok <- cooled(i, r, now),
         {:ok, st} <- Scale.read(t) do
      act(i, r, t, st.layout, signal, value, now)
    else
      {:skip, decision, value} ->
        %{"decision" => decision, "value" => value}

      {:skip, decision, value, extra} ->
        Map.merge(%{"decision" => decision, "value" => value}, extra)

      {:error, %Error{} = e} ->
        %{"decision" => "error", "error" => e.message}
    end
  end

  # :out | :in | {:set, n}, or a skip that needs no Railway call
  defp signal(i, %AutoscaleRule{kind: :metric} = r, now, opts) do
    with {:ok, points} <- points(i, r, now - r.for_s * 1000 - @fresh_ms, now, opts) do
      case trend(r, points, now) do
        {d, v} when d in [:out, :in] -> {:ok, d, v}
        {d, v} -> {:skip, to_string(d), v}
      end
    end
  end

  defp signal(_i, %AutoscaleRule{kind: :schedule} = r, now, _opts) do
    n = target(r.schedule, now)
    {:ok, {:set, n}, n}
  end

  # the cooldown runs from the newest action of any rule on the same service, so two rules cannot flap it
  defp cooled(i, r, now) do
    own = service_key(i, r.service_id)

    last =
      from(x in AutoscaleRule,
        where: x.integration_id == ^i.id and not is_nil(x.last_action_at),
        select: {x.service_id, x.last_action_at}
      )
      |> Repo.all()
      |> Enum.filter(fn {sid, _} -> service_key(i, sid) == own end)
      |> Enum.map(&elem(&1, 1))
      |> Enum.max(DateTime, fn -> nil end)

    if last && now - DateTime.to_unix(last, :millisecond) < r.cooldown_s * 1000,
      do: {:skip, "cooldown", nil},
      else: :ok
  end

  # nil and Ket's own service id name the same service
  defp service_key(_i, nil), do: nil
  defp service_key(i, sid), do: if(Railway.own?(i.id, sid), do: nil, else: sid)

  # a schedule whose target did not move and whose last read is recent holds without a Railway call
  defp quiet(%AutoscaleRule{kind: :schedule, last_evaluation: %{} = last}, {:set, n}, now) do
    if last["decision"] == "hold" and last["target"] == n and is_integer(last["read_at"]) and
         now - last["read_at"] < @resync_ms,
       do: {:skip, "hold", n, %{"target" => n, "read_at" => last["read_at"]}},
       else: :ok
  end

  defp quiet(_r, _signal, _now), do: :ok

  defp not_in_flight(t) do
    case Scale.in_flight(t) do
      nil -> :ok
      c -> {:skip, "in_flight", nil, %{"change_id" => c.id}}
    end
  end

  defp act(i, r, t, layout, signal, value, now) do
    new = desired(r, layout, signal)

    base = %{
      "value" => value,
      "target" => if(match?({:set, _}, signal), do: elem(signal, 1)),
      "read_at" => now,
      "before" => layout,
      "after" => new
    }

    if new == layout do
      Map.put(base, "decision", "hold")
    else
      decision = decision(signal)

      attrs = %{
        actor: "railway_autoscale:" <> r.name,
        reason: "autoscale #{r.name}: #{decision} (#{reason(r, value)})",
        accept_warnings: true
      }

      case Scale.apply_layout(t, new, attrs, cost: false) do
        {:ok, change} ->
          audit(i, r, layout, new, change.id, decision)
          Map.merge(base, %{"decision" => decision, "change_id" => change.id})

        {:error, %Error{} = e} ->
          Map.merge(base, %{"decision" => "refused", "error" => e.message})
      end
    end
  end

  defp decision(:out), do: "scale_out"
  defp decision(:in), do: "scale_in"
  defp decision({:set, _}), do: "schedule"

  defp reason(%AutoscaleRule{kind: :schedule}, n), do: "#{n} replicas scheduled"
  defp reason(r, v), do: "#{r.metric["metric"]} #{r.metric["agg"]} #{v}"

  defp record(i, r, e, now) do
    acted = e["decision"] in ["scale_out", "scale_in", "schedule"]

    set =
      [last_evaluation: e, updated_at: DateTime.utc_now()] ++
        if(acted,
          do: [
            last_action_at: DateTime.from_unix!(now, :millisecond),
            last_change_id: e["change_id"]
          ],
          else: []
        )

    Repo.update_all(
      from(x in AutoscaleRule, where: x.integration_id == ^i.id and x.name == ^r.name),
      set: set
    )
  end

  defp audit(i, r, before, after_, change_id, decision) do
    Ket.Audit.record(%{
      org_id: i.org_id,
      actor_kind: "system",
      actor_id: "railway_autoscale",
      op: "railway_autoscale.action",
      resource_type: "railway_autoscale",
      resource_id: r.name,
      changes: %{
        decision: [nil, decision],
        layout: [before, after_],
        change_id: [nil, change_id],
        service_id: [nil, r.service_id]
      }
    })
  end

  # --- series -------------------------------------------------------------------------------------------------------

  @doc false
  # the rule's series combined across matching series: [{ts, value}] by ts
  def points(i, r, from, to, opts) do
    m = r.metric
    {sid, env_id} = rule_env(i, r)
    {monitor_id, labels} = scope(m, env_id, sid)
    read = opts[:read] || (&Read.query/2)

    q = %{
      metric: m["metric"],
      from: div(from, @minute) * @minute,
      to: to,
      step: 60,
      agg: m["agg"],
      monitor_id: monitor_id
    }

    case env_id && read.(env_id, q) do
      {:ok, %{series: series}} -> {:ok, combine(series, labels, m["combine"])}
      {:error, %Error{} = e} -> {:skip, "error", nil, %{"error" => e.message}}
      _ -> {:skip, "no_data", nil}
    end
  end

  # the rule's Railway service and the Ket env receiving its metrics
  defp rule_env(i, r) do
    sid = r.service_id || (Env.current() || %{})[:service_id]
    {sid, (i.config["service_envs"] || %{})[sid] || Poller.default_env(i)}
  end

  # the service's Railway monitor, else the series labelled with the service id
  defp scope(m, env_id, sid) do
    labels = m["labels"] || %{}

    cond do
      m["monitor_id"] ->
        {m["monitor_id"], labels}

      mon =
          env_id && sid &&
            Enum.find(Monitors.group(env_id, sid), &(Monitors.kind(&1) == "service")) ->
        {mon.id, labels}

      true ->
        {nil, Map.put_new(labels, "railway.service_id", sid)}
    end
  end

  defp combine(series, labels, how) do
    series
    |> Enum.filter(fn s -> Enum.all?(labels, fn {k, v} -> (s[:labels] || %{})[k] == v end) end)
    |> Enum.flat_map(fn s -> for [ts, v] <- s.points, is_number(v), do: {ts, v} end)
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
    |> Enum.map(fn {ts, vs} -> {ts, fold(vs, how)} end)
    |> Enum.sort()
  end

  defp fold(vs, "max"), do: Enum.max(vs)
  defp fold(vs, "min"), do: Enum.min(vs)
  defp fold(vs, "sum"), do: Enum.sum(vs)
  defp fold(vs, _avg), do: Enum.sum(vs) / length(vs)

  # --- dry run ------------------------------------------------------------------------------------------------------

  @doc """
  `railway_autoscale.evaluate`: replays rule `r` of `i` minute by minute over the last hour from the layout Railway
  reports now (or `opts[:layout]`), with its bounds and cooldown, sending nothing. `{:ok, %{name, layout, steps,
  actions, final}}`; `steps` lists the minutes whose decision is not a plain hold.
  """
  @spec dry_run(Integration.t(), AutoscaleRule.t(), keyword()) ::
          {:ok, map()} | {:error, Error.t()}
  def dry_run(i, r, opts \\ []) do
    now = Keyword.get_lazy(opts, :now, fn -> System.system_time(:millisecond) end)
    start = div(now - @dry_run_ms, @minute) * @minute

    with {:ok, layout} <- dry_layout(r, opts),
         {:ok, points} <- dry_points(i, r, start - r.for_s * 1000 - @fresh_ms, now, opts) do
      {final, last, steps} =
        Enum.reduce(minute_marks(start, now), {layout, nil, []}, fn at, {lay, last, acc} ->
          dry_step(r, points, at, {lay, last, acc})
        end)

      steps = Enum.reverse(steps)

      {:ok,
       %{
         name: r.name,
         layout: layout,
         steps: steps,
         actions: Enum.count(steps, & &1.acted),
         final: final,
         last_action_at: last && iso_ms(last)
       }}
    end
  end

  defp minute_marks(start, now),
    do: Enum.take_while(Stream.iterate(start + @minute, &(&1 + @minute)), &(&1 <= now))

  defp dry_layout(r, opts) do
    case opts[:layout] do
      %{} = l ->
        {:ok, l}

      nil ->
        with {:ok, t} <- Railway.service_target(r.service_id, false),
             {:ok, st} <- Scale.read(t),
             do: {:ok, st.layout}
    end
  end

  defp dry_points(_i, %AutoscaleRule{kind: :schedule}, _from, _to, _opts), do: {:ok, []}

  defp dry_points(i, r, from, to, opts) do
    case points(i, r, from, to, opts) do
      {:ok, p} -> {:ok, p}
      {:skip, _, _, %{"error" => m}} -> {:error, Error.new(:upstream_error, m)}
      {:skip, _, _} -> {:ok, []}
    end
  end

  defp dry_step(r, points, at, {lay, last, acc}) do
    {signal, value} = dry_signal(r, points, at)
    cooling = last != nil and at - last < r.cooldown_s * 1000

    {decision, new} =
      cond do
        signal in [:hold, :no_data] -> {to_string(signal), lay}
        desired(r, lay, signal) == lay -> {"hold", lay}
        cooling -> {"cooldown", lay}
        true -> {decision(signal), desired(r, lay, signal)}
      end

    acted = new != lay
    step = %{at: iso_ms(at), value: value, decision: decision, layout: new, acted: acted}
    acc = if decision == "hold", do: acc, else: [step | acc]
    {new, if(acted, do: at, else: last), acc}
  end

  defp dry_signal(%AutoscaleRule{kind: :schedule} = r, _points, at) do
    n = target(r.schedule, at)
    {{:set, n}, n}
  end

  defp dry_signal(r, points, at), do: trend(r, points, at)

  # --- helpers ------------------------------------------------------------------------------------------------------

  defp invalid(msg), do: {:error, Error.new(:invalid_input, msg)}
  defp iso(nil), do: nil
  defp iso(%DateTime{} = d), do: DateTime.to_iso8601(d)
  defp iso_ms(ms), do: ms |> DateTime.from_unix!(:millisecond) |> DateTime.to_iso8601()
end
