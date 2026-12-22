defmodule Ket.Integrations.Kinds.Matomo do
  @moduledoc """
  Kind `matomo` (12 §9.2, #244): Matomo (On-Premise or Cloud) keeps collecting and Ket polls its Visits Log
  (`events.source = 'import:matomo'`).

  - **Live**: every `poll_interval_s` (60 s) a sync run reads `Live.getLastVisitsDetails` for the visits with an
    action since the last poll minus `overlap_s` (10 min). A visit comes back whole each time it grows; every action
    has a stable id (visit, time, type, content), so only new actions are written.
  - **History**: a backfill run reads one day at a time, newest first, in pages of `page_size` visits; a page Matomo
    cannot build in time (5xx, timeout) is asked for again at half the size. The cursor keeps the day and the offset.
  - **Mapping** (12 §9.3): page views `$pageview`, events `event_name` (default `{category}/{action}`), goals `$goal`,
    orders `$purchase`, downloads `$download`, outlinks `$outlink`, site searches `$search`, abandoned carts
    `$cart_updated`, content `content`. `visitorId` is the anonymous id `matomo:<visitorId>`, `userId` the app user id,
    `idVisit` the session, `custom_dimensions` user properties.
  - **Visits Log off**: Matomo then answers "Visits log is deactivated". The install becomes `degraded` with that
    reason and imports hourly totals and daily breakdowns of the Reporting API into `imported_aggregates` every
    `aggregate_interval_s` (15 min), 12 §9.2. Every poll still asks for the log first: once it is on again, the raw
    import continues from its own cursor, so nothing in between is lost.
  """
  @behaviour Ket.Integrations.Kind

  alias Ket.Integrations
  alias Ket.Integrations.Imports
  alias Ket.Integrations.Imports.{Aggregates, Client}

  @name "Matomo"
  @pause_ms 250
  @slice_ms 120_000
  @min_page 10
  @hour 3600
  @day 86_400
  @refused {:error,
            "Matomo refused the reports of this site; check what the token's user may read"}

  @impl true
  def meta,
    do: %{
      title: @name,
      category: :analytics,
      description:
        "Imports Matomo visits every minute with page views, events, goals and orders, and history.",
      docs: "docs/guides/ket-as-non-collector.md"
    }

  @impl true
  def config_schema,
    do: %{
      "type" => "object",
      "required" => ["url", "site_id", "token_auth"],
      "properties" =>
        Imports.config_properties()
        |> Map.merge(
          Imports.poll_properties(%{poll_s: 60, min_poll_s: 60, request_ms: @pause_ms})
        )
        |> Map.merge(Imports.catch_up_property())
        |> Map.merge(%{
          "url" => %{
            "type" => "string",
            "format" => "uri",
            "maxLength" => 2048,
            "title" => "Matomo URL",
            "examples" => ["https://example.matomo.cloud"]
          },
          "site_id" => %{
            "type" => "string",
            "pattern" => "^[0-9]{1,10}$",
            "title" => "Site id"
          },
          "token_auth" => %{
            "type" => "string",
            "writeOnly" => true,
            "maxLength" => 512,
            "title" => "Auth token",
            "description" => "Of a user with view access to the site"
          },
          "event_name" => %{
            "type" => "string",
            "minLength" => 1,
            "maxLength" => 200,
            "default" => "{category}/{action}",
            "title" => "Event names",
            "description" => "{category}, {action} and {name} of the Matomo event"
          },
          "custom_dimensions" => %{
            "type" => "object",
            "title" => "Custom dimensions",
            "additionalProperties" => %{"type" => "string", "minLength" => 1, "maxLength" => 200},
            "description" => "dimension id => property name, for example 1 => plan"
          },
          "overlap_s" => %{
            "type" => "integer",
            "minimum" => 0,
            "maximum" => 86_400,
            "default" => 600,
            "title" => "Read again (seconds)",
            "description" => "How far each poll goes back before the last one, for late actions"
          },
          "page_size" => %{
            "type" => "integer",
            "minimum" => @min_page,
            "maximum" => 10_000,
            "default" => 500,
            "title" => "Visits per request"
          },
          "aggregate_interval_s" => %{
            "type" => "integer",
            "minimum" => 60,
            "maximum" => 86_400,
            "default" => 900,
            "title" => "Totals every (seconds)",
            "description" => "Only while the Visits Log is off"
          },
          "report_rows" => %{
            "type" => "integer",
            "minimum" => 10,
            "maximum" => 10_000,
            "default" => 500,
            "title" => "Rows per report",
            "description" => "Only while the Visits Log is off"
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
      log =
        case api(inst, "Live.getLastVisitsDetails", %{
               "period" => "day",
               "date" => "today",
               "filter_limit" => 1
             }) do
          {:ok, _} -> "on"
          :visits_log_off -> "off"
          _ -> "unknown"
        end

      {:ok, %{"site" => site["name"], "timezone" => site["timezone"], "visits_log" => log}}
    end
  end

  @impl true
  def health(inst, _opts) do
    with {:ok, _} <- site(inst), do: :ok
  end

  defp site(inst) do
    case api(inst, "SitesManager.getSiteFromId", %{}) do
      {:ok, %{"idsite" => _} = s} -> {:ok, s}
      {:ok, [%{"idsite" => _} = s | _]} -> {:ok, s}
      {:ok, _} -> {:error, "Matomo does not know this site id"}
      other -> error(other)
    end
  end

  # --- runs ---------------------------------------------------------------------------------------------------------

  @impl true
  def sync(inst, %{kind: :backfill, params: params, cursor: cursor}, _opts) do
    with {:ok, from, to} <- Imports.window(params) do
      # a day of the site can start 14 h before or after the UTC day: one more on each side, filtered by time
      last = Date.add(date(to - 1), 1)
      init = %{"day" => Date.to_iso8601(last), "offset" => 0, "mode" => "live"}
      st = Imports.resume(cursor, params, init)
      backfill(inst, {from, to}, st, %{}, System.monotonic_time(:millisecond))
    end
  end

  def sync(inst, %{cursor: cursor}, _opts) do
    cursor = cursor || %{}
    now = System.system_time(:millisecond)
    since = (cursor["live"]["at"] || now) - (inst.config["overlap_s"] || 600) * 1000

    params = %{
      "period" => "range",
      "date" => "#{Date.add(date(since), -1)},today",
      "minTimestamp" => div(since, 1000)
    }

    case pages(inst, params, 0, size(inst), {:live, nil, fn _ -> :ok end}, %{}) do
      {:ok, stats} ->
        {:ok, stats,
         %{
           "live" => %{"at" => now},
           "mode" => "live",
           "degraded" => nil,
           "polled_at" => System.system_time(:millisecond)
         }}

      :visits_log_off ->
        live_aggregates(inst, cursor, now)

      {:rate_limited, s} ->
        {:more, %{"rate_limited" => 1}, %{}, max(s, 15)}

      other ->
        error(other)
    end
  end

  defp size(inst), do: inst.config["page_size"] || 500

  defp backfill(inst, {from, to} = window, st, stats, t0) do
    day = Date.from_iso8601!(st["day"])

    cond do
      Date.before?(day, Date.add(date(from), -1)) ->
        {:ok, stats, %{"backfill" => Map.put(st, "done", true)}}

      System.monotonic_time(:millisecond) - t0 > @slice_ms ->
        {:more, stats, %{"backfill" => st}, 1}

      true ->
        case backfill_day(inst, window, st, day) do
          {:ok, s} ->
            st = %{st | "day" => day |> Date.add(-1) |> Date.to_iso8601(), "offset" => 0}
            Integrations.merge_cursor(inst.id, %{"backfill" => st})
            backfill(inst, {from, to}, st, stats |> add(s) |> add(%{"days" => 1}), t0)

          :visits_log_off ->
            backfill(inst, window, %{st | "mode" => "aggregates"}, stats, t0)

          {:rate_limited, s} ->
            {:more, add(stats, %{"rate_limited" => 1}), %{"backfill" => st}, max(s, 15)}

          other ->
            error(other)
        end
    end
  end

  # the extra day on each side is for the raw events of other time zones only
  defp backfill_day(inst, {from, to}, %{"mode" => "aggregates"}, day) do
    if Date.before?(day, date(from)) or Date.after?(day, date(to - 1)) do
      {:ok, %{}}
    else
      with :visits_log_off <- aggregates(inst, day, %{}), do: @refused
    end
  end

  defp backfill_day(inst, window, st, day) do
    save = fn offset ->
      Integrations.merge_cursor(inst.id, %{"backfill" => %{st | "offset" => offset}})
    end

    params = %{"period" => "day", "date" => Date.to_iso8601(day)}
    pages(inst, params, st["offset"], size(inst), {:backfill, window, save}, %{})
  end

  # pages of visits, newest first: a visit that arrives meanwhile shifts rows onto the next page, never off it
  defp pages(inst, params, offset, size, {mode, window, save} = how, stats) do
    q = Map.merge(params, %{"filter_limit" => size, "filter_offset" => offset})

    case api(inst, "Live.getLastVisitsDetails", q) do
      {:ok, visits} when is_list(visits) ->
        with {:ok, s} <- write(inst, visits, window, mode) do
          stats = stats |> add(s) |> add(%{"visits" => length(visits)})
          save.(offset + size)
          next_page(visits, inst, params, offset + size, size, how, stats)
        end

      {:ok, _} ->
        {:error, "Matomo answered the visits log with something that is not a list of visits"}

      failed ->
        if slow?(failed) and size > @min_page,
          do: pages(inst, params, offset, max(div(size, 2), @min_page), how, stats),
          else: failed
    end
  end

  defp next_page(visits, _, _, _, size, _, stats) when length(visits) < size, do: {:ok, stats}

  defp next_page(_, inst, params, at, size, how, stats),
    do: pages(inst, params, at, size, how, stats)

  # PHP ran out of time or memory building the page
  defp slow?({:status, s, _}), do: s in 500..599
  defp slow?({:error, m}) when is_binary(m), do: m =~ "timeout"
  defp slow?(_), do: false

  defp write(inst, visits, window, mode) do
    events =
      visits
      |> Enum.filter(&is_map/1)
      |> Enum.flat_map(&convert(&1, inst.id, inst.config))
      |> Enum.filter(fn {_, ev} -> inside?(ev["ts"], window) end)

    with {:ok, fresh} <- Imports.unseen(inst, events, mode),
         {:ok, stats} <- Imports.write(inst, fresh, mode),
         do: {:ok, Map.put(stats, "seen", length(events))}
  end

  defp inside?(_ts, nil), do: true

  defp inside?(ts, {from, to}) do
    {:ok, dt, _} = DateTime.from_iso8601(ts)
    ms = DateTime.to_unix(dt, :millisecond)
    ms >= from and ms < to
  end

  # --- mapping ------------------------------------------------------------------------------------------------------

  @money ~w($purchase $goal $cart_updated)

  @doc false
  # `{source_id, ket_event}` of one visit of `Live.getLastVisitsDetails`
  def convert(visit, int_id, config) do
    id = to_string(visit["idVisit"])
    actions = for %{} = a <- list(visit["actionDetails"]), t = unix(a["timestamp"]), do: {t, a}
    start = unix(visit["firstActionTimestamp"]) || first_time(actions)

    if id == "" or start == nil do
      []
    else
      base =
        %{
          "session_id" => Imports.session_id(int_id, id, start * 1000),
          "anonymous_id" => "matomo:" <> (str(visit["visitorId"]) || id)
        }
        |> put("app_user_id", str(visit["userId"]))

      shared = visit_props(visit)
      {events, _} = Enum.map_reduce(Enum.with_index(actions), %{}, &action(&1, &2, id, config))

      profile(visit, id, base, start, config) ++
        for({sid, name, t, props, i} <- events, name) do
          props = event_props(visit, shared, name, props, i)
          {sid, Map.merge(base, %{"event" => name, "ts" => iso(t), "properties" => props})}
        end
    end
  end

  defp event_props(visit, shared, name, props, i) do
    entry = if i == 0, do: entry_props(visit), else: %{}
    money = if name in @money, do: %{"currency" => str(visit["siteCurrency"])}, else: %{}

    [entry, money, props]
    |> Enum.reduce(shared, &Map.merge(&2, &1))
    |> Map.reject(fn {_, v} -> v in [nil, ""] end)
  end

  defp first_time([]), do: nil
  defp first_time(actions), do: actions |> Enum.map(&elem(&1, 0)) |> Enum.min()

  # the same content at the same second counts up, so two equal clicks stay two events
  defp action({{t, a}, i}, seen, visit_id, config) do
    key = {t, identity(a)}
    n = Map.get(seen, key, 0)
    {name, props} = mapped(a, config)
    sid = "#{visit_id}:#{t}:#{a["type"]}:#{elem(key, 1)}:#{n}"
    {{sid, name, t, Map.merge(dimensions(a, config), props), i}, Map.put(seen, key, n + 1)}
  end

  @identity ~w(type url pageTitle eventCategory eventAction eventName eventValue goalId orderId revenue
    siteSearchKeyword contentName contentPiece contentInteraction)
  defp identity(a) do
    :crypto.hash(:sha256, Enum.map_join(@identity, <<0>>, &inspect(a[&1])))
    |> binary_part(0, 8)
    |> Base.encode16(case: :lower)
  end

  # an identified visitor, or an anonymous one with mapped dimensions
  defp profile(visit, id, base, start, config) do
    set = dimensions(visit, config)
    hash = :crypto.hash(:sha256, :erlang.term_to_binary(Enum.sort(set))) |> binary_part(0, 6)
    tag = Base.encode16(hash, case: :lower)
    ev = Map.merge(base, %{"ts" => iso(start), "set" => set, "properties" => %{}})

    cond do
      user = base["app_user_id"] ->
        [{"identify:#{id}:#{user}:#{tag}", Map.put(ev, "event", "$identify")}]

      set != %{} ->
        [{"set:#{id}:#{tag}", Map.put(ev, "event", "$set")}]

      true ->
        []
    end
  end

  defp dimensions(m, config) do
    for {n, prop} <- config["custom_dimensions"] || %{},
        v = str(m["dimension" <> n]),
        into: %{},
        do: {prop, v}
  end

  defp mapped(%{"type" => "action"} = a, _),
    do: {"$pageview", Map.merge(page(a["url"]), %{"$title" => str(a["pageTitle"])})}

  defp mapped(%{"type" => "event"} = a, config) do
    parts = %{
      "category" => to_text(a["eventCategory"]),
      "action" => to_text(a["eventAction"]),
      "name" => to_text(a["eventName"])
    }

    name =
      Regex.replace(
        ~r/\{(category|action|name)\}/,
        config["event_name"] || "{category}/{action}",
        fn
          _, k -> parts[k]
        end
      )

    {String.slice(name, 0, 200),
     a["url"] |> page() |> Map.merge(parts) |> Map.put("value", number(a["eventValue"]))}
  end

  defp mapped(%{"type" => "goal"} = a, _),
    do:
      {"$goal",
       Map.merge(page(a["url"]), %{
         "goal" => str(a["goalName"]) || to_text(a["goalId"]),
         "goal_id" => to_text(a["goalId"]),
         "revenue" => number(a["revenue"])
       })}

  defp mapped(%{"type" => "ecommerceOrder"} = a, _),
    do:
      {"$purchase",
       %{
         "revenue" => number(a["revenue"]),
         "subtotal" => number(a["revenueSubTotal"]),
         "tax" => number(a["revenueTax"]),
         "shipping" => number(a["revenueShipping"]),
         "discount" => number(a["revenueDiscount"]),
         "order_id" => to_text(a["orderId"]),
         "items" => number(a["items"]),
         "products" => products(a)
       }}

  defp mapped(%{"type" => "ecommerceAbandonedCart"} = a, _),
    do:
      {"$cart_updated",
       %{
         "cart_value" => number(a["revenue"]),
         "items" => number(a["items"]),
         "products" => products(a)
       }}

  defp mapped(%{"type" => t} = a, _) when t in ["download", "outlink"],
    do: {"$" <> t, %{"$url" => str(a["url"])}}

  defp mapped(%{"type" => "search"} = a, _),
    do:
      {"$search",
       Map.merge(page(a["url"]), %{
         "query" => to_text(a["siteSearchKeyword"]),
         "category" => str(a["siteSearchCategory"]),
         "results" => number(a["siteSearchCount"])
       })}

  defp mapped(%{"type" => "content"} = a, _),
    do:
      {"content",
       Map.merge(page(a["url"]), %{
         "name" => str(a["contentName"]),
         "piece" => str(a["contentPiece"]),
         "target" => str(a["contentTarget"]),
         "interaction" => str(a["contentInteraction"])
       })}

  # plugins add types (media, forms, heatmaps); they have no Ket event
  defp mapped(_, _), do: {nil, %{}}

  defp products(a) do
    items =
      for %{} = i <- list(a["itemDetails"]) do
        %{
          "sku" => to_text(i["itemSKU"]),
          "name" => str(i["itemName"]),
          "category" => str(i["itemCategory"]),
          "price" => number(i["price"]),
          "quantity" => number(i["quantity"])
        }
        |> Map.reject(fn {_, v} -> v in [nil, ""] end)
      end

    if items != [], do: items
  end

  defp page(url) when is_binary(url) and url != "" do
    uri = URI.parse(url)
    %{"$current_url" => url, "$host" => uri.host, "$pathname" => uri.path || "/"}
  end

  defp page(_), do: %{}

  defp visit_props(v) do
    %{
      "$browser" => browser(str(v["browserName"])),
      "$browser_version" => str(v["browserVersion"]),
      "$os" => os(str(v["operatingSystemName"])),
      "$os_version" => str(v["operatingSystemVersion"]),
      "$device_type" => device(str(v["deviceType"])),
      "$device_manufacturer" => str(v["deviceBrand"]),
      "$device_model" => str(v["deviceModel"]),
      "$locale" => str(v["languageCode"]),
      "$geo_country" => country(v["countryCode"]),
      "$geo_region" => known(v["region"]),
      "$geo_city" => known(v["city"])
    }
    |> Map.merge(Imports.screen(v["resolution"]))
  end

  # where the visit came from belongs to its first action, as a browser's referrer does
  defp entry_props(v) do
    campaign? = v["referrerType"] == "campaign"

    %{
      "$referrer" => str(v["referrerUrl"]),
      "utm_source" => str(v["campaignSource"]),
      "utm_medium" => str(v["campaignMedium"]),
      "utm_campaign" => str(v["campaignName"]) || if(campaign?, do: str(v["referrerName"])),
      "utm_content" => str(v["campaignContent"]),
      "utm_term" => str(v["campaignKeyword"]) || if(campaign?, do: str(v["referrerKeyword"]))
    }
  end

  defp browser(nil), do: nil

  defp browser(b) do
    cond do
      b =~ "Edge" -> "Edge"
      b =~ "Samsung" -> "Samsung Internet"
      b =~ "Opera" -> "Opera"
      b =~ "Firefox" -> "Firefox"
      b =~ "Chrome" -> "Chrome"
      b =~ "Safari" -> "Safari"
      true -> b
    end
  end

  defp os("Mac"), do: "macOS"
  defp os("GNU/Linux"), do: "Linux"
  defp os(o), do: o

  defp device(nil), do: nil
  defp device(d) when d in ["Smartphone", "Phablet", "Feature phone"], do: "mobile"
  defp device(d), do: String.downcase(d)

  defp country(<<_::binary-2>> = c) when c not in ["xx", "XX"], do: String.upcase(c)
  defp country(_), do: nil
  defp known(v) when v in ["Unknown", "xx"], do: nil
  defp known(v), do: str(v)

  # --- the Reporting API (Visits Log off) ---------------------------------------------------------------------------

  defp live_aggregates(inst, cursor, now) do
    st = cursor["aggregates"] || %{}
    every = (inst.config["aggregate_interval_s"] || 900) * 1000

    state = %{
      "mode" => "aggregates",
      "degraded" =>
        "Matomo's Visits Log is turned off for this site, so only totals import (no users, funnels or paths); " <>
          "turn it on in Matomo's website or general settings",
      "polled_at" => now
    }

    if is_integer(st["at"]) and now - st["at"] < every - 5_000 do
      {:ok, %{"read" => 0}, state}
    else
      with {:ok, tz} <- timezone(inst),
           {:ok, stats} <- aggregate_days(inst, days(inst, cursor, tz, now), tz) do
        {:ok, stats, Map.put(state, "aggregates", %{"at" => now})}
      else
        {:rate_limited, s} -> {:more, %{"rate_limited" => 1}, state, max(s, 15)}
        :visits_log_off -> @refused
        other -> error(other)
      end
    end
  end

  # today, yesterday while its last numbers settle, and on the first poll what the raw import did not reach
  defp days(inst, cursor, tz, now) do
    st = cursor["aggregates"] || %{}
    local = local(tz, div(now, 1000))
    today = NaiveDateTime.to_date(local)

    first =
      cond do
        is_integer(st["at"]) -> date(st["at"] - 3 * @hour * 1000)
        at = cursor["live"]["at"] -> date(at)
        true -> Date.add(today, -1)
      end

    oldest = Date.add(today, -(inst.config["catch_up_days"] || 31))
    Date.range(Enum.max([Enum.min([first, today], Date), oldest], Date), today)
  end

  defp aggregate_days(inst, days, tz) do
    Enum.reduce_while(days, {:ok, %{}}, fn day, {:ok, stats} ->
      case aggregates(inst, day, %{tz: tz}) do
        {:ok, s} -> {:cont, {:ok, add(stats, s)}}
        other -> {:halt, other}
      end
    end)
  end

  @visit %{
    "visits" => "nb_visits",
    "visitors" => "nb_uniq_visitors",
    "pageviews" => "nb_actions",
    "bounces" => "bounce_count",
    "duration_s" => "sum_visit_length"
  }
  # `{method, dimension, metrics, dims of a row}`; every one is one request per day
  @reports [
    {"Actions.getPageUrls", "page",
     %{"visits" => "nb_visits", "visitors" => "nb_uniq_visitors", "pageviews" => "nb_hits"}},
    {"Actions.getEntryPageUrls", "entry_page",
     %{
       "visits" => "entry_nb_visits",
       "visitors" => "entry_nb_uniq_visitors",
       "bounces" => "entry_bounce_count",
       "duration_s" => "entry_sum_visit_length"
     }},
    {"Actions.getExitPageUrls", "exit_page",
     %{"visits" => "exit_nb_visits", "visitors" => "exit_nb_uniq_visitors"}},
    {"Referrers.getReferrerType", "channel", @visit},
    {"Referrers.getWebsites", "source", @visit},
    {"Referrers.getSearchEngines", "source", @visit},
    {"Referrers.getSocials", "source", @visit},
    {"Referrers.getCampaigns", "utm_campaign", @visit},
    {"DevicesDetection.getType", "device", @visit},
    {"DevicesDetection.getBrowsers", "browser", @visit},
    {"DevicesDetection.getOsFamilies", "os", @visit},
    {"UserCountry.getCountry", "country", @visit},
    {"UserCountry.getRegion", "region", @visit},
    {"UserCountry.getCity", "city", @visit},
    {"Events.getAction", "goal", %{"visitors" => "nb_uniq_visitors", "events" => "nb_events"}}
  ]

  # one day of the site: hourly totals, the day's totals and its breakdowns
  defp aggregates(inst, day, opts) do
    q = %{"period" => "day", "date" => Date.to_iso8601(day)}

    with {:ok, tz} <- if(opts[:tz], do: {:ok, opts.tz}, else: timezone(inst)),
         {:ok, hours} <- api(inst, "VisitTime.getVisitInformationPerServerTime", q),
         {:ok, total} <- api(inst, "VisitsSummary.get", q),
         {:ok, reports, skipped} <- reports(inst, day, q),
         {:ok, goals} <- goals(inst, day, q),
         rows = hours(hours, day, tz) ++ day_rows([total], day, @visit, fn _ -> %{} end),
         {:ok, n} <- Aggregates.write(inst, rows ++ reports ++ goals) do
      {:ok, %{"read" => n, "written" => n, "skipped_reports" => skipped}}
    end
  end

  defp hours(list, day, tz) do
    for %{} = r <- list(list), {h, _} when h in 0..23 <- [Integer.parse(to_text(r["label"]))] do
      at = day |> NaiveDateTime.new!(Time.new!(h, 0, 0)) |> utc(tz)

      for {metric, field} <- @visit, v = number(r[field]), v > 0 do
        %{metric: metric, at: at, seconds: @hour, dims: %{}, value: v}
      end
    end
    |> List.flatten()
  end

  defp day_rows(rows, day, metrics, dims) do
    at = DateTime.new!(day, ~T[00:00:00])

    for %{} = r <- list(rows), {metric, field} <- metrics, v = number(r[field]), v > 0 do
      %{metric: metric <> "_day", at: at, seconds: @day, dims: dims.(r), value: v}
    end
  end

  # a report of a plugin that is off is left out; a rate limit ends the poll
  defp reports(inst, day, q) do
    limit = %{
      "filter_limit" => inst.config["report_rows"] || 500,
      "flat" => 1,
      "language" => "en"
    }

    Enum.reduce_while(@reports, {:ok, [], 0}, fn {method, dim, metrics}, {:ok, acc, skipped} ->
      case api(inst, method, Map.merge(q, limit)) do
        {:ok, rows} ->
          {:cont, {:ok, day_rows(rows, day, metrics, &dims(dim, &1)) ++ acc, skipped}}

        {:rate_limited, _} = limited ->
          {:halt, limited}

        _ ->
          {:cont, {:ok, acc, skipped + 1}}
      end
    end)
  end

  @channels %{
    "Direct Entry" => "Direct",
    "Search Engines" => "Organic Search",
    "Websites" => "Referral",
    "Social Networks" => "Organic Social",
    "Campaigns" => "Campaign"
  }
  defp dims("channel", r), do: %{"channel" => @channels[r["label"]] || to_text(r["label"])}
  defp dims("country", r), do: %{"country" => country(r["code"]) || ""}

  defp dims("region", r),
    do: %{
      "region" => known(r["region_name"]) || known(r["label"]) || "",
      "within" => country(r["country"]) || ""
    }

  defp dims("city", r),
    do: %{
      "city" => known(r["city_name"]) || known(r["label"]) || "",
      "within" => country(r["country"]) || ""
    }

  defp dims("device", r), do: %{"device" => device(known(r["label"])) || ""}
  defp dims("browser", r), do: %{"browser" => browser(known(r["label"])) || ""}
  defp dims("os", r), do: %{"os" => os(known(r["label"])) || ""}

  defp dims(dim, r) when dim in ["page", "entry_page", "exit_page"] do
    # Matomo names a folder's own page `/folder/index`; the row's `url` has the real path
    path = is_binary(r["url"]) && URI.parse(r["url"]).path
    label = "/" <> (r["label"] |> to_text() |> String.trim() |> String.trim_leading("/"))
    %{dim => path || Regex.replace(~r{/index\z}, label, "/")}
  end

  defp dims(dim, r), do: %{dim => to_text(r["label"])}

  defp goals(inst, day, q) do
    case api(inst, "Goals.getGoals", %{}) do
      {:ok, goals} ->
        goals |> goal_list() |> Enum.reduce_while({:ok, []}, &goal(inst, day, q, &1, &2))

      {:rate_limited, _} = limited ->
        limited

      _ ->
        {:ok, []}
    end
  end

  defp goal(inst, day, q, g, {:ok, acc}) do
    case api(inst, "Goals.get", Map.put(q, "idGoal", g["idgoal"])) do
      {:ok, r} ->
        metrics = %{"visitors" => "nb_visits_converted", "events" => "nb_conversions"}
        rows = day_rows([r], day, metrics, fn _ -> %{"goal" => to_text(g["name"])} end)
        {:cont, {:ok, rows ++ acc}}

      {:rate_limited, _} = limited ->
        {:halt, limited}

      _ ->
        {:cont, {:ok, acc}}
    end
  end

  # a list, or a map by goal id
  defp goal_list(goals) when is_map(goals), do: goals |> Map.values() |> goal_list()
  defp goal_list(goals), do: Enum.filter(list(goals), &(is_map(&1) and &1["idgoal"] != nil))

  # --- time zones ---------------------------------------------------------------------------------------------------

  # an IANA name, or Matomo's `UTC+2` / `UTC-3.5` as seconds
  defp timezone(inst) do
    with {:ok, site} <- site(inst) do
      tz = str(site["timezone"]) || "UTC"

      case Regex.run(~r/\AUTC([+-]\d+(?:\.\d+)?)\z/, tz) do
        [_, n] -> {:ok, n |> Float.parse() |> elem(0) |> Kernel.*(@hour) |> trunc()}
        _ -> {:ok, if(match?({:ok, _}, DateTime.now(tz)), do: tz, else: 0)}
      end
    end
  end

  defp utc(naive, offset) when is_integer(offset),
    do: naive |> NaiveDateTime.add(-offset) |> DateTime.from_naive!("Etc/UTC")

  defp utc(naive, tz) do
    case DateTime.from_naive(naive, tz) do
      {:ok, dt} -> dt
      {:ambiguous, first, _} -> first
      {:gap, _, later} -> later
    end
    |> DateTime.shift_zone!("Etc/UTC")
  end

  defp local(offset, s) when is_integer(offset),
    do: (s + offset) |> DateTime.from_unix!() |> DateTime.to_naive()

  defp local(tz, s),
    do: s |> DateTime.from_unix!() |> DateTime.shift_zone!(tz) |> DateTime.to_naive()

  # --- requests -----------------------------------------------------------------------------------------------------

  # `{:ok, json}`, `:visits_log_off`, or what `Client.request/1` answers; Matomo reports errors with status 200
  defp api(inst, method, params) do
    body =
      Map.merge(params, %{
        "module" => "API",
        "method" => method,
        "idSite" => inst.config["site_id"],
        "format" => "JSON",
        "token_auth" => inst.credentials["token_auth"]
      })

    %{
      name: @name,
      mod: __MODULE__,
      config: inst.config,
      credentials: inst.credentials,
      pause_ms: @pause_ms,
      method: "POST",
      url: index(inst),
      headers: [{"content-type", "application/x-www-form-urlencoded"}],
      # the token is in the body, so it is in no access log
      body: URI.encode_query(body)
    }
    |> Client.request()
    |> case do
      {:ok, %{"result" => "error"} = r} -> refused(to_text(r["message"]))
      {:status, _, m} = other -> if off?(m), do: :visits_log_off, else: other
      other -> other
    end
  end

  defp refused(message) do
    if off?(message),
      do: :visits_log_off,
      else: {:error, "Matomo refused: " <> String.slice(message, 0, 200)}
  end

  defp off?(message), do: message =~ ~r/visits? log is deactivated/i

  defp index(inst) do
    url = String.trim_trailing(inst.config["url"] || "", "/")
    if String.ends_with?(url, ".php"), do: url, else: url <> "/index.php"
  end

  defp error(e), do: Client.error(e, @name, "auth token")

  # --- helpers ------------------------------------------------------------------------------------------------------

  defp add(a, b), do: Map.merge(a, b, fn _k, x, y -> x + y end)
  defp put(map, _k, nil), do: map
  defp put(map, k, v), do: Map.put(map, k, v)
  defp list(l) when is_list(l), do: l
  defp list(_), do: []
  defp str(s) when is_binary(s) and s != "", do: s
  defp str(_), do: nil
  defp to_text(nil), do: ""
  defp to_text(s) when is_binary(s), do: s
  defp to_text(n) when is_number(n), do: to_string(n)
  defp to_text(_), do: ""

  defp number(n) when is_number(n), do: n

  defp number(s) when is_binary(s) do
    case Float.parse(s) do
      {f, ""} -> if f == trunc(f) and abs(f) < 1.0e15, do: trunc(f), else: f
      _ -> nil
    end
  end

  defp number(_), do: nil

  defp unix(v) do
    case number(v) do
      n when is_number(n) and n > 0 -> trunc(n)
      _ -> nil
    end
  end

  defp date(ms), do: ms |> DateTime.from_unix!(:millisecond) |> DateTime.to_date()
  defp iso(s), do: s |> DateTime.from_unix!() |> DateTime.to_iso8601()
end
