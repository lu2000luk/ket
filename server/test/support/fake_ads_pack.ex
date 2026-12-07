defmodule Ket.Test.FakeAdsPack do
  @moduledoc """
  The routes of `Ket.Test.FakeAds` for the script source pack (22 §9.7, #543): TikTok Business, Microsoft
  Advertising Reporting v13, Reddit Ads v3, Snapchat Marketing v1, Pinterest v5 and X Ads v12, hand-built from the
  vendors' documented examples. `Ket.Test.FakeAds.call/2` tries these first.

  Rows: `FakeAds.put(fake, :pack, %{"tiktok_ads" => [row], ...})` with canonical rows `%{date, account, campaign_id,
  campaign_name, spend, impressions, clicks, conversions, value, currency}` (spend and value in major units); each
  platform renders them in its own shape (strings, micros, per-day arrays, a zipped CSV).

    * TikTok: `Access-Token: tt-token`; pages of 2; `fail(:tiktok_rate)` answers code 40100 once.
    * Microsoft: refresh token rotation (`ms-refresh` → `ms-refresh+`...), Submit → Poll (Pending once, then
      Success with a download URL) → the CSV in a zip.
    * Reddit: Basic `rd-client:rd-secret`, a User-Agent required, campaigns in two pages, the first report call 429.
    * Snapchat: refresh with client id and secret in the form, campaigns and per-campaign stats.
    * Pinterest: Basic `pin-client:pin-secret`; every refresh rotates the token (`pin-refresh-1` → `-2` ...) and
      the old one stops working; campaigns one per page (`bookmark`).
    * X: every request must carry a valid OAuth 1.0a HMAC-SHA1 signature (consumer `x-ck`/`x-cs`, token
      `x-at`/`x-ats`); the count of verified signatures is in state `:x_signed`.

  Windows are checked against each platform's limit (TikTok 30 days, Snapchat 31, Pinterest 90, X 7).
  """
  use Boundary, check: [in: false, out: false]
  import Plug.Conn

  @doc "Handles a pack route, or `:pass`."
  def route(conn, path, body, st, agent) do
    pack(conn, path, body, Map.get(st, :pack, %{}), st, agent)
  end

  # TikTok ----------------------------------------------------------------------------------------------------------

  defp pack(conn, ["open_api", _v, "report", "integrated", "get"], _body, rows, st, a) do
    q = conn.query_params

    cond do
      header(conn, "access-token") != "tt-token" ->
        json(conn, 200, %{"code" => 40_105, "message" => "Access token is incorrect or revoked"})

      MapSet.member?(st.fails, :tiktok_rate) and once(a, :tiktok_rate) ->
        json(conn, 200, %{"code" => 40_100, "message" => "Too many requests"})

      not tiktok_valid?(q) ->
        json(conn, 200, %{"code" => 40_002, "message" => "Invalid parameters"})

      true ->
        list =
          rows
          |> pick("tiktok_ads", q["advertiser_id"], q["start_date"], q["end_date"])
          |> Enum.map(fn r ->
            %{
              "dimensions" => %{
                "campaign_id" => r.campaign_id,
                "stat_time_day" => r.date <> " 00:00:00"
              },
              "metrics" => %{
                "campaign_name" => r.campaign_name,
                "currency" => r.currency,
                "spend" => :erlang.float_to_binary(r.spend / 1, decimals: 2),
                "impressions" => to_string(r.impressions),
                "clicks" => to_string(r.clicks),
                "conversion" => to_string(r.conversions),
                "total_complete_payment_rate" => :erlang.float_to_binary(r.value / 1, decimals: 2)
              }
            }
          end)

        page = String.to_integer(q["page"] || "1")
        total = max(1, ceil(length(list) / 2))

        json(conn, 200, %{
          "code" => 0,
          "message" => "OK",
          "data" => %{
            "list" => Enum.slice(list, (page - 1) * 2, 2),
            "page_info" => %{
              "page" => page,
              "page_size" => 2,
              "total_number" => length(list),
              "total_page" => total
            }
          }
        })
    end
  end

  # Microsoft -------------------------------------------------------------------------------------------------------

  defp pack(conn, ["common", "oauth2", "v2.0", "token"], body, _rows, st, a) do
    f = URI.decode_query(body)
    current = Map.get(st, :ms_refresh, "ms-refresh")

    if f["grant_type"] == "refresh_token" and f["refresh_token"] == current and
         f["client_id"] == "ms-client" and f["client_secret"] == "ms-secret" and
         String.contains?(f["scope"] || "", "msads.manage") do
      Agent.update(a, &Map.put(&1, :ms_refresh, current <> "+"))

      json(conn, 200, %{
        "token_type" => "Bearer",
        "access_token" => "ms-access",
        "refresh_token" => current <> "+",
        "expires_in" => 3600
      })
    else
      json(conn, 400, %{"error" => "invalid_grant"})
    end
  end

  defp pack(conn, ["Reporting", "v13", "GenerateReport", "Submit"], body, _rows, _st, a) do
    req = Jason.decode!(body)["ReportRequest"] || %{}

    cond do
      not ms_auth?(conn) ->
        json(conn, 401, %{
          "Errors" => [%{"Code" => 105, "Message" => "AuthenticationTokenExpired"}]
        })

      req["Type"] != "CampaignPerformanceReportRequest" or req["Aggregation"] != "Daily" or
          req["Format"] != "Csv" ->
        json(conn, 400, %{"Errors" => [%{"Code" => 2001, "Message" => "InvalidReportRequest"}]})

      true ->
        t = req["Time"]
        range = {ymd(t["CustomDateRangeStart"]), ymd(t["CustomDateRangeEnd"])}
        accounts = Enum.map(get_in(req, ["Scope", "AccountIds"]) || [], &to_string/1)
        Agent.update(a, &Map.put(&1, :ms_report, %{range: range, accounts: accounts, polls: 0}))
        json(conn, 200, %{"ReportRequestId" => "rr-1"})
    end
  end

  defp pack(conn, ["Reporting", "v13", "GenerateReport", "Poll"], body, _rows, st, a) do
    report = st[:ms_report]

    cond do
      not ms_auth?(conn) ->
        json(conn, 401, %{"Errors" => [%{"Code" => 105}]})

      Jason.decode!(body)["ReportRequestId"] != "rr-1" or report == nil ->
        json(conn, 400, %{"Errors" => [%{"Code" => 2004, "Message" => "InvalidReportId"}]})

      report.polls == 0 ->
        Agent.update(a, &put_in(&1, [:ms_report, :polls], 1))
        json(conn, 200, %{"ReportRequestStatus" => %{"Status" => "Pending"}})

      true ->
        url = "#{conn.scheme}://#{conn.host}:#{conn.port}/download/rr-1.zip"

        json(conn, 200, %{
          "ReportRequestStatus" => %{"Status" => "Success", "ReportDownloadUrl" => url}
        })
    end
  end

  defp pack(conn, ["download", "rr-1.zip"], _body, rows, st, _a) do
    %{range: {from, to}, accounts: accounts} = st.ms_report

    lines =
      for acct <- accounts, r <- pick(rows, "microsoft_ads", acct, from, to) do
        [
          r.date,
          acct,
          r.campaign_id,
          r.campaign_name,
          r.currency,
          :erlang.float_to_binary(r.spend / 1, decimals: 2),
          r.impressions,
          r.clicks,
          r.conversions,
          :erlang.float_to_binary(r.value / 1, decimals: 2)
        ]
      end

    head = ~w(TimePeriod AccountId CampaignId CampaignName CurrencyCode Spend Impressions Clicks
      Conversions Revenue)

    csv = Enum.map_join([head | lines], "\r\n", &Enum.map_join(&1, ",", fn v -> csv(v) end))
    {:ok, {_, zip}} = :zip.create(~c"report.zip", [{~c"report.csv", csv}], [:memory])

    conn |> put_resp_content_type("application/zip") |> send_resp(200, zip)
  end

  # Reddit ----------------------------------------------------------------------------------------------------------

  defp pack(conn, ["api", "v1", "access_token"], body, _rows, _st, _a) do
    f = URI.decode_query(body)

    if header(conn, "authorization") == "Basic " <> Base.encode64("rd-client:rd-secret") and
         header(conn, "user-agent") not in [nil, ""] and f["grant_type"] == "refresh_token" and
         f["refresh_token"] == "rd-refresh" do
      json(conn, 200, %{
        "access_token" => "rd-access",
        "token_type" => "bearer",
        "expires_in" => 86_400,
        "scope" => "adsread"
      })
    else
      json(conn, 401, %{"message" => "Unauthorized", "error" => 401})
    end
  end

  defp pack(conn, ["api", "v3", "ad_accounts" | rest], body, rows, st, a) do
    if header(conn, "authorization") == "Bearer rd-access",
      do: reddit(conn, rest, body, rows, st, a),
      else: json(conn, 401, %{"error" => %{"code" => "UNAUTHORIZED"}})
  end

  # Snapchat --------------------------------------------------------------------------------------------------------

  defp pack(conn, ["login", "oauth2", "access_token"], body, _rows, _st, _a) do
    f = URI.decode_query(body)

    if f["grant_type"] == "refresh_token" and f["refresh_token"] == "sc-refresh" and
         f["client_id"] == "sc-client" and f["client_secret"] == "sc-secret" do
      json(conn, 200, %{
        "access_token" => "sc-access",
        "refresh_token" => "sc-refresh",
        "token_type" => "Bearer",
        "expires_in" => 1800
      })
    else
      json(conn, 400, %{"error" => "invalid_grant"})
    end
  end

  defp pack(conn, ["v1" | rest], _body, rows, _st, _a) do
    if header(conn, "authorization") == "Bearer sc-access",
      do: snapchat(conn, rest, rows),
      else: json(conn, 401, %{"request_status" => "ERROR", "debug_message" => "Unauthorized"})
  end

  # Pinterest -------------------------------------------------------------------------------------------------------

  defp pack(conn, ["v5", "oauth", "token"], body, _rows, st, a) do
    f = URI.decode_query(body)
    n = Map.get(st, :pin_refresh, 1)

    if header(conn, "authorization") == "Basic " <> Base.encode64("pin-client:pin-secret") and
         f["grant_type"] == "refresh_token" and f["refresh_token"] == "pin-refresh-#{n}" do
      Agent.update(a, &Map.put(&1, :pin_refresh, n + 1))

      json(conn, 200, %{
        "access_token" => "pin-access",
        "refresh_token" => "pin-refresh-#{n + 1}",
        "response_type" => "refresh_token",
        "token_type" => "bearer",
        "expires_in" => 2_592_000,
        "scope" => "ads:read,user_accounts:read"
      })
    else
      json(conn, 401, %{"code" => 2, "message" => "Authentication failed."})
    end
  end

  defp pack(conn, ["v5", "ad_accounts" | rest], _body, rows, _st, _a) do
    if header(conn, "authorization") == "Bearer pin-access",
      do: pinterest(conn, rest, rows),
      else: json(conn, 401, %{"code" => 2, "message" => "Authentication failed."})
  end

  # X ---------------------------------------------------------------------------------------------------------------

  defp pack(conn, ["12" | rest], _body, rows, _st, a) do
    if oauth1_valid?(conn) do
      Agent.update(a, &Map.update(&1, :x_signed, 1, fn n -> n + 1 end))
      x(conn, rest, rows)
    else
      json(conn, 401, %{
        "errors" => [%{"code" => "UNAUTHORIZED_ACCESS", "message" => "bad signature"}]
      })
    end
  end

  defp pack(_conn, _path, _body, _rows, _st, _a), do: :pass

  # --- Reddit ---

  defp reddit(conn, [id], _body, _rows, _st, _a),
    do: json(conn, 200, %{"data" => %{"id" => id, "currency" => "USD"}})

  defp reddit(conn, [id, "campaigns"], _body, rows, _st, _a) do
    cs = campaigns(rows, "reddit_ads", id)
    {first, rest} = Enum.split(cs, 1)

    {page, next} =
      if conn.query_params["page.token"] == "2",
        do: {rest, nil},
        else:
          {first, "#{conn.scheme}://#{conn.host}:#{conn.port}#{conn.request_path}?page.token=2"}

    json(conn, 200, %{
      "data" => Enum.map(page, fn {cid, name} -> %{"id" => cid, "name" => name} end),
      "pagination" => %{"next_url" => next}
    })
  end

  defp reddit(conn, [id, "reports"], body, rows, st, a) do
    d = Jason.decode!(body)["data"] || %{}

    cond do
      MapSet.member?(st.fails, :reddit_429) and once(a, :reddit_429) ->
        json(conn, 429, %{"error" => %{"code" => "RATE_LIMITED"}})

      d["breakdowns"] != ["DATE", "CAMPAIGN_ID"] or "SPEND" not in (d["fields"] || []) ->
        json(conn, 400, %{"error" => %{"code" => "INVALID_FIELDS"}})

      true ->
        from = String.slice(d["starts_at"], 0, 10)
        to = d["ends_at"] |> String.slice(0, 10) |> Date.from_iso8601!() |> Date.add(-1)

        metrics =
          for r <- pick(rows, "reddit_ads", id, from, Date.to_iso8601(to)),
              do: %{
                "date" => r.date,
                "campaign_id" => r.campaign_id,
                "spend" => micros(r.spend),
                "impressions" => r.impressions,
                "clicks" => r.clicks,
                "conversion_purchase_clicks" => r.conversions,
                "conversion_purchase_total_value" => micros(r.value)
              }

        json(conn, 200, %{"data" => %{"metrics" => metrics}, "pagination" => %{"next_url" => nil}})
    end
  end

  # --- Snapchat ---

  defp snapchat(conn, ["adaccounts", id], _rows) do
    json(conn, 200, %{
      "request_status" => "SUCCESS",
      "adaccounts" => [
        %{
          "sub_request_status" => "SUCCESS",
          "adaccount" => %{"id" => id, "currency" => "USD", "timezone" => "UTC"}
        }
      ]
    })
  end

  defp snapchat(conn, ["adaccounts", id, "campaigns"], rows) do
    json(conn, 200, %{
      "request_status" => "SUCCESS",
      "campaigns" =>
        for(
          {cid, name} <- campaigns(rows, "snapchat_ads", id),
          do: %{"sub_request_status" => "SUCCESS", "campaign" => %{"id" => cid, "name" => name}}
        ),
      "paging" => %{}
    })
  end

  defp snapchat(conn, ["campaigns", cid, "stats"], rows) do
    q = conn.query_params
    from = String.slice(q["start_time"], 0, 10)
    to = q["end_time"] |> String.slice(0, 10) |> Date.from_iso8601!() |> Date.add(-1)

    if q["granularity"] != "DAY" or days(from, Date.to_iso8601(to)) > 31 do
      json(conn, 400, %{"request_status" => "ERROR", "debug_message" => "bad window"})
    else
      series =
        for r <- rows["snapchat_ads"] || [],
            r.campaign_id == cid,
            r.date >= from and r.date <= Date.to_iso8601(to),
            do: %{
              "start_time" => r.date <> "T00:00:00.000Z",
              "end_time" =>
                Date.to_iso8601(Date.add(Date.from_iso8601!(r.date), 1)) <> "T00:00:00.000Z",
              "stats" => %{
                "impressions" => r.impressions,
                "swipes" => r.clicks,
                "spend" => micros(r.spend),
                "conversion_purchases" => r.conversions,
                "conversion_purchases_value" => micros(r.value)
              }
            }

      json(conn, 200, %{
        "request_status" => "SUCCESS",
        "timeseries_stats" => [
          %{
            "sub_request_status" => "SUCCESS",
            "timeseries_stat" => %{
              "id" => cid,
              "type" => "CAMPAIGN",
              "granularity" => "DAY",
              "timeseries" => series
            }
          }
        ]
      })
    end
  end

  defp snapchat(conn, _path, _rows), do: json(conn, 404, %{"request_status" => "ERROR"})

  # --- Pinterest ---

  defp pinterest(conn, [id], _rows), do: json(conn, 200, %{"id" => id, "currency" => "USD"})

  defp pinterest(conn, [id, "campaigns"], rows) do
    cs = campaigns(rows, "pinterest_ads", id)
    i = String.to_integer(conn.query_params["bookmark"] || "0")
    page = Enum.slice(cs, i, 1)

    json(conn, 200, %{
      "items" => Enum.map(page, fn {cid, name} -> %{"id" => cid, "name" => name} end),
      "bookmark" => if(i + 1 < length(cs), do: to_string(i + 1))
    })
  end

  defp pinterest(conn, [id, "campaigns", "analytics"], rows) do
    q = conn.query_params
    ids = String.split(q["campaign_ids"] || "", ",", trim: true)

    if q["granularity"] != "DAY" or ids == [] or days(q["start_date"], q["end_date"]) > 90 or
         not String.contains?(q["columns"] || "", "SPEND_IN_MICRO_DOLLAR") do
      json(conn, 400, %{"code" => 1, "message" => "Invalid parameters."})
    else
      out =
        for r <- pick(rows, "pinterest_ads", id, q["start_date"], q["end_date"]),
            r.campaign_id in ids,
            do: %{
              "CAMPAIGN_ID" => r.campaign_id,
              "DATE" => r.date,
              "SPEND_IN_MICRO_DOLLAR" => micros(r.spend),
              "IMPRESSION_1" => r.impressions,
              "CLICKTHROUGH_1" => r.clicks,
              "TOTAL_CONVERSIONS" => r.conversions,
              "TOTAL_CONVERSIONS_VALUE_IN_MICRO_DOLLAR" => micros(r.value)
            }

      json(conn, 200, out)
    end
  end

  defp pinterest(conn, _path, _rows), do: json(conn, 404, %{"code" => 404})

  # --- X ---

  defp x(conn, ["accounts", id, "campaigns"], rows) do
    json(conn, 200, %{
      "data" =>
        for(
          {cid, name} <- campaigns(rows, "x_ads", id),
          do: %{"id" => cid, "name" => name, "currency" => "USD"}
        ),
      "next_cursor" => nil
    })
  end

  defp x(conn, ["stats", "accounts", id], rows) do
    q = conn.query_params
    from = Date.from_iso8601!(String.slice(q["start_time"], 0, 10))
    to = q["end_time"] |> String.slice(0, 10) |> Date.from_iso8601!()
    n = Date.diff(to, from)
    ids = String.split(q["entity_ids"] || "", ",", trim: true)

    if x_valid?(q, n, ids) do
      data = for cid <- ids, do: x_entity(rows, id, cid, from, n)
      json(conn, 200, %{"data" => data, "data_type" => "stats", "time_series_length" => n})
    else
      json(conn, 400, %{"errors" => [%{"code" => "INVALID_PARAMETER"}]})
    end
  end

  defp x(conn, _path, _rows), do: json(conn, 404, %{"errors" => [%{"code" => "NOT_FOUND"}]})

  defp x_valid?(q, n, ids),
    do: q["entity"] == "CAMPAIGN" and q["granularity"] == "DAY" and n <= 7 and length(ids) <= 20

  # one entity's per-day arrays over [from, from + n), nil on days without a row (as X answers)
  defp x_entity(rows, account, cid, from, n) do
    by_day =
      Map.new(
        for r <- rows["x_ads"] || [],
            r.account == account and r.campaign_id == cid,
            do: {r.date, r}
      )

    series = fn f ->
      for d <- 0..(n - 1)//1,
          do: by_day |> Map.get(Date.to_iso8601(Date.add(from, d))) |> x_val(f)
    end

    %{
      "id" => cid,
      "id_data" => [
        %{
          "segment" => nil,
          "metrics" => %{
            "billed_charge_local_micro" => series.(&micros(&1.spend)),
            "impressions" => series.(& &1.impressions),
            "clicks" => series.(& &1.clicks),
            "conversion_purchases" => %{
              "metric" => series.(& &1.conversions),
              "sale_amount" => series.(&micros(&1.value))
            }
          }
        }
      ]
    }
  end

  defp x_val(nil, _f), do: nil
  defp x_val(r, f), do: f.(r)

  # RFC 5849 §3.4: the base string of the request as this server sees it, signed with the known secrets
  defp oauth1_valid?(conn) do
    with "OAuth " <> rest <- header(conn, "authorization"),
         params = oauth_params(rest),
         %{"oauth_consumer_key" => "x-ck", "oauth_token" => "x-at"} <- params,
         %{"oauth_signature_method" => "HMAC-SHA1", "oauth_signature" => sig} <- params do
      base_url = "#{conn.scheme}://#{conn.host}:#{conn.port}#{conn.request_path}"

      pairs =
        (Map.to_list(conn.query_params) ++ Map.to_list(Map.delete(params, "oauth_signature")))
        |> Enum.map(fn {k, v} -> {pct(k), pct(v)} end)
        |> Enum.sort()
        |> Enum.map_join("&", fn {k, v} -> k <> "=" <> v end)

      text = Enum.join([conn.method, pct(base_url), pct(pairs)], "&")
      expected = Base.encode64(:crypto.mac(:hmac, :sha, pct("x-cs") <> "&" <> pct("x-ats"), text))
      Plug.Crypto.secure_compare(expected, sig)
    else
      _ -> false
    end
  end

  defp oauth_params(header) do
    for part <- String.split(header, ","),
        [k, v] <- [String.split(String.trim(part), "=", parts: 2)],
        into: %{},
        do: {URI.decode(k), v |> String.trim("\"") |> URI.decode()}
  end

  defp pct(s), do: URI.encode(to_string(s), &URI.char_unreserved?/1)

  # --- helpers ---

  defp tiktok_valid?(q),
    do:
      q["report_type"] == "BASIC" and q["data_level"] == "AUCTION_CAMPAIGN" and
        Jason.decode!(q["dimensions"]) == ["campaign_id", "stat_time_day"] and
        days(q["start_date"], q["end_date"]) <= 30

  defp ms_auth?(conn),
    do:
      header(conn, "authorization") == "Bearer ms-access" and
        header(conn, "developertoken") == "ms-dev" and header(conn, "customerid") == "ms-customer"

  # rows of `platform` for `account` within [from, to]
  defp pick(rows, platform, account, from, to),
    do:
      for(
        r <- rows[platform] || [],
        r.account == account and r.date >= from and r.date <= to,
        do: r
      )

  defp campaigns(rows, platform, account),
    do:
      for(
        r <- rows[platform] || [],
        r.account == account,
        uniq: true,
        do: {r.campaign_id, r.campaign_name}
      )

  # true the first time `key` is asked for
  defp once(a, key) do
    Agent.get_and_update(a, fn st ->
      seen = Map.get(st, :pack_once, MapSet.new())
      {not MapSet.member?(seen, key), Map.put(st, :pack_once, MapSet.put(seen, key))}
    end)
  end

  defp days(from, to),
    do: Date.diff(Date.from_iso8601!(to), Date.from_iso8601!(from)) + 1

  defp ymd(%{"Year" => y, "Month" => m, "Day" => d}), do: Date.to_iso8601(Date.new!(y, m, d))

  defp micros(v), do: round(v * 1_000_000)

  defp csv(v) do
    s = to_string(v)
    ~s(") <> String.replace(s, ~s("), ~s("")) <> ~s(")
  end

  defp header(conn, name) do
    case get_req_header(conn, name) do
      [v | _] -> v
      [] -> nil
    end
  end

  defp json(conn, status, body),
    do:
      conn |> put_resp_content_type("application/json") |> send_resp(status, Jason.encode!(body))
end
