defmodule Ket.Integrations.Kinds.AdSpend.Meta do
  @moduledoc """
  Kind `meta_ads` (22 §9.2, R-41b): daily spend through the Graph API Insights of ad accounts (`act_<id>`).

  Auth: OAuth with the owner's own Meta app (`app_id`, `app_secret`; Facebook Login dialog, scope `ads_read`): the
  code becomes a short-lived user token, then a long-lived one (`grant_type=fb_exchange_token`, about 60 days,
  expiry kept in the install's cursor); the daily job (`refresh/2`) re-exchanges it in its last 7 days and a
  failure turns the install degraded. A pasted system-user or long-lived token (`access_token`) works without the
  app; with no known expiry it is never refreshed.

  `fetch/3`: `GET /{v}/act_{id}/insights` with `level` campaign, adset or ad, `time_increment=1` and the window,
  paged by `paging.cursors.after`; windows over 30 days run as an async report (`POST …/insights` →
  `report_run_id`, poll `async_status` until `Job Completed`, then read `/{report_run_id}/insights`). The rate-limit
  header `X-Business-Use-Case-Usage` is honoured: at 95 % of any budget, or with an
  `estimated_time_to_regain_access`, the next call waits (counted as `rate_limit_waits`). `spend` and action
  values are decimal strings in the account currency.

  Platform conversions (22 §9.8): `conversions.action_types` (default the purchase family, of which only the first
  present of `omni_purchase`, `purchase`, `offsite_conversion.fb_pixel_purchase` counts, so pixel and Conversions
  API events are not counted twice; listed types each count once per row), `action_attribution_windows` (default
  `["7d_click", "1d_view"]`) and `use_unified_attribution_setting` (default true).
  """
  @behaviour Ket.Integrations.Kind
  @behaviour Ket.Integrations.AdSpend

  alias Ket.Integrations.AdSpend
  alias Ket.Integrations.AdSpend.Versions

  @purchase ["omni_purchase", "purchase", "offsite_conversion.fb_pixel_purchase"]
  @windows ["7d_click", "1d_view"]
  @async_days 30
  @max_polls 120
  @refresh_days 7
  @page 500

  @impl Ket.Integrations.Kind
  def meta,
    do: %{
      title: "Meta Ads",
      category: :analytics,
      description:
        "Daily ad spend, clicks and conversions of Meta (Facebook, Instagram) ad accounts.",
      docs: "docs/guides/ad-spend-and-roas.md"
    }

  @impl Ket.Integrations.Kind
  def config_schema,
    do: %{
      "type" => "object",
      "properties" => %{
        "app_id" => %{
          "type" => "string",
          "maxLength" => 64,
          "title" => "App ID",
          "description" => "Your Meta app, for Connect with Facebook"
        },
        "app_secret" => %{
          "type" => "string",
          "maxLength" => 300,
          "writeOnly" => true,
          "title" => "App secret"
        },
        "access_token" => %{
          "type" => "string",
          "maxLength" => 4096,
          "writeOnly" => true,
          "title" => "Access token",
          "description" => "Set by Connect with Facebook, or a pasted system-user token"
        }
      },
      "required" => []
    }

  @impl Ket.Integrations.Kind
  def capabilities, do: ["ad_spend"]

  @impl Ket.Integrations.Kind
  def test(inst, opts) do
    with {:ok, accounts} <- accounts(inst, opts),
         do: {:ok, %{accounts: length(accounts), account_ids: Enum.map(accounts, & &1.id)}}
  end

  @impl Ket.Integrations.Kind
  def health(_inst, _opts), do: :skip

  defp graph(path, version), do: "#{AdSpend.base("meta_ads")}/#{version}#{path}"
  defp version(opts), do: opts[:api_version] || Versions.default("meta_ads")

  defp token(inst) do
    case inst.credentials["access_token"] do
      t when is_binary(t) and t != "" -> {:ok, t}
      _ -> {:error, "not connected: no access token"}
    end
  end

  # --- OAuth ----------------------------------------------------------------------------------------------------------

  @impl Ket.Integrations.AdSpend
  def oauth_url(inst, redirect_uri, state) do
    case inst.config["app_id"] do
      id when is_binary(id) and id != "" ->
        q = %{
          "client_id" => id,
          "redirect_uri" => redirect_uri,
          "state" => state,
          "scope" => "ads_read",
          "response_type" => "code"
        }

        {:ok,
         "#{AdSpend.base("meta_dialog")}/#{Versions.default("meta_ads")}/dialog/oauth?" <>
           URI.encode_query(q)}

      _ ->
        {:error, "set the app ID and app secret first"}
    end
  end

  @impl Ket.Integrations.AdSpend
  def oauth_exchange(inst, code, redirect_uri) do
    q = %{
      "client_id" => inst.config["app_id"],
      "client_secret" => inst.credentials["app_secret"],
      "redirect_uri" => redirect_uri,
      "code" => code
    }

    url = graph("/oauth/access_token", Versions.default("meta_ads"))

    case AdSpend.request("GET", url, [], query: q) do
      {:ok, %{body: %{"access_token" => short}}} when is_binary(short) ->
        long_lived(inst, short, DateTime.utc_now())

      {:ok, _} ->
        {:error, "Meta returned no access token"}

      error ->
        error
    end
  end

  defp long_lived(inst, token, now) do
    q = %{
      "grant_type" => "fb_exchange_token",
      "client_id" => inst.config["app_id"],
      "client_secret" => inst.credentials["app_secret"],
      "fb_exchange_token" => token
    }

    case AdSpend.request("GET", graph("/oauth/access_token", Versions.default("meta_ads")), [],
           query: q
         ) do
      {:ok, %{body: %{"access_token" => t} = b}} when is_binary(t) ->
        expires =
          case b["expires_in"] do
            s when is_integer(s) -> now |> DateTime.add(s, :second) |> DateTime.to_iso8601()
            _ -> nil
          end

        {:ok, %{"access_token" => t}, %{"token_expires_at" => expires}}

      {:ok, _} ->
        {:error, "Meta returned no long-lived token"}

      error ->
        error
    end
  end

  @doc """
  The daily refresh: a token with a known expiry in its last #{@refresh_days} days is exchanged again
  (`fb_exchange_token`); an expired one, or one without the app to exchange it, is an error (reconnect).
  """
  @impl Ket.Integrations.AdSpend
  def refresh(inst, opts) do
    now = opts[:now] || DateTime.utc_now()

    with at when is_binary(at) <- inst.cursor["token_expires_at"],
         {:ok, expires, _} <- DateTime.from_iso8601(at),
         true <- DateTime.diff(expires, now, :day) < @refresh_days do
      renew(inst, expires, now)
    else
      _ -> :skip
    end
  end

  defp renew(inst, expires, now) do
    cond do
      DateTime.compare(expires, now) != :gt ->
        {:error,
         "the Meta token expired on #{Date.to_iso8601(DateTime.to_date(expires))}: reconnect"}

      inst.config["app_id"] in [nil, ""] or inst.credentials["app_secret"] in [nil, ""] ->
        {:error, "the Meta token expires soon and no app is set to renew it: reconnect"}

      true ->
        with {:ok, t} <- token(inst), do: long_lived(inst, t, now)
    end
  end

  # --- accounts -------------------------------------------------------------------------------------------------------

  @impl Ket.Integrations.AdSpend
  def accounts(inst, opts) do
    q = %{"fields" => "account_id,name,currency,timezone_name", "limit" => "100"}

    with {:ok, t} <- token(inst),
         {:ok, rows, _stats} <- paged(graph("/me/adaccounts", version(opts)), auth(t), q, %{}) do
      {:ok,
       for(
         a <- rows,
         do: %{
           id: a["account_id"],
           name: a["name"],
           currency: a["currency"],
           timezone: a["timezone_name"]
         }
       )}
    end
  end

  defp auth(t), do: [{"authorization", "Bearer " <> t}]

  # --- spend ----------------------------------------------------------------------------------------------------------

  @impl Ket.Integrations.AdSpend
  def fetch(inst, req, _opts) do
    v = req[:api_version] || Versions.default("meta_ads")
    conv = req[:conversions] || %{}
    q = params(req, conv)
    path = "/act_#{String.replace_prefix(to_string(req.account), "act_", "")}/insights"

    with {:ok, t} <- token(inst),
         {:ok, rows, stats} <- insights(graph(path, v), v, auth(t), q, req) do
      out = Enum.map(rows, &row(&1, req, conv))

      {:ok, AdSpend.rollup(out), Map.put(stats, "rows_read", length(rows))}
    end
  end

  defp params(req, conv) do
    level =
      %{"campaign" => "campaign", "ad_group" => "adset", "ad" => "ad"}[req[:level] || "campaign"]

    %{
      "level" => level,
      "fields" =>
        "campaign_id,campaign_name,adset_id,adset_name,ad_id,spend,impressions,clicks,actions," <>
          "action_values,account_currency",
      "time_increment" => "1",
      "time_range" =>
        Jason.encode!(%{since: Date.to_iso8601(req.from), until: Date.to_iso8601(req.to)}),
      "action_attribution_windows" =>
        Jason.encode!(conv["action_attribution_windows"] || @windows),
      "use_unified_attribution_setting" =>
        to_string(Map.get(conv, "use_unified_attribution_setting", true)),
      "limit" => to_string(@page)
    }
  end

  defp insights(url, v, headers, q, req) do
    if Date.diff(req.to, req.from) + 1 > @async_days,
      do: async(url, v, headers, q),
      else: paged(url, headers, q, %{"async" => false})
  end

  # a long window as an async report run: start it, poll it, read its insights
  defp async(url, v, headers, q) do
    with {:ok, %{body: %{"report_run_id" => id}} = r} <-
           AdSpend.request("POST", url, headers, form: q),
         waits = throttle(r),
         {:ok, polls} <- poll(graph("/#{id}", v), headers, 0),
         {:ok, rows, stats} <-
           paged(graph("/#{id}/insights", v), headers, %{"limit" => to_string(@page)}, %{}) do
      {:ok, rows,
       %{stats | "rate_limit_waits" => stats["rate_limit_waits"] + waits}
       |> Map.merge(%{"async" => true, "polls" => polls})}
    else
      {:ok, _} -> {:error, "Meta did not start the report run"}
      error -> error
    end
  end

  defp poll(_url, _headers, n) when n >= @max_polls,
    do: {:error, "the Meta report run did not finish in time"}

  defp poll(url, headers, n) do
    q = %{"fields" => "async_status,async_percent_completion"}

    case AdSpend.request("GET", url, headers, query: q) do
      {:ok, %{body: %{"async_status" => "Job Completed"}}} ->
        {:ok, n + 1}

      {:ok, %{body: %{"async_status" => s}}} when s in ["Job Failed", "Job Skipped"] ->
        {:error, "the Meta report run ended with #{s}"}

      {:ok, _} ->
        AdSpend.wait(AdSpend.poll_ms())
        poll(url, headers, n + 1)

      error ->
        error
    end
  end

  # every page of a Graph edge, honouring the rate-limit header between pages
  defp paged(url, headers, q, stats) do
    stats = Map.merge(%{"pages" => 0, "rate_limit_waits" => 0}, stats)
    page(url, headers, q, [], stats)
  end

  defp page(url, headers, q, acc, stats) do
    case AdSpend.request("GET", url, headers, query: q) do
      {:ok, %{body: %{"data" => data} = body} = r} ->
        waits = throttle(r)
        acc = [data | acc]

        stats = %{
          stats
          | "pages" => stats["pages"] + 1,
            "rate_limit_waits" => stats["rate_limit_waits"] + waits
        }

        case body["paging"] do
          %{"next" => _, "cursors" => %{"after" => after_}} when is_binary(after_) ->
            page(url, headers, Map.put(q, "after", after_), acc, stats)

          _ ->
            {:ok, acc |> Enum.reverse() |> Enum.concat(), stats}
        end

      {:ok, _} ->
        {:error, "Meta returned an unexpected response"}

      error ->
        error
    end
  end

  @doc false
  # 1 when the Business Use Case usage header says to back off (after waiting), else 0
  def throttle(r) do
    with v when is_binary(v) <- AdSpend.header(r, "x-business-use-case-usage"),
         {:ok, %{} = usage} <- Jason.decode(v),
         entries = usage |> Map.values() |> List.flatten() |> Enum.filter(&is_map/1),
         true <- Enum.any?(entries, &busy?/1) do
      minutes = entries |> Enum.map(&(&1["estimated_time_to_regain_access"] || 0)) |> Enum.max()
      AdSpend.wait(max(minutes, 1) * 60_000)
      1
    else
      _ -> 0
    end
  end

  defp busy?(e),
    do:
      (e["estimated_time_to_regain_access"] || 0) > 0 or
        Enum.any?(["call_count", "total_cputime", "total_time"], &((e[&1] || 0) >= 95))

  defp row(r, req, conv) do
    level = req[:level] || "campaign"
    group? = level != "campaign"
    {c, v} = conversions(r, conv)

    %{
      "date" => Date.from_iso8601!(r["date_start"]),
      "account_id" => String.replace_prefix(to_string(req.account), "act_", ""),
      "campaign_id" => str(r, "campaign_id", true),
      "campaign_name" => str(r, "campaign_name", true),
      "ad_group_id" => str(r, "adset_id", group?),
      "ad_group_name" => str(r, "adset_name", group?),
      "ad_id" => str(r, "ad_id", level == "ad"),
      "currency" => r["account_currency"],
      "spend_micros" => AdSpend.micros(r["spend"]),
      "impressions" => AdSpend.int(r["impressions"]),
      "clicks" => AdSpend.int(r["clicks"]),
      "platform_conversions" => c,
      "platform_conversion_value_micros" => v
    }
  end

  # a field of the row as a string; "" when absent or below the source's level
  defp str(r, k, true), do: to_string(r[k] || "")
  defp str(_r, _k, false), do: ""

  @doc """
  The row's platform conversions and value micros (22 §9.8): the default purchase family counts its first present
  type only (omni first: no double count); listed types each count once.
  """
  @spec conversions(map(), map()) :: {float(), integer()}
  def conversions(r, conv) do
    actions = index(r["actions"])
    values = index(r["action_values"])

    types =
      case conv["action_types"] do
        [_ | _] = listed -> Enum.uniq(listed)
        _ -> @purchase |> Enum.find(&Map.has_key?(actions, &1)) |> List.wrap()
      end

    {types |> Enum.map(&AdSpend.num(actions[&1])) |> Enum.sum(),
     types |> Enum.map(&AdSpend.micros(values[&1])) |> Enum.sum()}
  end

  defp index(list) when is_list(list),
    do: for(%{"action_type" => t, "value" => v} <- list, into: %{}, do: {t, v})

  defp index(_), do: %{}
end
