defmodule Ket.Integrations.Kinds.Umami do
  @moduledoc """
  Kind `umami` (12 §9.2, #244): Umami (Cloud or self-hosted, v2 and v3) keeps collecting and Ket polls its events
  (`events.source = 'import:umami'`), because Umami has no webhooks.

  - **Live**: every `poll_interval_s` (60 s) a sync run reads `GET /websites/:id/events` from the last poll minus
    `overlap_s` (5 min) to now, plus the sessions active then (`/websites/:id/sessions`: region, language, screen).
    Events the env already has are left out (`Ket.Integrations.Imports.unseen/2`).
  - **History**: a backfill run reads the same endpoints in windows of a day, newest first; a window with more than
    `window_events` events is halved. The cursor (`backfill.until`) is saved after every window, so the same
    `from`/`to` resumes. Each window also looks one hour back, so a visit that began before it keeps its start.
  - **Mapping** (12 §9.3): `eventType` 1 is `$pageview`, 2 the custom event's name; `sessionId` is the anonymous id
    `umami:<sessionId>`, `distinctId` (from `umami.identify`) the app user id with one `$identify` per session,
    `visitId` the session. A custom event's data is one more request per event (`/event-data/:id`), at most
    `max_detail_requests` per window: events over it have no properties (`without_properties` in the run stats). When
    Umami does not answer one, the events before it are written and the rest is read again later.
  - **Limits**: Umami Cloud allows 50 requests per 15 s and key. Ket sends at most one request per
    `request_interval_ms` (1 s) and credential, over every run of the node; a `429` is waited out, and a long one ends the slice, not the run.
  """
  @behaviour Ket.Integrations.Kind

  alias Ket.Integrations
  alias Ket.Integrations.Imports
  alias Ket.Integrations.Imports.Client

  @name "Umami"
  @cloud "https://api.umami.is/v1"
  @pause_ms 1000
  @day 86_400_000
  @min_window 60_000
  @max_pages 5_000
  @lookback 3_600_000
  # a backfill hands its job back after this long, so a cancel or a deploy never waits for a whole history
  @slice_ms 120_000

  @impl true
  def meta,
    do: %{
      title: @name,
      category: :analytics,
      description:
        "Imports Umami page views, custom events and identified visitors every minute, and history.",
      docs: "docs/guides/ket-as-non-collector.md"
    }

  @impl true
  def config_schema,
    do: %{
      "type" => "object",
      "required" => ["website_id"],
      "properties" =>
        Imports.config_properties()
        |> Map.merge(
          Imports.poll_properties(%{poll_s: 60, min_poll_s: 60, request_ms: @pause_ms})
        )
        |> Map.merge(%{
          "host" => %{
            "type" => "string",
            "format" => "uri",
            "maxLength" => 2048,
            "title" => "Umami URL",
            "default" => @cloud,
            "examples" => ["https://umami.example.com"]
          },
          "website_id" => %{
            "type" => "string",
            "pattern" => "^[0-9a-fA-F-]{36}$",
            "title" => "Website id"
          },
          "api_key" => %{
            "type" => "string",
            "writeOnly" => true,
            "maxLength" => 1024,
            "title" => "API key",
            "description" => "Umami Cloud, or a self-hosted key (`umami_...`)"
          },
          "username" => %{
            "type" => "string",
            "writeOnly" => true,
            "maxLength" => 255,
            "title" => "User name",
            "description" => "Self-hosted; a view-only user of the website's team is enough"
          },
          "password" => %{
            "type" => "string",
            "writeOnly" => true,
            "maxLength" => 1024,
            "title" => "Password"
          },
          "overlap_s" => %{
            "type" => "integer",
            "minimum" => 0,
            "maximum" => 86_400,
            "default" => 300,
            "title" => "Read again (seconds)",
            "description" => "How far each poll goes back before the last one, for late events"
          },
          "page_size" => %{
            "type" => "integer",
            "minimum" => 10,
            "maximum" => 10_000,
            "default" => 500,
            "title" => "Rows per request"
          },
          "window_events" => %{
            "type" => "integer",
            "minimum" => 100,
            "maximum" => 100_000,
            "default" => 20_000,
            "title" => "Events per window",
            "description" => "A longer window is split, so deep pages stay fast"
          },
          "max_detail_requests" => %{
            "type" => "integer",
            "minimum" => 0,
            "maximum" => 20_000,
            "default" => 1000,
            "title" => "Event data requests per window",
            "description" => "One per custom event with data; 0 imports no event properties"
          }
        })
    }

  @impl true
  def capabilities, do: ["event_source"]

  @impl true
  def poll_ms(config), do: (config["poll_interval_s"] || 60) * 1000

  @impl true
  def test(inst, _opts) do
    with {:ok, site} <- site(inst) do
      {:ok, %{"website" => str(site["name"]), "domain" => str(site["domain"])}}
    end
  end

  @impl true
  def health(inst, _opts) do
    with {:ok, _} <- site(inst), do: :ok
  end

  defp site(inst) do
    case get(inst, "", %{}) do
      {:ok, %{"id" => _} = site} -> {:ok, site}
      {:ok, _} -> {:error, "Umami does not know this website id"}
      other -> error(other)
    end
  end

  # --- runs ---------------------------------------------------------------------------------------------------------

  @impl true
  def sync(inst, %{kind: :backfill, params: params, cursor: cursor}, _opts) do
    with {:ok, from, to} <- Imports.window(params) do
      st = Imports.resume(cursor, params, %{"until" => to, "span" => @day})
      backfill(inst, from, st, %{}, System.monotonic_time(:millisecond))
    end
  end

  def sync(inst, %{cursor: cursor}, _opts) do
    now = System.system_time(:millisecond)
    live = (cursor || %{})["live"] || %{}
    from = (live["at"] || now) - (inst.config["overlap_s"] || 300) * 1000

    with {:ok, stats, visits} <- live(inst, from, now, live["visits"] || %{}, %{}) do
      {:ok, stats,
       %{
         "live" => %{"at" => now, "visits" => recent(visits, now)},
         "polled_at" => System.system_time(:millisecond)
       }}
    end
    |> limited(%{}, %{})
  end

  # after an outage one window can be too long to page through: the poll then goes forward in halves
  defp live(inst, from, to, visits, stats) do
    case events(inst, from, to) do
      {:ok, records} ->
        with {:ok, st, visits} <- ingest(inst, records, {from, to}, visits, :live) do
          live = %{"at" => to, "visits" => recent(visits, to)}
          Integrations.merge_cursor(inst.id, %{"live" => live})
          {:ok, add(stats, st), visits}
        end

      :split ->
        mid = from + div(to - from, 2)

        with {:ok, stats, visits} <- live(inst, from, mid, visits, stats),
             do: live(inst, mid, to, visits, stats)

      other ->
        other
    end
  end

  defp backfill(inst, from, %{"until" => until} = st, stats, t0) do
    start = max(from, until - st["span"])

    cond do
      until <= from ->
        {:ok, stats, %{"backfill" => Map.put(st, "done", true)}}

      System.monotonic_time(:millisecond) - t0 > @slice_ms ->
        {:more, stats, %{"backfill" => st}, 1}

      true ->
        case events(inst, start, until) do
          {:ok, records} ->
            store_window(inst, records, start, {from, st, stats, t0})

          :split ->
            backfill(inst, from, %{st | "span" => div(until - start, 2)}, stats, t0)

          other ->
            other
        end
        |> limited(stats, %{"backfill" => st})
    end
  end

  defp store_window(inst, records, start, {from, st, stats, t0}) do
    with {:ok, w, _} <- ingest(inst, records, {start, st["until"]}, %{}, :backfill) do
      st = %{st | "until" => start, "span" => min(st["span"] * 2, @day)}
      Integrations.merge_cursor(inst.id, %{"backfill" => st})
      backfill(inst, from, st, add(stats, Map.put(w, "windows", 1)), t0)
    end
  end

  # a long 429: the run goes on when the vendor allows it
  defp limited({:rate_limited, s}, stats, cursor),
    do: {:more, add(stats, %{"rate_limited" => 1}), cursor, max(s, 15)}

  defp limited({:status, _, _} = e, _stats, _cursor), do: error(e)
  defp limited(other, _stats, _cursor), do: other

  defp recent(visits, now),
    do: Map.filter(visits, fn {_, [_, last]} -> now - last < 2 * @lookback end)

  # the events from `from - 1 h` (for the starts of open visits) to `to`; `:split` when there are too many
  defp events(inst, from, to) do
    max = inst.config["window_events"] || 20_000
    range = %{"startAt" => from - @lookback, "endAt" => to}

    with {:ok, first} <- page(inst, "/events", range, 1) do
      if (first.capped or first.count > max) and to - from > @min_window,
        do: :split,
        else: rest(inst, "/events", range, first)
    end
  end

  defp rest(inst, path, range, first, acc \\ [], n \\ 1) do
    acc = [first.data | acc]
    got = acc |> Enum.map(&length/1) |> Enum.sum()

    cond do
      first.data == [] or (not first.capped and got >= first.count) ->
        {:ok, acc |> Enum.reverse() |> List.flatten()}

      n >= @max_pages ->
        {:error, "Umami answered #{path} with more than #{@max_pages} pages; raise page_size"}

      true ->
        with {:ok, next} <- page(inst, path, range, n + 1),
             :ok <- moved(first.data, next.data, path),
             do: rest(inst, path, range, Map.merge(first, %{data: next.data}), acc, n + 1)
    end
  end

  # a proxy or cache that drops the query string gives the first page for ever
  defp moved(same, same, path),
    do:
      {:error,
       "Umami answered two pages of #{path} with the same rows; check that a proxy or cache in front of it keeps " <>
         "the query string"}

  defp moved(_, _, _), do: :ok

  defp page(inst, path, range, n) do
    q = Map.merge(range, %{"page" => n, "pageSize" => inst.config["page_size"] || 500})

    case get(inst, path, q) do
      {:ok, %{"data" => data} = r} when is_list(data) ->
        count = if is_integer(r["count"]), do: r["count"], else: length(data)
        # `isCapped`: Umami stopped counting, so `count` is not the number of rows
        {:ok, %{data: Enum.filter(data, &is_map/1), count: count, capped: r["isCapped"] == true}}

      {:ok, _} ->
        {:error, "Umami answered #{path} without a list; is this Umami v2 or later?"}

      other ->
        other
    end
  end

  # `visits`: visit id → [start ms, last ms] of the visits earlier polls saw
  defp ingest(_inst, [], _from, visits, _mode), do: {:ok, %{"read" => 0}, visits}

  # `[from, to)`: the next window starts at `to`, and nothing is written twice at the seam
  defp ingest(inst, records, {from, to}, visits, mode) do
    timed = for r <- records, t = ms(r["createdAt"]), do: {t, r}
    visits = Enum.reduce(timed, visits, &visit/2)

    timed =
      timed |> Enum.filter(fn {t, _} -> t >= from and t < to end) |> Enum.sort_by(&elem(&1, 0))

    with {:ok, sessions} <- sessions(inst, timed),
         events = convert(timed, sessions, visits, inst.id),
         {:ok, fresh} <- Imports.unseen(inst, events, mode),
         {ready, without, failed} = details(inst, fresh),
         {:ok, stats} <- Imports.write(inst, ready, mode) do
      # the events from the failed one on are unseen next time: the cursor stays before this window
      failed ||
        {:ok, Map.merge(stats, %{"seen" => length(timed), "without_properties" => without}),
         visits}
    end
  end

  defp visit({t, r}, visits) do
    case str(r["visitId"] || r["sessionId"]) do
      nil -> visits
      v -> Map.update(visits, v, [t, t], fn [a, b] -> [min(a, t), max(b, t)] end)
    end
  end

  # region, language, screen and the identified user are on the session only
  defp sessions(_inst, []), do: {:ok, %{}}

  defp sessions(inst, timed) do
    {{lo, _}, {hi, _}} = {List.first(timed), List.last(timed)}
    range = %{"startAt" => lo, "endAt" => hi + 1}

    with {:ok, first} <- page(inst, "/sessions", range, 1),
         {:ok, list} <- rest(inst, "/sessions", range, first),
         do: {:ok, Map.new(list, &{&1["id"], &1})}
  end

  # --- mapping ------------------------------------------------------------------------------------------------------

  @doc false
  # `{source_id, ket_event}` of time-ordered `{ms, umami event}`
  def convert(timed, sessions, visits, int_id) do
    events =
      for {t, r} <- timed, name = event_name(r), is_binary(r["sessionId"]) do
        s = sessions[r["sessionId"]] || %{}
        v = str(r["visitId"]) || r["sessionId"]
        [start, _] = visits[v] || [t, t]
        user = str(r["distinctId"] || s["distinctId"])

        ev =
          %{
            "event" => name,
            "ts" => iso(t),
            "anonymous_id" => "umami:" <> r["sessionId"],
            "session_id" => Imports.session_id(int_id, v, start),
            "properties" => props(r, s)
          }
          |> put("app_user_id", user)

        {r["id"] || "#{v}:#{t}:#{name}", ev, r["eventType"] == 2 and r["hasData"] in [true, 1]}
      end

    identify =
      events
      |> Enum.filter(fn {_, ev, _} -> ev["app_user_id"] end)
      |> Enum.uniq_by(fn {_, ev, _} -> {ev["anonymous_id"], ev["app_user_id"]} end)
      |> Enum.map(fn {_, ev, _} ->
        {"identify:#{ev["anonymous_id"]}:#{ev["app_user_id"]}",
         %{ev | "event" => "$identify", "properties" => %{}}}
      end)

    identify ++
      Enum.map(events, fn {id, ev, data?} ->
        {id, if(data?, do: Map.put(ev, :data, id), else: ev)}
      end)
  end

  defp event_name(%{"eventType" => 1}), do: "$pageview"
  defp event_name(%{"eventType" => 2, "eventName" => n}) when is_binary(n) and n != "", do: n

  # v2 answers have no type for a page view in some releases; links, pixels and performance rows are not events here
  defp event_name(%{"eventType" => t}) when t != nil, do: nil
  defp event_name(%{"eventName" => n}) when is_binary(n) and n != "", do: n
  defp event_name(%{"urlPath" => p}) when is_binary(p), do: "$pageview"
  defp event_name(_), do: nil

  @browsers %{
    "chrome" => "Chrome",
    "chromium-webview" => "Chrome",
    "crios" => "Chrome",
    "edge" => "Edge",
    "edge-chromium" => "Edge",
    "edge-ios" => "Edge",
    "firefox" => "Firefox",
    "fxios" => "Firefox",
    "safari" => "Safari",
    "ios" => "Safari",
    "ios-webview" => "Safari",
    "opera" => "Opera",
    "opera-mini" => "Opera",
    "samsung" => "Samsung Internet",
    "ie" => "Internet Explorer",
    "yandexbrowser" => "Yandex"
  }

  defp props(r, s) do
    path = str(r["urlPath"]) || "/"

    %{
      "$host" => str(r["hostname"]),
      "$pathname" => path,
      "$current_url" => link(str(r["hostname"]), path, r["urlQuery"]),
      "$title" => str(r["pageTitle"]),
      "$referrer" => link(str(r["referrerDomain"]), str(r["referrerPath"]), r["referrerQuery"]),
      "$browser" => browser(str(r["browser"] || s["browser"])),
      "$os" => os(str(r["os"] || s["os"])),
      "$device_type" => device(str(r["device"] || s["device"])),
      "$locale" => str(s["language"]),
      "$geo_country" => str(r["country"] || s["country"]),
      "$geo_region" => region(str(s["region"])),
      "$geo_city" => str(r["city"] || s["city"])
    }
    |> Map.merge(Imports.screen(s["screen"]))
    |> Map.reject(fn {_, v} -> is_nil(v) end)
  end

  defp link(nil, _path, _query), do: nil
  defp link(host, path, q), do: "https://#{host}#{path}#{query(q)}"

  defp query(q) when is_binary(q) and q != "", do: "?" <> String.trim_leading(q, "?")
  defp query(_), do: ""

  defp browser(nil), do: nil
  defp browser(b), do: @browsers[b] || String.capitalize(b)
  defp os("Mac OS"), do: "macOS"
  defp os("Windows" <> _), do: "Windows"
  defp os(o), do: o
  defp device(d) when d in ["laptop", "desktop"], do: "desktop"
  defp device(d), do: d
  # `IT-25` (ISO 3166-2): the country has its own column
  defp region(<<_::binary-2, "-", rest::binary>>), do: rest
  defp region(r), do: r

  # --- event data ---------------------------------------------------------------------------------------------------

  # the events with their data up to the first request that failed, how many go without it, and that failure: an event
  # written without its properties would count as seen and never get them
  defp details(inst, events) do
    max = inst.config["max_detail_requests"] || 1000

    {done, _, without, failed} =
      Enum.reduce_while(events, {[], 0, 0, nil}, fn
        {sid, %{data: id} = ev}, {_, n, _, _} = acc ->
          answer = if n < max, do: data(inst, id), else: :none
          detail(answer, {sid, Map.delete(ev, :data)}, acc)

        e, {done, n, without, _} ->
          {:cont, {[e | done], n, without, nil}}
      end)

    {Enum.reverse(done), without, failed}
  end

  defp detail({:ok, props}, {sid, ev}, {done, n, without, _}) do
    ev = Map.update!(ev, "properties", &Map.merge(props, &1))
    {:cont, {[{sid, ev} | done], n + 1, without, nil}}
  end

  defp detail(:none, event, {done, n, without, _}),
    do: {:cont, {[event | done], n + 1, without + 1, nil}}

  defp detail(failed, _event, {done, n, without, _}), do: {:halt, {done, n, without, failed}}

  defp data(inst, id) do
    case get(inst, "/event-data/" <> URI.encode(id, &URI.char_unreserved?/1), %{}) do
      {:ok, rows} when is_list(rows) -> {:ok, data_props(rows)}
      {:ok, %{"data" => rows}} when is_list(rows) -> {:ok, data_props(rows)}
      {:ok, _} -> :none
      # gone, or a release without this endpoint: asking again changes nothing
      {:status, s, _} when s in 400..499 and s not in [401, 408] -> :none
      failed -> failed
    end
  end

  @doc false
  # rows of `event_data`: dataType 1 string, 2 number, 3 boolean, 4 date, 5 array; nested keys are dotted
  def data_props(rows) do
    for %{} = r <- rows, k = str(r["dataKey"] || r["eventKey"] || r["propertyName"]), into: %{} do
      {k, data_value(r)}
    end
  end

  defp data_value(%{"dataType" => 2} = r), do: number(r["numberValue"]) || r["stringValue"]
  defp data_value(%{"dataType" => 3, "stringValue" => v}), do: v in ["true", true]
  defp data_value(%{"dataType" => 4} = r), do: r["dateValue"] || r["stringValue"]

  defp data_value(%{"dataType" => 5, "stringValue" => v}) when is_binary(v) do
    case Jason.decode(v) do
      {:ok, list} -> list
      _ -> v
    end
  end

  defp data_value(r), do: r["stringValue"] || number(r["numberValue"]) || r["dateValue"]

  defp number(n) when is_number(n), do: n

  defp number(s) when is_binary(s) do
    case Float.parse(s) do
      {f, ""} -> if f == trunc(f) and abs(f) < 1.0e15, do: trunc(f), else: f
      _ -> nil
    end
  end

  defp number(_), do: nil

  # --- requests -----------------------------------------------------------------------------------------------------

  defp get(inst, path, query, relogin \\ true) do
    with {:ok, token} <- token(inst),
         {:status, 401, _} = refused <- get_as(inst, path, query, token) do
      # a login's token ends during a long run
      if relogin and Process.delete(login_key(inst)) != nil,
        do: get(inst, path, query, false),
        else: refused
    end
  end

  defp get_as(inst, path, query, token) do
    id = URI.encode(inst.config["website_id"] || "", &URI.char_unreserved?/1)
    q = if query == %{}, do: "", else: "?" <> URI.encode_query(query)

    request(inst, %{
      method: "GET",
      url: "#{base(inst)}/websites/#{id}#{path}#{q}",
      headers: [{"authorization", "Bearer " <> token}]
    })
  end

  defp request(inst, req) do
    req
    |> Map.merge(%{name: @name, mod: __MODULE__, config: inst.config, pause_ms: @pause_ms})
    |> Map.put(:credentials, inst.credentials)
    |> Client.request()
  end

  # Cloud takes the API key; a self-hosted Umami only the token its login answers (kept for this run)
  defp token(%{credentials: %{"api_key" => k}}) when is_binary(k) and k != "", do: {:ok, k}

  defp token(%{credentials: %{"username" => u, "password" => p}} = inst)
       when is_binary(u) and is_binary(p) do
    case Process.get(login_key(inst)) do
      nil -> login(inst, %{"username" => u, "password" => p})
      t -> {:ok, t}
    end
  end

  defp token(_), do: {:error, "set an API key (Umami Cloud) or a user name and password"}

  defp login_key(inst), do: {__MODULE__, inst.id, base(inst), inst.credentials["username"]}

  defp login(inst, body) do
    req = %{
      method: "POST",
      url: base(inst) <> "/auth/login",
      headers: [{"content-type", "application/json"}],
      body: Jason.encode!(body)
    }

    case request(inst, req) do
      {:ok, %{"token" => t}} when is_binary(t) ->
        Process.put(login_key(inst), t)
        {:ok, t}

      {:ok, _} ->
        {:error, "Umami's login answered without a token"}

      other ->
        other
    end
  end

  defp base(inst) do
    host = String.trim_trailing(inst.config["host"] || @cloud, "/")

    cond do
      String.ends_with?(host, ["/v1", "/api"]) -> host
      URI.parse(host).host == "api.umami.is" -> host <> "/v1"
      true -> host <> "/api"
    end
  end

  defp error(e), do: Client.error(e, @name, "API key or login")

  # --- helpers ------------------------------------------------------------------------------------------------------

  defp add(a, b), do: Map.merge(a, b, fn _k, x, y -> x + y end)
  defp put(map, _k, nil), do: map
  defp put(map, k, v), do: Map.put(map, k, v)
  defp str(s) when is_binary(s) and s != "", do: s
  defp str(_), do: nil

  # ISO 8601 with a zone, or `2026-12-01 10:00:00` (UTC)
  defp ms(s) when is_binary(s) do
    with {:error, _} <- DateTime.from_iso8601(s),
         {:ok, n} <- NaiveDateTime.from_iso8601(s) do
      n |> DateTime.from_naive!("Etc/UTC") |> DateTime.to_unix(:millisecond)
    else
      {:ok, dt, _} -> DateTime.to_unix(dt, :millisecond)
      _ -> nil
    end
  end

  defp ms(_), do: nil
  defp iso(ms), do: ms |> DateTime.from_unix!(:millisecond) |> DateTime.to_iso8601()
end
