defmodule Ket.Integrations.Kinds.AdSpend.LinkedIn do
  @moduledoc """
  Kind `linkedin_ads` (22 §9.2, R-41b): daily spend through the LinkedIn Marketing API (`/rest`, headers
  `LinkedIn-Version: <YYYYMM>` from the source's pin and `X-Restli-Protocol-Version: 2.0.0`).

  Auth: the owner's app (`client_id`, `client_secret`) with the OAuth code flow (scopes `r_ads r_ads_reporting`)
  or pasted tokens; with a refresh token every call first gets an access token. Refresh tokens expire (about a
  year): their expiry (`refresh_token_expires_at`, from the exchange or set by hand) makes the daily job (`refresh/2`)
  turn the install degraded 14 days before.

  Levels (as PostHog maps them): LinkedIn's campaign group is Ket's `campaign`, its campaign is `ad_group` and its
  creative is `ad`. `fetch/3` reads the account's campaigns (`adCampaigns?q=search`, each with its
  `campaignGroup`) and groups (`adCampaignGroups?q=search`), then `adAnalytics?q=analytics` pivoted on `CAMPAIGN`
  (or `CREATIVE` at level `ad`, with `creatives?q=criteria` for each creative's campaign), and sums the rows per
  day and key, so campaign-level spend sums the group's campaigns. A response holding the element cap (15 000) is
  split into two half windows until it fits. Conversions: `externalWebsiteConversions` and
  `conversionValueInLocalCurrency` (22 §9.8; `conversion_ids` is stored but not applied: **[verify]** the filter).
  """
  @behaviour Ket.Integrations.Kind
  @behaviour Ket.Integrations.AdSpend

  alias Ket.Integrations.AdSpend
  alias Ket.Integrations.AdSpend.Versions

  @cap 15_000
  @warn_days 14
  @fields "dateRange,pivotValues,costInLocalCurrency,impressions,clicks,externalWebsiteConversions," <>
            "conversionValueInLocalCurrency"

  @impl Ket.Integrations.Kind
  def meta,
    do: %{
      title: "LinkedIn Ads",
      category: :analytics,
      description: "Daily ad spend, clicks and conversions of LinkedIn ad accounts.",
      docs: "docs/guides/ad-spend-and-roas.md"
    }

  @impl Ket.Integrations.Kind
  def config_schema,
    do: %{
      "type" => "object",
      "properties" => %{
        "client_id" => %{"type" => "string", "maxLength" => 300, "title" => "Client ID"},
        "client_secret" => %{
          "type" => "string",
          "maxLength" => 300,
          "writeOnly" => true,
          "title" => "Client secret"
        },
        "refresh_token" => %{
          "type" => "string",
          "maxLength" => 4096,
          "writeOnly" => true,
          "title" => "Refresh token",
          "description" => "Set by Connect with LinkedIn, or pasted"
        },
        "access_token" => %{
          "type" => "string",
          "maxLength" => 4096,
          "writeOnly" => true,
          "title" => "Access token",
          "description" => "Used when no refresh token is set"
        },
        "refresh_token_expires_at" => %{
          "type" => "string",
          "maxLength" => 40,
          "title" => "Refresh token expiry",
          "description" => "ISO 8601; set by Connect with LinkedIn"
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

  # --- OAuth ----------------------------------------------------------------------------------------------------------

  @impl Ket.Integrations.AdSpend
  def oauth_url(inst, redirect_uri, state) do
    q = %{
      "response_type" => "code",
      "client_id" => inst.config["client_id"],
      "redirect_uri" => redirect_uri,
      "state" => state,
      "scope" => "r_ads r_ads_reporting"
    }

    {:ok, AdSpend.base("linkedin_oauth") <> "/oauth/v2/authorization?" <> URI.encode_query(q)}
  end

  @impl Ket.Integrations.AdSpend
  def oauth_exchange(inst, code, redirect_uri) do
    form = %{
      "grant_type" => "authorization_code",
      "code" => code,
      "redirect_uri" => redirect_uri,
      "client_id" => inst.config["client_id"],
      "client_secret" => inst.credentials["client_secret"]
    }

    case token_call(form) do
      {:ok, %{"access_token" => t} = b} when is_binary(t) ->
        now = DateTime.utc_now()
        creds = Map.take(b, ["access_token", "refresh_token"])

        {:ok, creds,
         %{
           "token_expires_at" => expiry(now, b["expires_in"]),
           "refresh_token_expires_at" => expiry(now, b["refresh_token_expires_in"])
         }}

      {:ok, _} ->
        {:error, "LinkedIn returned no access token"}

      error ->
        error
    end
  end

  defp expiry(now, s) when is_integer(s),
    do: now |> DateTime.add(s, :second) |> DateTime.to_iso8601()

  defp expiry(_now, _s), do: nil

  defp token_call(form) do
    case AdSpend.request("POST", AdSpend.base("linkedin_oauth") <> "/oauth/v2/accessToken", [],
           form: form
         ) do
      {:ok, %{body: %{} = b}} -> {:ok, b}
      {:ok, _} -> {:error, "LinkedIn returned an unexpected token response"}
      error -> error
    end
  end

  @doc "The daily check: a refresh token that expires within #{@warn_days} days is an error (reconnect)."
  @impl Ket.Integrations.AdSpend
  def refresh(inst, opts) do
    now = opts[:now] || DateTime.utc_now()
    at = inst.cursor["refresh_token_expires_at"] || inst.config["refresh_token_expires_at"]

    with at when is_binary(at) <- at,
         {:ok, expires, _} <- DateTime.from_iso8601(at),
         true <- DateTime.diff(expires, now, :day) < @warn_days do
      {:error,
       "the LinkedIn refresh token expires on #{Date.to_iso8601(DateTime.to_date(expires))}: reconnect"}
    else
      _ -> :skip
    end
  end

  defp access_token(inst) do
    rt = inst.credentials["refresh_token"]

    cond do
      is_binary(rt) and rt != "" ->
        refreshed_token(inst, rt)

      is_binary(inst.credentials["access_token"]) and inst.credentials["access_token"] != "" ->
        {:ok, inst.credentials["access_token"]}

      true ->
        {:error, "not connected: no token"}
    end
  end

  defp refreshed_token(inst, rt) do
    form = %{
      "grant_type" => "refresh_token",
      "refresh_token" => rt,
      "client_id" => inst.config["client_id"],
      "client_secret" => inst.credentials["client_secret"]
    }

    case token_call(form) do
      {:ok, %{"access_token" => at}} when is_binary(at) -> {:ok, at}
      {:ok, _} -> {:error, "LinkedIn returned no access token"}
      error -> error
    end
  end

  defp headers(token, version),
    do: [
      {"authorization", "Bearer " <> token},
      {"linkedin-version", version},
      {"x-restli-protocol-version", "2.0.0"}
    ]

  defp rest(path), do: AdSpend.base("linkedin_ads") <> "/rest" <> path

  # --- accounts -------------------------------------------------------------------------------------------------------

  @impl Ket.Integrations.AdSpend
  def accounts(inst, opts) do
    version = opts[:api_version] || Versions.default("linkedin_ads")

    with {:ok, t} <- access_token(inst),
         {:ok, rows} <- search(rest("/adAccounts?q=search"), headers(t, version)) do
      {:ok,
       for(
         a <- rows,
         do: %{id: to_string(a["id"]), name: a["name"], currency: a["currency"], timezone: nil}
       )}
    end
  end

  # every page of a `q=search` finder (`pageToken`)
  defp search(url, headers, token \\ nil, acc \\ []) do
    q = if token, do: %{"pageToken" => token, "pageSize" => "1000"}, else: %{"pageSize" => "1000"}

    case AdSpend.request("GET", url, headers, query: q) do
      {:ok, %{body: %{"elements" => els} = b}} ->
        acc = [els | acc]

        case get_in(b, ["metadata", "nextPageToken"]) do
          next when is_binary(next) and next != "" -> search(url, headers, next, acc)
          _ -> {:ok, acc |> Enum.reverse() |> Enum.concat()}
        end

      {:ok, _} ->
        {:error, "LinkedIn returned an unexpected response"}

      error ->
        error
    end
  end

  # --- spend ----------------------------------------------------------------------------------------------------------

  @impl Ket.Integrations.AdSpend
  def fetch(inst, req, _opts) do
    version = req[:api_version] || Versions.default("linkedin_ads")
    account = req.account |> to_string() |> String.replace_prefix("urn:li:sponsoredAccount:", "")
    level = req[:level] || "campaign"

    with {:ok, t} <- access_token(inst),
         h = headers(t, version),
         {:ok, %{body: acct}} <- AdSpend.request("GET", rest("/adAccounts/#{account}"), h),
         {:ok, campaigns} <- search(rest("/adAccounts/#{account}/adCampaigns?q=search"), h),
         {:ok, groups} <- search(rest("/adAccounts/#{account}/adCampaignGroups?q=search"), h),
         {:ok, creatives} <- creatives(level, account, h),
         {:ok, elements, calls} <- analytics(h, account, level, req.from, req.to) do
      names = %{
        campaigns: Map.new(campaigns, &{urn_id(&1["id"]), &1}),
        groups: Map.new(groups, &{urn_id(&1["id"]), &1["name"]}),
        creatives: Map.new(creatives, &{urn_id(&1["id"]), urn_id(&1["campaign"])})
      }

      ctx = %{account: account, level: level, currency: acct["currency"], names: names}
      rows = Enum.map(elements, &row(&1, ctx))

      {:ok, AdSpend.rollup(rows), %{"rows_read" => length(elements), "calls" => calls}}
    end
  end

  defp creatives("ad", account, h),
    do: search(rest("/adAccounts/#{account}/creatives?q=criteria"), h)

  defp creatives(_level, _account, _h), do: {:ok, []}

  defp cap, do: Application.get_env(:ket, AdSpend, [])[:linkedin_cap] || @cap

  # one window; a response at the element cap is split in halves (a single capped day is an error)
  defp analytics(h, account, level, from, to) do
    pivot = if level == "ad", do: "CREATIVE", else: "CAMPAIGN"

    url =
      rest("/adAnalytics") <>
        "?q=analytics&pivot=#{pivot}&timeGranularity=DAILY&dateRange=#{range(from, to)}" <>
        "&accounts=List(urn%3Ali%3AsponsoredAccount%3A#{account})&fields=#{@fields}"

    cap = cap()

    case AdSpend.request("GET", url, h) do
      {:ok, %{body: %{"elements" => els}}} when length(els) >= cap ->
        split(h, account, level, from, to)

      {:ok, %{body: %{"elements" => els}}} ->
        {:ok, els, 1}

      {:ok, _} ->
        {:error, "LinkedIn returned an unexpected analytics response"}

      error ->
        error
    end
  end

  defp split(_h, _account, _level, d, d),
    do: {:error, "LinkedIn analytics hit the element cap for a single day"}

  defp split(h, account, level, from, to) do
    mid = Date.add(from, div(Date.diff(to, from), 2))

    with {:ok, a, n} <- analytics(h, account, level, from, mid),
         {:ok, b, m} <- analytics(h, account, level, Date.add(mid, 1), to),
         do: {:ok, a ++ b, n + m + 1}
  end

  defp range(from, to),
    do: "(start:(#{ymd(from)}),end:(#{ymd(to)}))"

  defp ymd(d), do: "year:#{d.year},month:#{d.month},day:#{d.day}"

  defp urn_id(nil), do: ""
  defp urn_id(v) when is_integer(v), do: Integer.to_string(v)
  defp urn_id(v) when is_binary(v), do: v |> String.split(":") |> List.last()

  defp row(e, ctx) do
    start = get_in(e, ["dateRange", "start"]) || %{}
    pivot = e |> Map.get("pivotValues", []) |> List.first() |> urn_id()

    {ad, campaign} =
      if ctx.level == "ad", do: {pivot, ctx.names.creatives[pivot] || ""}, else: {"", pivot}

    c = ctx.names.campaigns[campaign] || %{}
    group = urn_id(c["campaignGroup"])

    %{
      "date" => Date.new!(start["year"], start["month"], start["day"]),
      "account_id" => ctx.account,
      "campaign_id" => group,
      "campaign_name" => ctx.names.groups[group] || "",
      "ad_group_id" => if(ctx.level == "campaign", do: "", else: campaign),
      "ad_group_name" => if(ctx.level == "campaign", do: "", else: c["name"] || ""),
      "ad_id" => ad,
      "currency" => ctx.currency,
      "spend_micros" => AdSpend.micros(e["costInLocalCurrency"]),
      "impressions" => AdSpend.int(e["impressions"]),
      "clicks" => AdSpend.int(e["clicks"]),
      "platform_conversions" => AdSpend.num(e["externalWebsiteConversions"]),
      "platform_conversion_value_micros" => AdSpend.micros(e["conversionValueInLocalCurrency"])
    }
  end
end
