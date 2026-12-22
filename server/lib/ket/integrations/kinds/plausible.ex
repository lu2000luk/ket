defmodule Ket.Integrations.Kinds.Plausible do
  @moduledoc """
  Kind `plausible` (12 §9.2, #245): Plausible (Cloud or Community Edition) has no visitor id and no raw events in its
  API, so Ket imports its numbers into `imported_aggregates` (`Ket.Integrations.Imports.Aggregates`) from the Stats
  API v2 (`POST /api/v2/query`): web analytics and trends of the imported metrics, no users.

  - **Live**: every `poll_interval_s` (15 min) a sync run reads yesterday and today, by hour and by day: the totals,
    then each of `breakdowns` (page, hostname, goal, entry and exit page, source, channel, UTM, device, browser, OS,
    country, region, city). A value read again replaces the earlier one. After an outage it starts at the last day a
    poll finished on, at most `catch_up_days` back.
  - **History**: a backfill run does the same per month, newest first; the cursor keeps the month and the step.
  - **Budget**: Plausible allows 600 requests per hour and team, whichever key sends them. Ket counts its requests per
    API key and UTC hour over every install with that key and stops at `requests_per_hour` (540); a backfill stops at
    80 % of it, so live polls always have room. A run out of budget goes on in the next hour where it stopped.

  Hours are UTC instants: the answer's `date_range` has the site's UTC offset, and a window over a daylight saving
  change is asked again in halves until each part has one offset.
  """
  @behaviour Ket.Integrations.Kind

  alias Ket.Integrations
  alias Ket.Integrations.Imports
  alias Ket.Integrations.Imports.{Aggregates, Client}

  @name "Plausible"
  @pause_ms 200
  @page 10_000
  @max_pages 20
  @slice_ms 120_000
  @budget 540
  @hour 3600
  @day 86_400

  @session ["visitors", "visits", "pageviews", "bounce_rate", "visit_duration"]
  @event ["visitors", "visits", "pageviews"]
  # breakdown → {the API's dimensions, metrics}
  @breakdowns %{
    "page" => {["event:page"], @event},
    "hostname" => {["event:hostname"], @event},
    "goal" => {["event:goal"], ["visitors", "events"]},
    "entry_page" => {["visit:entry_page"], @session},
    "exit_page" => {["visit:exit_page"], @session},
    "source" => {["visit:source"], @session},
    "channel" => {["visit:channel"], @session},
    "utm_source" => {["visit:utm_source"], @session},
    "utm_medium" => {["visit:utm_medium"], @session},
    "utm_campaign" => {["visit:utm_campaign"], @session},
    "utm_content" => {["visit:utm_content"], @session},
    "utm_term" => {["visit:utm_term"], @session},
    "device" => {["visit:device"], @session},
    "browser" => {["visit:browser"], @session},
    "os" => {["visit:os"], @session},
    "country" => {["visit:country"], @session},
    "region" => {["visit:country", "visit:region_name"], @session},
    "city" => {["visit:country", "visit:city_name"], @session}
  }
  @order ~w(page hostname goal entry_page exit_page source channel utm_source utm_medium utm_campaign utm_content
    utm_term device browser os country region city)

  @impl true
  def meta,
    do: %{
      title: @name,
      category: :analytics,
      description:
        "Imports Plausible's hourly and daily numbers every 15 minutes: web analytics and trends, no users.",
      docs: "docs/guides/ket-as-non-collector.md"
    }

  @impl true
  def config_schema,
    do: %{
      "type" => "object",
      "required" => ["site_id", "api_key"],
      "properties" =>
        Imports.config_properties()
        |> Map.take(["env_id"])
        |> Map.merge(
          Imports.poll_properties(%{poll_s: 900, min_poll_s: 300, request_ms: @pause_ms})
        )
        |> Map.merge(Imports.catch_up_property())
        |> Map.merge(%{
          "host" => %{
            "type" => "string",
            "format" => "uri",
            "maxLength" => 2048,
            "title" => "Plausible URL",
            "default" => "https://plausible.io",
            "examples" => ["https://plausible.example.com"]
          },
          "site_id" => %{
            "type" => "string",
            "minLength" => 1,
            "maxLength" => 255,
            "title" => "Site",
            "description" => "The domain as Plausible shows it",
            "examples" => ["example.com"]
          },
          "api_key" => %{
            "type" => "string",
            "writeOnly" => true,
            "maxLength" => 512,
            "title" => "Stats API key"
          },
          "breakdowns" => %{
            "type" => "array",
            "title" => "Breakdowns",
            "items" => %{"type" => "string", "enum" => @order},
            "maxItems" => length(@order),
            "default" => @order,
            "description" => "Each is two requests per poll, one per month and unit in a backfill"
          },
          "hourly_breakdowns" => %{
            "type" => "boolean",
            "default" => true,
            "title" => "Breakdowns by hour",
            "description" => "Off: breakdowns by day only, half the requests"
          },
          "include_imports" => %{
            "type" => "boolean",
            "default" => true,
            "title" => "Include data imported into Plausible"
          },
          "requests_per_hour" => %{
            "type" => "integer",
            "minimum" => 10,
            "maximum" => 1_000_000,
            "default" => @budget,
            "title" => "Requests per hour",
            "description" => "Of this API key; Plausible Cloud allows 600 per team"
          }
        })
    }

  @impl true
  def capabilities, do: ["event_source"]

  @impl true
  def poll_ms(config), do: (config["poll_interval_s"] || 900) * 1000

  @impl true
  def test(inst, _opts) do
    case today(inst) do
      {:ok, date, _, visitors} ->
        {:ok, %{"date" => Date.to_iso8601(date), "visitors_today" => visitors}}

      {:rate_limited, _} ->
        {:ok, %{"note" => "rate limited"}}

      other ->
        error(other)
    end
  end

  # the polls are the check, a probe every 5 minutes would spend the hourly budget; after a failed poll one request
  # tells whether it is still broken (a failing install does not poll)
  @impl true
  def health(inst, _opts) do
    if is_binary((inst.cursor || %{})["error"]) do
      case today(inst) do
        {:ok, _, _, _} -> :ok
        {:rate_limited, _} -> :ok
        other -> error(other)
      end
    else
      :ok
    end
  end

  # --- runs ---------------------------------------------------------------------------------------------------------

  @impl true
  def sync(inst, %{kind: :backfill, params: params, cursor: cursor}, _opts) do
    with {:ok, from, to} <- Imports.window(params) do
      last = Enum.min([date(to - 1), Date.add(Date.utc_today(), 1)], Date)
      init = %{"until" => Date.to_iso8601(last), "step" => 0}
      st = Imports.resume(cursor, params, init)

      inst
      |> backfill(date(from), st, %{}, System.monotonic_time(:millisecond))
      |> error()
    end
  end

  def sync(inst, %{cursor: cursor}, _opts) do
    live = (cursor || %{})["live"] || %{}

    result =
      with {:ok, today, _offset, _} <- today(inst),
           from = live_from(inst, live["day"], today),
           {:ok, parts} <- offsets(inst, from, today),
           do: {:steps, today, steps(inst, {from, today, parts}, live["step"] || 0, %{}, :live)}

    case result do
      {:steps, today, ended} -> polled(ended, live, Date.to_iso8601(today))
      {:rate_limited, _} -> {:ok, %{"rate_limited" => 1}, polled_now()}
      other -> error(other)
    end
  end

  # `day`: every step has read up to it. A poll that went on where an earlier one stopped: the day that one began
  defp polled({:ok, stats}, live, today) do
    live = %{"day" => live["began"] || today, "step" => 0}
    {:ok, stats, Map.put(polled_now(), "live", live)}
  end

  # out of budget: the next poll starts with the breakdowns this one did not reach
  defp polled({:halt, step, _wait, stats}, live, today) do
    live = %{"day" => live["day"] || today, "began" => live["began"] || today, "step" => step}
    {:ok, add(stats, %{"rate_limited" => 1}), Map.put(polled_now(), "live", live)}
  end

  defp polled(failed, _live, _today), do: error(failed)

  defp polled_now, do: %{"polled_at" => System.system_time(:millisecond)}

  defp live_from(inst, day, today) do
    day = if day, do: Date.from_iso8601!(day), else: today
    Imports.catch_up(inst.config, Date.add(day, -1), today)
  end

  # calendar months, the newest first; `until` is the newest day that is not done
  defp backfill(inst, from, st, stats, t0) do
    until = Date.from_iso8601!(st["until"])

    if Date.before?(until, from) do
      {:ok, stats, %{"backfill" => Map.put(st, "done", true)}}
    else
      first = Enum.max([Date.beginning_of_month(until), from], Date)

      case offsets(inst, first, until, :backfill) do
        {:ok, parts} ->
          month(inst, {from, first, until, parts}, st, stats, t0)

        {:rate_limited, wait} ->
          {:more, add(stats, %{"rate_limited" => 1}), %{"backfill" => st}, max(wait, 15)}

        other ->
          other
      end
    end
  end

  # totals, then each breakdown, by day and by hour; `{:halt, step, wait_s, stats}` when the budget ends
  defp steps(inst, window, start, stats, mode) do
    all = all_steps(inst.config)

    all
    |> Enum.with_index()
    |> Enum.drop(if(start < length(all), do: start, else: 0))
    |> Enum.reduce_while({:ok, stats}, fn {step, i}, {:ok, stats} ->
      case step(inst, window, step, mode) do
        {:ok, n} ->
          {:cont, {:ok, add(stats, %{"read" => n, "written" => n})}}

        {:rate_limited, wait} ->
          {:halt, {:halt, i, max(wait, 15), stats}}

        # a goal list, a dimension this version or plan lacks: the other breakdowns still import
        {:status, s, _} when s in [400, 402, 422] and elem(step, 0) != nil ->
          {:cont, {:ok, add(stats, %{"skipped_breakdowns" => 1})}}

        other ->
          {:halt, other}
      end
    end)
  end

  defp all_steps(config) do
    chosen = config["breakdowns"] || @order

    for dim <- [nil | Enum.filter(@order, &(&1 in chosen))],
        unit <- ["day", "hour"],
        unit == "day" or dim == nil or config["hourly_breakdowns"] != false,
        do: {dim, unit}
  end

  defp step(inst, {from, to, parts}, {dim, unit}, mode) do
    {dims, metrics} = if dim, do: @breakdowns[dim], else: {[], @session}

    q = %{
      "date_range" => [Date.to_iso8601(from), Date.to_iso8601(to)],
      "dimensions" => ["time:" <> unit | dims],
      "metrics" => metrics
    }

    with {:ok, results} <- all(inst, q, mode, 0, []) do
      Aggregates.write(inst, Enum.flat_map(results, &rows(&1, dim, unit, metrics, parts)))
    end
  end

  defp month(inst, {from, first, until, parts}, st, stats, t0) do
    case steps(inst, {first, until, parts}, st["step"], %{}, :backfill) do
      {:ok, s} ->
        st = %{st | "until" => first |> Date.add(-1) |> Date.to_iso8601(), "step" => 0}
        Integrations.merge_cursor(inst.id, %{"backfill" => st})
        stats = stats |> add(s) |> add(%{"months" => 1})

        if System.monotonic_time(:millisecond) - t0 > @slice_ms,
          do: {:more, stats, %{"backfill" => st}, 1},
          else: backfill(inst, from, st, stats, t0)

      {:halt, step, wait, s} ->
        stats = stats |> add(s) |> add(%{"rate_limited" => 1})
        {:more, stats, %{"backfill" => %{st | "step" => step}}, wait}

      other ->
        other
    end
  end

  # --- rows ---------------------------------------------------------------------------------------------------------

  @doc false
  # one result as rows of `Imports.Aggregates`; rates become their parts
  def rows(%{"dimensions" => [time | values], "metrics" => numbers}, dim, unit, metrics, parts)
      when is_binary(time) and is_list(numbers) do
    case at(unit, time, parts) do
      {:ok, at} ->
        {suffix, seconds} = if unit == "day", do: {"_day", @day}, else: {"", @hour}

        for {metric, v} <- sums(metrics, numbers), v > 0 do
          %{metric: metric <> suffix, at: at, seconds: seconds, dims: dims(dim, values), value: v}
        end

      _ ->
        []
    end
  end

  def rows(_, _, _, _, _), do: []

  # rates cannot be added up: a bounce rate and an average duration become totals of the visits
  defp sums(metrics, numbers) do
    m =
      metrics
      |> Enum.zip(numbers)
      |> Map.new(fn {k, v} -> {k, if(is_number(v), do: v, else: 0)} end)

    visits = Map.get(m, "visits", 0)

    m
    |> Map.drop(~w(bounce_rate visit_duration))
    |> Map.put("bounces", Map.get(m, "bounce_rate", 0) * visits / 100)
    |> Map.put("duration_s", Map.get(m, "visit_duration", 0) * visits)
  end

  # `2026-12-01`, or the site's own hour `2026-12-01 09:00:00`
  defp at("day", time, _parts) do
    with {:ok, d} <- Date.from_iso8601(String.slice(time, 0, 10)),
         do: DateTime.new(d, ~T[00:00:00])
  end

  defp at("hour", time, parts) do
    with {:ok, n} <- NaiveDateTime.from_iso8601(time) do
      day = NaiveDateTime.to_date(n)

      {_, _, first, last} =
        Enum.find(parts, List.last(parts), fn {from, to, _, _} ->
          not Date.before?(day, from) and not Date.after?(day, to)
        end)

      # a change of the clock is at night: on that day the hours from 3 have the new offset
      offset = if n.hour < 3, do: first, else: last
      {:ok, n |> NaiveDateTime.add(-offset) |> DateTime.from_naive!("Etc/UTC")}
    end
  end

  defp dims(nil, _), do: %{}

  defp dims(dim, [country, name]) when dim in ["region", "city"],
    do: %{dim => known(name), "within" => known(country)}

  defp dims(dim, [v | _]), do: %{dim => v |> known() |> value(dim)}
  defp dims(_, _), do: %{}

  defp known(v) when v in ["(none)", "(not set)", "Direct / None", nil], do: ""
  defp known(v), do: to_string(v)

  defp value("Laptop", "device"), do: "desktop"
  defp value(v, "device"), do: String.downcase(v)
  defp value("Mac", "os"), do: "macOS"
  defp value("GNU/Linux", "os"), do: "Linux"
  defp value("Microsoft Edge", "browser"), do: "Edge"
  defp value(v, _), do: v

  # --- requests -----------------------------------------------------------------------------------------------------

  # the site's own date now, its UTC offset and today's visitors
  defp today(inst) do
    with {:ok, r} <- api_query(inst, %{"date_range" => "day", "metrics" => ["visitors"]}, :live) do
      case range(r) do
        {:ok, {date, offset}, _} -> {:ok, date, offset, visitors(r)}
        _ -> {:error, "Plausible answered without a date range; Ket needs the Stats API v2"}
      end
    end
  end

  defp visitors(%{"results" => [%{"metrics" => [n | _]} | _]}) when is_number(n), do: n
  defp visitors(_), do: 0

  # `[{from, to, offset at the start, offset at the end}]`: the window in parts of one UTC offset each, or of one day
  defp offsets(inst, from, to, mode \\ :live) do
    q = %{
      "date_range" => [Date.to_iso8601(from), Date.to_iso8601(to)],
      "metrics" => ["visitors"]
    }

    with {:ok, r} <- api_query(inst, q, mode) do
      case range(r) do
        {:ok, {_, a}, {_, b}} when a == b or from == to ->
          {:ok, [{from, to, a, b}]}

        {:ok, _, _} ->
          halves(inst, from, to, mode)

        _ ->
          {:error, "Plausible answered without a date range; Ket needs the Stats API v2"}
      end
    end
  end

  defp halves(inst, from, to, mode) do
    mid = Date.add(from, div(Date.diff(to, from), 2))

    with {:ok, left} <- offsets(inst, from, mid, mode),
         {:ok, right} <- offsets(inst, Date.add(mid, 1), to, mode),
         do: {:ok, left ++ right}
  end

  defp range(%{"query" => %{"date_range" => [a, b]}}) when is_binary(a) and is_binary(b) do
    with {:ok, a} <- side(a), {:ok, b} <- side(b), do: {:ok, a, b}
  end

  defp range(_), do: :error

  defp side(s) do
    with {:ok, _, offset} <- DateTime.from_iso8601(s),
         {:ok, date} <- Date.from_iso8601(String.slice(s, 0, 10)),
         do: {:ok, {date, offset}}
  end

  defp all(_inst, _q, _mode, @max_pages, acc), do: {:ok, acc}

  defp all(inst, q, mode, n, acc) do
    page = %{"limit" => @page, "offset" => n * @page}

    case api_query(inst, Map.put(q, "pagination", page), mode) do
      {:ok, %{"results" => rows}} when is_list(rows) and length(rows) < @page ->
        {:ok, rows ++ acc}

      {:ok, %{"results" => rows}} when is_list(rows) ->
        all(inst, q, mode, n + 1, rows ++ acc)

      {:ok, _} ->
        {:error, "Plausible answered without results; Ket needs the Stats API v2"}

      other ->
        other
    end
  end

  defp api_query(inst, q, mode) do
    with :ok <- take(inst, mode) do
      include = inst.config["include_imports"] != false
      q = Map.put(q, "site_id", inst.config["site_id"])
      q = if include, do: Map.put(q, "include", %{"imports" => true}), else: q
      host = String.trim_trailing(inst.config["host"] || "https://plausible.io", "/")

      %{
        name: @name,
        mod: __MODULE__,
        config: inst.config,
        credentials: inst.credentials,
        pause_ms: @pause_ms,
        method: "POST",
        url: host <> "/api/v2/query",
        headers: [
          {"authorization", "Bearer " <> to_string(inst.credentials["api_key"])},
          {"content-type", "application/json"}
        ],
        body: Jason.encode!(q)
      }
      |> Client.request()
      |> case do
        # the limit is per clock hour: another tool of the team used the rest of it
        {:rate_limited, _} -> {:rate_limited, next_hour()}
        other -> other
      end
    end
  end

  # one request of this UTC hour, counted on the install and summed over the installs with the same key
  defp take(inst, mode) do
    limit = inst.config["requests_per_hour"] || @budget
    limit = if mode == :backfill, do: div(limit * 8, 10), else: limit
    hour = div(System.system_time(:second), @hour)
    key = key_hash(inst)

    others =
      for %{"quota" => %{"key" => ^key, "hour" => ^hour, "used" => n}} <-
            Integrations.cursors("plausible"),
          do: n

    if Enum.sum(others) >= limit do
      {:rate_limited, next_hour()}
    else
      # `integrations.test` of settings that are not saved has no install to count on
      inst.id && Integrations.merge_cursor(inst.id, &%{"quota" => used(&1["quota"], key, hour)})

      :ok
    end
  end

  defp used(%{"key" => k, "hour" => h, "used" => n} = quota, k, h), do: %{quota | "used" => n + 1}
  defp used(_, key, hour), do: %{"key" => key, "hour" => hour, "used" => 1}

  defp key_hash(inst) do
    :crypto.hash(:sha256, ["ket:plausible", to_string(inst.credentials["api_key"])])
    |> binary_part(0, 8)
    |> Base.encode16(case: :lower)
  end

  defp next_hour, do: @hour - rem(System.system_time(:second), @hour) + 5

  defp error({:ok, _, _} = ok), do: ok
  defp error({:more, _, _, _} = more), do: more
  defp error(e), do: Client.error(e, @name, "Stats API key")

  defp add(a, b), do: Map.merge(a, b, fn _k, x, y -> x + y end)
  defp date(ms), do: ms |> DateTime.from_unix!(:millisecond) |> DateTime.to_date()
end
