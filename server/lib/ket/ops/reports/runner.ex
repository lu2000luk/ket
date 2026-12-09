defmodule Ket.Ops.Reports.Runner do
  @moduledoc """
  Runs scheduled reports (02 §10.9, #157): the per-minute tick (`Ket.Ops.Reports.Jobs.Tick`) claims every report
  whose `next_run_at` has passed, moves it to the next cron occurrence in its timezone (late occurrences are not
  caught up: one run per tick) and queues a `Ket.Ops.Reports.Jobs.Run` on the `rollups` queue, where report runs
  wait behind the env CH semaphore while dashboard reads keep priority.

  A run (`run/2`):

  1. computes the frozen window: `params.window` = the previous complete calendar day/week (ISO, Monday)/month/year
     in the project timezone (R-12), else `params.range` (default the dashboard's range, else 7 d) ending at the
     run time; the interval is `params.interval` or hour up to 48 h, else day;
  2. runs every tile through the Ops as a system actor of the report (`insights.query` for AST insights with the
     window as absolute bounds and `compare: previous_period` for trends, `insights.run` for SQL insights with the
     window as `{date_from}`/`{date_to}`), keeping a tile's error instead of failing the run;
  3. stores the frozen document (`report`, `window`, `timezone`, `tiles` with their results, `facts`) in
     `Ket.Storage` kind `report-runs`;
  4. with `narrative: true` asks `ket.agent.fast` (through Ket's AI proxy, `Ket.AI.Internal`) for a ≤ 250-word
     summary of the fact sheet, checked by `Ket.Insights.Narrative.validate/3`, regenerated once, else replaced by
     the fact-sheet template;
  5. builds the run's files from the frozen document (`Ket.Ops.Reports.Files`, 15 §6.8): the chart images (SVG,
     ≤ 20) and the `attachments` the report asks for (XLSX, a zip of CSVs), stored next to the frozen document and
     linked with signed URLs (7 days);
  6. delivers one text summary (numbers of stat, trend, funnel and SQL tiles, tables cut to 5 rows, a link to the
     frozen run) with those files to every `delivery` entry through `Ket.Alerts.Channels`: email inlines the
     charts (CID) and attaches the files, Slack with a bot token uploads them, an incoming-webhook Slack gets
     their links in the text and webhooks get them in `files`.

  PII (15 §6.8): the frozen results are masked (`Ket.Ops.Reports.Files.mask/2`, the project's PII-tagged
  properties) unless the report's creator and every recipient are members holding `pii:read`; Slack and webhook
  deliveries always mask.

  The run is `delivered` when the document was stored and every delivery was sent, else `failed` (`error`,
  per-delivery outcomes in `deliveries`).
  """
  require Logger

  alias Ket.{Actor, Error, Ops, Storage, Tenancy}
  alias Ket.AI.{Internal, Snapshot}
  alias Ket.Alerts.Channels
  alias Ket.Insights.{Narrative, ReportRun, Reports, Saved}
  alias Ket.Ops.Dashboards.Jobs.WarmViews
  alias Ket.Ops.Dashboards.Runner, as: DashboardRunner
  alias Ket.Ops.Reports.{Files, Jobs}
  alias Ket.Scripts.Schedules

  @hours %{"1h" => 1, "24h" => 24, "7d" => 168, "30d" => 720, "90d" => 2160}
  @no_interval ~w(paths funnel_correlation)
  @narrative_model "ket.agent.fast"
  @narrative_timeout 30_000
  @max_table_rows 5
  @link_s 7 * 86_400

  @doc """
  Oban queues and crontab of reports and dashboards (`Ket.Application.jobs/0`): the report tick and the view
  warm-up (15 §5.8); runs use `rollups`.
  """
  def jobs, do: [crontab: [Jobs.Tick.cron(), WarmViews.cron()]]

  # ---- schedule ----

  @doc """
  Checks a `schedule` (`cron`, optional `timezone`, default `project_tz`): `{:ok, schedule, next_run_at}`, the
  first occurrence after `now`.
  """
  @spec schedule(map, String.t(), DateTime.t()) :: {:ok, map, DateTime.t()} | {:error, Error.t()}
  def schedule(schedule, project_tz, now \\ DateTime.utc_now())

  def schedule(%{} = s, project_tz, now) do
    s = s |> Jason.encode!() |> Jason.decode!() |> Map.reject(fn {_, v} -> is_nil(v) end)

    if map_size(Map.drop(s, ~w(cron timezone))) > 0 do
      {:error, Error.new(:invalid_input, "schedule takes cron and timezone")}
    else
      with {:ok, expr, tz} <- Schedules.check(s["cron"], s["timezone"] || project_tz),
           do: {:ok, s, Schedules.next_after(expr, tz, now)}
    end
  end

  def schedule(_s, _tz, _now),
    do: {:error, Error.new(:invalid_input, ~s(schedule is {"cron": "0 8 * * 1", "timezone"?}))}

  @doc "The report's next occurrence after `now` (nil when its schedule no longer parses)."
  @spec next_run(Reports.t(), DateTime.t()) :: DateTime.t() | nil
  def next_run(report, now) do
    case schedule(report.schedule, project_tz(report.project_id), now) do
      {:ok, _, next} -> next
      _ -> nil
    end
  end

  @doc "One tick at `now`: claims the due reports and queues one run each. Returns the runs started."
  @spec tick(DateTime.t()) :: [ReportRun.t()]
  def tick(now) do
    for r <- Reports.due(now),
        Reports.claim(r, next_run(r, now), now),
        {:ok, run} <- [start(r, "schedule", now)],
        do: run
  end

  @doc "Starts a run of `report` now (`trigger` `schedule` | `manual`) and queues its job."
  @spec start(Reports.t(), String.t(), DateTime.t()) :: {:ok, ReportRun.t()} | {:error, Error.t()}
  def start(report, trigger, now \\ DateTime.utc_now()) do
    with {:ok, run} <- ReportRun.start(report, trigger, now),
         {:ok, _} <- Oban.insert(Jobs.Run.new(%{"run_id" => run.id})) do
      if trigger == "manual", do: Reports.touch(report, now)
      {:ok, run}
    else
      {:error, %Error{}} = e -> e
      {:error, _} -> {:error, Error.new(:unavailable, "the report run could not be queued")}
    end
  end

  # ---- a run ----

  @doc """
  Runs `run` (see the moduledoc). Opts (tests): `run_tile` (`fn insight, tile, ctx -> {:ok, result} | {:error,
  %Ket.Error{}} end`), `snap` (the AI snapshot), `chart` (the chart renderer of `Ket.Ops.Reports.Files.charts/2`).
  """
  @spec run(ReportRun.t(), keyword()) :: {:ok, ReportRun.t()} | {:error, Error.t()}
  def run(%ReportRun{} = run, opts \\ []) do
    case Reports.get(run.env_id, run.report_id) do
      {:ok, report} -> safe_report(run, report, opts)
      {:error, e} -> fail(run, e.message)
    end
  end

  # the job is not retried: a crash outside a tile still finishes the run as failed, never `running` forever
  defp safe_report(run, report, opts) do
    run_report(run, report, opts)
  rescue
    e ->
      Logger.warning("report run #{run.id} crashed: #{inspect(e.__struct__)}")
      fail(run, "the run failed unexpectedly")
  end

  defp run_report(run, report, opts) do
    env = Tenancy.get_environment(run.env_id)
    project = Tenancy.get_project(report.project_id)
    tz = project.timezone || "UTC"
    vars = variables(report)
    window = window(vars, tz, run.ran_at)

    case Reports.tiles(report) do
      {:ok, tiles} ->
        ctx = %{
          report: report,
          project: project,
          env: env,
          vars: vars,
          window: window,
          actor: actor(report, project, run),
          run_tile: opts[:run_tile] || (&run_tile/3)
        }

        frozen_tiles = Enum.map(tiles, &freeze_tile(&1, ctx))
        complete(run, report, project, env, ctx, frozen_tiles, opts)

      {:error, e} ->
        fail(run, e.message, window)
    end
  end

  defp complete(run, report, project, env, ctx, tiles, opts) do
    window = ctx.window

    # masked first: the facts, the narrative and its prompt only ever see the masked tiles
    doc =
      Files.mask(
        %{
          "report" => %{
            "id" => report.id,
            "name" => report.name,
            "description" => report.description
          },
          "source" => report.source,
          "ran_at" => run.ran_at,
          "timezone" => window.tz,
          "window" => window_json(window),
          "tiles" => tiles,
          "masked" => false
        },
        mask_keys(report, project, env)
      )

    facts = Narrative.facts(doc["tiles"])
    doc = Map.put(doc, "facts", facts)
    {narrative, n_status} = narrative(report, facts, window, project, opts)

    key =
      Storage.key(
        %{org_id: project.org_id, project_id: project.id, env_id: env.id},
        "report-runs",
        run.id,
        "json",
        run.ran_at
      )

    stored = Storage.put(key, Jason.encode!(doc))
    link = link(project, env, report, run)

    files =
      if match?({:ok, _}, stored) and (report.delivery || []) != [],
        do: files(report, doc, {project, env, run}, opts),
        else: []

    msg = report |> message(run, doc, narrative, link) |> with_files(files)

    deliveries =
      if match?({:ok, _}, stored),
        do: Enum.map(report.delivery || [], &deliver(&1, msg, project, env)),
        else: []

    errors = Enum.count(tiles, &Map.has_key?(&1, "error"))
    {status, error} = outcome(run, stored, deliveries)

    ReportRun.finish(run, %{
      status: status,
      error: error,
      finished_at: DateTime.utc_now(),
      window_from: window.from,
      window_to: window.to,
      results_ref: if(match?({:ok, _}, stored), do: key),
      summary: %{
        "tiles" => length(tiles),
        "tile_errors" => errors,
        "facts" => length(facts),
        "window" => window.label,
        "masked" => doc["masked"] == true,
        "files" => Enum.map(files, &file_summary/1)
      },
      narrative: narrative,
      narrative_status: n_status,
      deliveries: deliveries
    })
  end

  defp fail(run, message, window \\ nil) do
    ReportRun.finish(run, %{
      status: "failed",
      finished_at: DateTime.utc_now(),
      window_from: window && window.from,
      window_to: window && window.to,
      error: %{"message" => message}
    })
  end

  defp outcome(run, stored, deliveries) do
    cond do
      not match?({:ok, _}, stored) ->
        Logger.warning("report run #{run.id}: the frozen results could not be stored")
        {"failed", %{"message" => "the frozen results could not be stored"}}

      Enum.any?(deliveries, &(&1["status"] == "failed")) ->
        {"failed", %{"message" => "a delivery failed"}}

      true ->
        {"delivered", nil}
    end
  end

  defp file_summary(f),
    do: %{
      "name" => f.name,
      "content_type" => f.content_type,
      "bytes" => byte_size(f.data),
      "inline" => f.inline
    }

  @doc "The frozen document of a finished run (`results_ref`), nil when it has none."
  @spec frozen(ReportRun.t()) :: {:ok, map | nil} | {:error, Error.t()}
  def frozen(%ReportRun{results_ref: nil}), do: {:ok, nil}

  def frozen(%ReportRun{results_ref: key}) do
    with {:ok, bin} <- Storage.get(key),
         {:ok, doc} <- Jason.decode(bin) do
      {:ok, doc}
    else
      _ -> {:error, Error.new(:not_found, "the frozen results of this run are gone")}
    end
  end

  # report params over the dashboard's variables; a calendar window replaces the dashboard range
  defp variables(report) do
    base = Reports.dashboard_variables(report) || %{}
    base = Map.take(base, ~w(range interval filters params))
    params = report.params || %{}
    base = if params["window"], do: Map.delete(base, "range"), else: base
    Map.merge(base, params)
  end

  defp actor(report, project, run),
    do: %Actor{
      kind: :system,
      id: "report:" <> report.id,
      org_id: project.org_id,
      request_id: "report-" <> run.id
    }

  defp project_tz(project_id) do
    case Tenancy.get_project(project_id) do
      %{timezone: tz} when is_binary(tz) -> tz
      _ -> "UTC"
    end
  end

  # ---- the window ----

  @doc """
  The frozen window of `vars` at `at` in `tz`: `%{from, to, interval, label, tz}`; see the moduledoc.
  """
  @spec window(map, String.t(), DateTime.t()) :: map
  def window(%{"window" => unit} = vars, tz, at) when unit in ~w(day week month year) do
    local = DateTime.shift_zone!(at, tz) |> DateTime.to_date()
    {start, stop} = calendar(unit, local)
    from = local_midnight(start, tz)
    to = local_midnight(stop, tz)
    interval = vars["interval"] || if(unit == "day", do: "hour", else: "day")
    %{from: from, to: to, interval: interval, tz: tz, label: calendar_label(unit, start, stop)}
  end

  def window(vars, tz, at) do
    range = if Map.has_key?(@hours, vars["range"]), do: vars["range"], else: "7d"
    hours = @hours[range]
    from = DateTime.add(at, -hours * 3600)
    interval = vars["interval"] || if(hours <= 48, do: "hour", else: "day")
    %{from: from, to: at, interval: interval, tz: tz, label: range_label(range)}
  end

  defp calendar("day", d), do: {Date.add(d, -1), d}

  defp calendar("week", d) do
    monday = Date.add(d, 1 - Date.day_of_week(d))
    {Date.add(monday, -7), monday}
  end

  defp calendar("month", d) do
    first = Date.beginning_of_month(d)
    {first |> Date.add(-1) |> Date.beginning_of_month(), first}
  end

  defp calendar("year", d), do: {Date.new!(d.year - 1, 1, 1), Date.new!(d.year, 1, 1)}

  defp local_midnight(date, tz) do
    case DateTime.new(date, ~T[00:00:00], tz) do
      {:ok, dt} -> utc(dt)
      {:ambiguous, first, _} -> utc(first)
      {:gap, _, after_gap} -> utc(after_gap)
      {:error, _} -> DateTime.new!(date, ~T[00:00:00], "Etc/UTC")
    end
  end

  defp utc(dt), do: dt |> DateTime.shift_zone!("Etc/UTC") |> Map.put(:microsecond, {0, 6})

  defp calendar_label("day", s, _), do: Date.to_iso8601(s)

  defp calendar_label("week", s, e),
    do: "week of #{Date.to_iso8601(s)} to #{Date.to_iso8601(Date.add(e, -1))}"

  defp calendar_label("month", s, _), do: Calendar.strftime(s, "%B %Y")
  defp calendar_label("year", s, _), do: "year #{s.year}"

  defp range_label("1h"), do: "the last hour"
  defp range_label("24h"), do: "the last 24 hours"
  defp range_label("7d"), do: "the last 7 days"
  defp range_label("30d"), do: "the last 30 days"
  defp range_label("90d"), do: "the last 90 days"

  defp window_json(w),
    do: %{"from" => w.from, "to" => w.to, "interval" => w.interval, "label" => w.label}

  # ---- tiles ----

  @tile_keys ~w(id type title insight_id w h viz)

  defp freeze_tile(%{"type" => "text"} = t, _ctx), do: Map.take(t, ~w(id type title text w h))

  # an inline query tile runs as an unsaved insight
  defp freeze_tile(%{"type" => "query"} = t, ctx),
    do: freeze_tile(t, ctx, {:ok, %Saved{name: t["title"] || "Query", query: t["query"]}})

  defp freeze_tile(t, ctx),
    do: freeze_tile(t, ctx, Saved.get(ctx.report.project_id, t["insight_id"]))

  defp freeze_tile(t, ctx, insight) do
    base = Map.take(t, @tile_keys)

    case insight do
      {:ok, ins} ->
        base =
          base
          |> Map.merge(%{
            "title" => t["title"] || ins.name,
            "insight_name" => ins.name,
            "kind" => ins.query["kind"],
            "insight_viz" => ins.query["viz"]
          })
          |> put_if("breakdown_prop", breakdown_prop(ins.query))

        case safe_run(ctx, ins, t) do
          {:ok, result} ->
            Map.put(base, "result", json(result))

          {:error, %Error{} = e} ->
            Map.put(base, "error", %{"code" => to_string(e.code), "message" => e.message})
        end

      _ ->
        Map.merge(base, %{
          "title" => t["title"] || "Missing insight",
          "error" => %{"code" => "not_found", "message" => "the insight was deleted"}
        })
    end
  end

  # what `Ket.Ops.Reports.Files.mask/2` checks against the PII-tagged properties
  defp breakdown_prop(%{"breakdown" => %{"prop" => p}}) when is_binary(p), do: p
  defp breakdown_prop(_q), do: nil

  # one tile crashing is that tile's error, never the run's
  defp safe_run(ctx, ins, t) do
    ctx.run_tile.(ins, t, ctx)
  rescue
    e ->
      Logger.warning("report tile #{t["id"]} crashed: #{inspect(e.__struct__)}")
      {:error, Error.new(:internal, "the tile failed to run")}
  end

  @doc false
  # the default tile runner: the Ops a member would call, with the frozen window
  def run_tile(%{query: %{"kind" => "sql"} = q} = ins, _tile, ctx) when is_nil(ins.id) do
    # an inline SQL query tile (15 §5.1): sql.query with the declared params' defaults
    defaults = for {k, %{} = spec} <- q["params"] || %{}, into: %{}, do: {k, spec["default"]}

    input = %{
      "env_id" => ctx.env.id,
      "query" => q["query"],
      "dialect" => q["dialect"] || "ketql",
      "params" => Map.merge(defaults, ctx.vars["params"] || %{}),
      "variables" => sql_variables(ctx)
    }

    Ops.run("sql.query", ctx.actor, input)
  end

  def run_tile(%{query: %{"kind" => "sql"}} = ins, _tile, ctx) do
    input =
      %{"env_id" => ctx.env.id, "id" => ins.id, "variables" => sql_variables(ctx)}
      |> put_if("params", ctx.vars["params"])

    Ops.run("insights.run", ctx.actor, input)
  end

  # an OpenTelemetry metric insight (12 §6.4) over the frozen window
  def run_tile(%{query: %{"kind" => "otel_metric"} = q}, _tile, %{window: w} = ctx) do
    input =
      q
      |> Map.take(~w(name aggregation group_by filters))
      |> Map.merge(%{
        "env_id" => ctx.env.id,
        "from" => iso(w.from),
        "to" => iso(w.to),
        "interval" => if(w.interval in ~w(minute hour day), do: w.interval, else: "day")
      })

    Ops.run("otel_metrics.query", ctx.actor, input)
  end

  # a KRM metric insight (26 §15.1) over the frozen window, in the trends shape
  def run_tile(%{query: %{"kind" => "krm_metric"} = q}, _tile, %{window: w} = ctx) do
    input =
      DashboardRunner.krm_input(
        q,
        %{from: iso(w.from), to: iso(w.to), interval: w.interval},
        %{env_id: ctx.env.id}
      )

    Ops.run("krm_metrics.query", ctx.actor, input)
  end

  def run_tile(ins, _tile, ctx), do: Ops.run("insights.query", ctx.actor, ast(ins.query, ctx))

  defp sql_variables(%{window: w} = ctx),
    do:
      %{"date_from" => iso(w.from), "date_to" => iso(w.to), "interval" => w.interval}
      |> put_if("filters", ctx.vars["filters"])

  @doc false
  # the saved AST with the frozen window, the interval, the report filters and the previous period of trends
  def ast(query, ctx) do
    w = ctx.window
    q = Map.delete(query, "viz")

    q =
      q
      |> Map.put("date_range", %{"from" => iso(w.from), "to" => iso(w.to)})
      |> then(&if(q["kind"] in @no_interval, do: &1, else: Map.put(&1, "interval", w.interval)))
      |> then(&if(q["kind"] == "trends", do: Map.put(&1, "compare", "previous_period"), else: &1))

    q =
      case ctx.vars["filters"] do
        [_ | _] = fs -> Map.put(q, "filters", (q["filters"] || []) ++ fs)
        _ -> q
      end

    Map.put(q, "env_id", ctx.env.id)
  end

  defp put_if(map, _k, nil), do: map
  defp put_if(map, _k, []), do: map
  defp put_if(map, k, v), do: Map.put(map, k, v)

  defp iso(dt), do: DateTime.to_iso8601(dt)

  defp json(v), do: v |> Jason.encode!() |> Jason.decode!()

  # ---- narrative ----

  defp narrative(%{narrative: true} = report, facts, window, project, opts) do
    snap = opts[:snap] || Snapshot.get(report.env_id)

    who = %{
      org_id: project.org_id,
      env_id: report.env_id,
      purpose: "report_narrative",
      properties: %{report_id: report.id}
    }

    {system, user} = Narrative.prompt(report.name, window.label, facts)

    ask = fn ->
      Internal.classify(snap, who, @narrative_model, system, user, @narrative_timeout, 700)
    end

    case attempt(ask, facts, [window.label, report.name], 2) do
      {:ok, text} -> {text, "validated"}
      :invalid -> {Narrative.template(window.label, facts), "fallback"}
      :unavailable -> {nil, "unavailable"}
    end
  end

  defp narrative(_report, _facts, _window, _project, _opts), do: {nil, nil}

  defp attempt(_ask, _facts, _extra, 0), do: :invalid

  defp attempt(ask, facts, extra, left) do
    case ask.() do
      {:ok, text} when is_binary(text) and text != "" ->
        text = String.trim(text)

        case Narrative.validate(text, facts, extra) do
          :ok -> {:ok, text}
          {:error, _bad} -> attempt(ask, facts, extra, left - 1)
        end

      # a failure after one invalid answer still sends the template; none at all means no model
      _ when left == 1 ->
        :invalid

      _ ->
        :unavailable
    end
  end

  # ---- the message ----

  defp link(project, env, report, run) do
    base =
      (Application.get_env(:ket, :boot, [])[:public_url] || "http://localhost:8080")
      |> String.trim_trailing("/")

    with %{slug: org} <- Tenancy.get_org(project.org_id),
         do: "#{base}/#{org}/#{project.slug}/#{env.slug}/reports/#{report.id}/runs/#{run.id}"
  end

  @doc false
  def message(report, run, doc, narrative, link) do
    lines = doc["tiles"] |> Enum.flat_map(&tile_lines/1)
    text = Enum.join(Enum.reject([narrative, Enum.join(lines, "\n")], &(&1 in [nil, ""])), "\n\n")

    %{
      title: "#{report.name} · #{doc["window"]["label"]}",
      text: if(text == "", do: "No tiles to report.", else: text),
      url: link,
      severity: "info",
      dedup_key: run.id,
      file: nil,
      action: :trigger,
      data: %{
        "type" => "report.run",
        "report" => %{"id" => report.id, "name" => report.name},
        "run" => %{"id" => run.id, "ran_at" => run.ran_at, "window" => doc["window"]},
        "narrative" => narrative,
        "facts" => doc["facts"],
        "tiles" => Enum.map(doc["tiles"], &tile_data/1),
        "url" => link
      }
    }
  end

  defp tile_data(t),
    do:
      t
      |> Map.take(~w(id type title kind error))
      |> Map.put("summary", t |> tile_lines() |> Enum.join("\n"))

  defp tile_lines(%{"type" => "text"}), do: []

  defp tile_lines(%{"error" => %{"code" => "pii_hidden", "message" => m}} = t),
    do: ["• #{t["title"]}: hidden (#{m})"]

  defp tile_lines(%{"error" => %{"message" => m}} = t), do: ["• #{t["title"]}: failed (#{m})"]

  defp tile_lines(%{"result" => %{"kind" => "trends", "series" => [s | _]} = r} = t) do
    now = series_total(s)
    prev = r["compare"] |> List.wrap() |> List.first() |> series_total()
    ["• #{t["title"]}: #{Narrative.format(now)}#{change(now, prev)}"]
  end

  defp tile_lines(
         %{
           "result" => %{"kind" => "funnel", "results" => [%{"steps" => [first | _] = steps} | _]}
         } = t
       ) do
    last = List.last(steps)

    rate =
      if is_number(last["conversion_rate"]),
        do: Narrative.format(last["conversion_rate"] * 100.0),
        else: "n/a"

    [
      "• #{t["title"]}: #{rate}% conversion (#{Narrative.format(last["count"])} of #{Narrative.format(first["count"])})"
    ]
  end

  defp tile_lines(%{"result" => %{"columns" => cols, "rows" => rows}} = t) when is_list(rows) do
    names = Enum.map(cols, &(&1["name"] || ""))

    case {t["type"], rows} do
      {"stat", [row | _]} ->
        ["• #{t["title"]}: #{cell(List.first(List.wrap(row)))}"]

      {_, []} ->
        ["• #{t["title"]}: no rows"]

      {_, rows} ->
        ["• #{t["title"]}:" | table_lines(names, rows)]
    end
  end

  defp tile_lines(t), do: ["• #{t["title"]}: chart in the frozen run"]

  defp table_lines(names, rows) do
    shown =
      for row <- Enum.take(rows, @max_table_rows),
          do: "    " <> Enum.map_join(Enum.zip(names, List.wrap(row)), ", ", &pair/1)

    if length(rows) > @max_table_rows,
      do: shown ++ ["    … #{length(rows) - @max_table_rows} more rows"],
      else: shown
  end

  defp pair({name, value}), do: "#{name} #{cell(value)}"

  defp series_total(%{"total" => n}) when is_number(n), do: n

  defp series_total(%{"data" => d}) when is_list(d),
    do: d |> Enum.map(&(&1["value"] || 0)) |> Enum.filter(&is_number/1) |> Enum.sum()

  defp series_total(_), do: nil

  defp change(now, prev) when is_number(now) and is_number(prev) and prev != 0 do
    pct = (now - prev) / abs(prev) * 100
    sign = if pct >= 0, do: "+", else: ""
    " (#{sign}#{:erlang.float_to_binary(pct * 1.0, decimals: 1)}% vs previous period)"
  end

  defp change(_now, _prev), do: ""

  defp cell(v) when is_number(v), do: Narrative.format(v)
  defp cell(nil), do: "null"
  defp cell(v) when is_binary(v), do: String.slice(v, 0, 80)
  defp cell(v), do: v |> Jason.encode!() |> String.slice(0, 80)

  # ---- PII and files ----

  # 15 §6.8 (ends the #157 shortcut): unmasked only when the creator and every recipient are members with pii:read
  defp mask_keys(report, project, env) do
    t = %{org_id: project.org_id, project_id: project.id, env_id: env.id}

    if pii_reader?(report.created_by, t) and
         Enum.all?(report.delivery || [], &pii_delivery?(&1, t)),
       do: nil,
       else: project.id |> Ket.Events.pii_properties() |> Map.keys()
  end

  defp pii_delivery?(%{"kind" => "email", "to" => to}, t), do: Enum.all?(to, &pii_reader?(&1, t))
  defp pii_delivery?(_d, _t), do: false

  defp pii_reader?("mem_" <> _ = id, t),
    do: Ket.Authz.can?(%Actor{kind: :member, id: id, org_id: t.org_id}, "pii:read", t)

  defp pii_reader?(_id, _t), do: false

  # the charts and attachments of the run, stored beside the frozen document and signed for 7 days; a file that
  # cannot be built or stored is left out (the text still goes)
  defp files(report, doc, {project, env, run}, opts) do
    att = Reports.attachments(report)
    fopts = [chart: opts[:chart], env_name: env.name]
    base = Files.safe(report.name)

    charts =
      if att["inline_charts"],
        do: doc |> Files.charts(fopts) |> Enum.map(&Map.put(&1, :inline, true)),
        else: []

    extra =
      for {k, ext} <- [{"xlsx", "xlsx"}, {"csv", "zip"}],
          att[k] == true,
          {:ok, f} <- [Files.file(doc, ext, fopts)],
          do: %{title: report.name, name: "#{base}.#{ext}", data: f.body, inline: false}

    scope = %{org_id: project.org_id, project_id: project.id, env_id: env.id}

    (charts ++ extra)
    |> Enum.with_index(1)
    |> Enum.flat_map(fn {f, i} -> store(f, i, scope, run) end)
  end

  defp store(f, i, scope, run) do
    ext = f.name |> Path.extname() |> String.trim_leading(".")
    key = Storage.key(scope, "report-runs", "#{run.id}-#{i}", ext, run.ran_at)

    with {:ok, _} <- Storage.put(key, f.data),
         {:ok, url} <- Storage.presign_get(key, @link_s, filename: f.name) do
      [
        Map.merge(f, %{
          content_type: Files.content_type(ext),
          url: url,
          expires_at: DateTime.add(DateTime.utc_now(), @link_s)
        })
      ]
    else
      _ ->
        Logger.warning("report run #{run.id}: file #{i} could not be stored")
        []
    end
  end

  # webhooks get the files as signed links; the channels read `files` for inline images, uploads and attachments
  defp with_files(msg, []), do: msg

  defp with_files(msg, files) do
    links =
      for f <- files,
          do: %{
            "name" => f.name,
            "title" => f.title,
            "content_type" => f.content_type,
            "bytes" => byte_size(f.data),
            "url" => f.url,
            "expires_at" => f.expires_at
          }

    msg |> Map.put(:files, files) |> Map.update!(:data, &Map.put(&1, "files", links))
  end

  # ---- delivery ----

  @doc false
  # one delivery entry: its resolved channel action, then the send; the outcome names no secret or URL
  def deliver(d, msg, project, env) do
    outcome =
      with {:ok, action} <- action(d, project, env),
           do: Channels.deliver(action, msg)

    base = %{"kind" => d["kind"], "target" => target(d)}

    case outcome do
      :ok -> Map.put(base, "status", "sent")
      {:error, reason} -> Map.merge(base, %{"status" => "failed", "error" => to_string(reason)})
    end
  end

  defp target(%{"kind" => "email", "to" => to}), do: Enum.join(to, ", ")
  defp target(%{"kind" => "slack", "secret" => s}), do: "secret #{s}"
  defp target(%{"kind" => "webhook", "whk" => w}), do: w
  defp target(%{"kind" => "webhook", "url_secret" => s}), do: "secret #{s}"
  defp target(_d), do: nil

  defp action(%{"kind" => "email", "to" => to}, project, _env) do
    emails =
      for r <- to,
          e = email(r, project),
          e != nil,
          uniq: true,
          do: e

    if emails == [],
      do: {:error, "no recipient has an email address"},
      else: {:ok, %{"type" => "email", "to" => emails}}
  end

  defp action(%{"kind" => "slack", "secret" => s} = d, project, env) do
    with {:ok, v} <- secret(s, project, env) do
      if d["channel"],
        do: {:ok, %{"type" => "slack", "token" => v, "channel" => d["channel"]}},
        else: {:ok, %{"type" => "slack", "url" => v}}
    end
  end

  defp action(%{"kind" => "webhook", "whk" => id}, project, env) do
    case endpoint(project.org_id, env.id, id) do
      {:ok, %{enabled: true} = e} ->
        {:ok, %{"type" => "webhook", "url" => e.url, "secret" => e.secret}}

      {:ok, _} ->
        {:error, "webhook endpoint #{id} is disabled"}

      _ ->
        {:error, "webhook endpoint #{id} not found"}
    end
  end

  defp action(%{"kind" => "webhook", "url_secret" => s} = d, project, env) do
    with {:ok, url} <- secret(s, project, env),
         {:ok, signing} <- optional_secret(d["signing_secret"], project, env),
         do: {:ok, %{"type" => "webhook", "url" => url, "secret" => signing}}
  end

  defp action(_d, _project, _env), do: {:error, "unsupported delivery"}

  defp endpoint(org_id, env_id, id) do
    with {:error, _} <- Ket.Webhooks.get_endpoint(%{org_id: org_id, env_id: env_id}, id),
         do: Ket.Webhooks.get_endpoint(%{org_id: org_id, env_id: nil}, id)
  end

  defp email("mem_" <> _ = id, _project) do
    case Tenancy.get_member(id) do
      %{email: e, disabled_at: nil} when is_binary(e) -> e
      _ -> nil
    end
  end

  defp email(addr, _project), do: addr

  defp secret(name, project, env) do
    case Ket.Secrets.value(project.id, env.id, name) do
      {:ok, v} when is_binary(v) and v != "" -> {:ok, v}
      _ -> {:error, "secret #{name} has no value in this environment"}
    end
  end

  defp optional_secret(nil, _project, _env), do: {:ok, nil}
  defp optional_secret(name, project, env), do: secret(name, project, env)
end
