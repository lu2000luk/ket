defmodule Ket.Integrations.Kinds.AdSpend.Google do
  @moduledoc """
  Kind `google_ads` (22 §9.2): daily spend through the Google Ads API with the owner's own OAuth client and
  developer token. The refresh token comes from the OAuth code flow (`integrations.oauth_start`, scope
  `https://www.googleapis.com/auth/adwords`, offline access) or is pasted. Each call exchanges it for an access token
  (`POST /token`), then sends `developer-token` (and `login-customer-id` for a manager account).

  `fetch/3` runs one GAQL query per account and window through `POST /{version}/customers/{id}/googleAds:searchStream`
  (the JSON array of batches): `FROM campaign`, `ad_group` or `ad_group_ad` by level, cost already in micros of the
  account currency, dates in the account time zone. A batch carrying an `error` (a failure mid-stream) fails the
  whole fetch, so a restated window never loses rows. Platform conversions (22 §9.8): `metric` `conversions`
  (default) or `all_conversions` with the matching value; with `conversion_actions` a second query segmented by
  `segments.conversion_action` replaces them with the listed actions' sums (cost cannot be selected with that
  segment). `accounts/2` lists `customers:listAccessibleCustomers`. Versions: `Ket.Integrations.AdSpend.Versions`.
  """
  @behaviour Ket.Integrations.Kind
  @behaviour Ket.Integrations.AdSpend

  alias Ket.Integrations.AdSpend
  alias Ket.Integrations.AdSpend.Versions

  @scope "https://www.googleapis.com/auth/adwords"

  @impl Ket.Integrations.Kind
  def meta,
    do: %{
      title: "Google Ads",
      category: :analytics,
      description: "Daily ad spend, clicks and conversions of Google Ads accounts.",
      docs: "docs/guides/ad-spend-and-roas.md"
    }

  @impl Ket.Integrations.Kind
  def config_schema,
    do: %{
      "type" => "object",
      "properties" => %{
        "client_id" => %{"type" => "string", "maxLength" => 300, "title" => "OAuth client ID"},
        "client_secret" => %{
          "type" => "string",
          "maxLength" => 300,
          "writeOnly" => true,
          "title" => "OAuth client secret"
        },
        "developer_token" => %{
          "type" => "string",
          "maxLength" => 300,
          "writeOnly" => true,
          "title" => "Developer token"
        },
        "refresh_token" => %{
          "type" => "string",
          "maxLength" => 2048,
          "writeOnly" => true,
          "title" => "Refresh token",
          "description" => "Set by Connect with Google, or pasted"
        },
        "login_customer_id" => %{
          "type" => "string",
          "pattern" => "^[0-9]{10}$",
          "title" => "Manager account ID",
          "description" => "10 digits, no dashes; for accounts reached through a manager account"
        }
      },
      "required" => ["client_id", "client_secret", "developer_token"]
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
      "client_id" => inst.config["client_id"],
      "redirect_uri" => redirect_uri,
      "response_type" => "code",
      "scope" => @scope,
      "access_type" => "offline",
      "prompt" => "consent",
      "state" => state
    }

    {:ok, AdSpend.base("google_dialog") <> "/o/oauth2/v2/auth?" <> URI.encode_query(q)}
  end

  @impl Ket.Integrations.AdSpend
  def oauth_exchange(inst, code, redirect_uri) do
    form = %{
      "grant_type" => "authorization_code",
      "code" => code,
      "client_id" => inst.config["client_id"],
      "client_secret" => inst.credentials["client_secret"],
      "redirect_uri" => redirect_uri
    }

    case AdSpend.request("POST", AdSpend.base("google_oauth") <> "/token", [], form: form) do
      {:ok, %{body: %{"refresh_token" => rt}}} when is_binary(rt) ->
        {:ok, %{"refresh_token" => rt}, %{}}

      {:ok, _} ->
        {:error, "Google returned no refresh token (revoke the app's access and connect again)"}

      error ->
        error
    end
  end

  defp access_token(inst) do
    form = %{
      "grant_type" => "refresh_token",
      "refresh_token" => inst.credentials["refresh_token"],
      "client_id" => inst.config["client_id"],
      "client_secret" => inst.credentials["client_secret"]
    }

    if inst.credentials["refresh_token"] in [nil, ""],
      do: {:error, "not connected: no refresh token"},
      else: token(form)
  end

  defp token(form) do
    case AdSpend.request("POST", AdSpend.base("google_oauth") <> "/token", [], form: form) do
      {:ok, %{body: %{"access_token" => t}}} when is_binary(t) -> {:ok, t}
      {:ok, _} -> {:error, "Google returned no access token"}
      error -> error
    end
  end

  defp headers(inst, token) do
    base = [
      {"authorization", "Bearer " <> token},
      {"developer-token", inst.credentials["developer_token"] || ""}
    ]

    case inst.config["login_customer_id"] do
      id when is_binary(id) and id != "" -> [{"login-customer-id", id} | base]
      _ -> base
    end
  end

  # --- accounts -------------------------------------------------------------------------------------------------------

  @impl Ket.Integrations.AdSpend
  def accounts(inst, opts) do
    version = opts[:api_version] || Versions.default("google_ads")
    url = "#{AdSpend.base("google_ads")}/#{version}/customers:listAccessibleCustomers"

    with {:ok, token} <- access_token(inst),
         {:ok, %{body: body}} <- AdSpend.request("GET", url, headers(inst, token)) do
      ids =
        for "customers/" <> id <- List.wrap(body["resourceNames"]),
            do: %{id: id, name: nil, currency: nil, timezone: nil}

      {:ok, ids}
    end
  end

  # --- spend ----------------------------------------------------------------------------------------------------------

  @impl Ket.Integrations.AdSpend
  def fetch(inst, req, _opts) do
    version = req[:api_version] || Versions.default("google_ads")

    url =
      "#{AdSpend.base("google_ads")}/#{version}/customers/#{digits(req.account)}/googleAds:searchStream"

    conv = conversion_metric(req[:conversions])

    with {:ok, token} <- access_token(inst),
         h = headers(inst, token),
         {:ok, results, batches} <- stream(url, h, gaql(req, conv)),
         rows = Enum.map(results, &row(&1, req, conv)),
         {:ok, rows} <- actions(url, h, req, conv, rows) do
      {:ok, AdSpend.rollup(rows), %{"batches" => batches, "rows_read" => length(results)}}
    end
  end

  defp digits(id), do: String.replace(to_string(id), "-", "")

  defp stream(url, headers, query) do
    case AdSpend.request("POST", url, headers, json: %{"query" => query}) do
      {:ok, %{body: batches}} when is_list(batches) ->
        case Enum.find(batches, &is_map_key(&1, "error")) do
          nil ->
            {:ok, Enum.flat_map(batches, &List.wrap(&1["results"])), length(batches)}

          %{"error" => e} ->
            {:error, "Google Ads stream failed: #{e["message"] || "error"}"}
        end

      {:ok, _} ->
        {:error, "Google Ads returned an unexpected response"}

      error ->
        error
    end
  end

  defp conversion_metric(%{"metric" => "all_conversions"}),
    do: {"all_conversions", "allConversions"}

  defp conversion_metric(_), do: {"conversions", "conversions"}

  defp resource("ad_group"), do: "ad_group"
  defp resource("ad"), do: "ad_group_ad"
  defp resource(_), do: "campaign"

  defp ids("ad_group"), do: ["campaign.id", "campaign.name", "ad_group.id", "ad_group.name"]

  defp ids("ad"),
    do: ["campaign.id", "campaign.name", "ad_group.id", "ad_group.name", "ad_group_ad.ad.id"]

  defp ids(_), do: ["campaign.id", "campaign.name"]

  @doc false
  def gaql(req, {metric, _json}) do
    level = req[:level] || "campaign"

    fields =
      ["segments.date", "customer.currency_code", "customer.time_zone"] ++
        ids(level) ++
        [
          "metrics.cost_micros",
          "metrics.impressions",
          "metrics.clicks",
          "metrics.#{metric}",
          "metrics.#{metric}_value"
        ]

    "SELECT #{Enum.join(fields, ", ")} FROM #{resource(level)} " <>
      "WHERE segments.date BETWEEN '#{Date.to_iso8601(req.from)}' AND '#{Date.to_iso8601(req.to)}'"
  end

  defp row(r, req, {_metric, json}) do
    m = r["metrics"] || %{}
    level = req[:level] || "campaign"

    group? = level != "campaign"

    %{
      "date" => Date.from_iso8601!(get_in(r, ["segments", "date"])),
      "account_id" => digits(req.account),
      "campaign_id" => str(r, ["campaign", "id"], true),
      "campaign_name" => str(r, ["campaign", "name"], true),
      "ad_group_id" => str(r, ["adGroup", "id"], group?),
      "ad_group_name" => str(r, ["adGroup", "name"], group?),
      "ad_id" => str(r, ["adGroupAd", "ad", "id"], level == "ad"),
      "currency" => get_in(r, ["customer", "currencyCode"]),
      "spend_micros" => AdSpend.int(m["costMicros"]),
      "impressions" => AdSpend.int(m["impressions"]),
      "clicks" => AdSpend.int(m["clicks"]),
      "platform_conversions" => AdSpend.num(m[json]),
      "platform_conversion_value_micros" => AdSpend.micros(AdSpend.num(m[json <> "Value"]))
    }
  end

  defp add_action(r, acc, req, {_metric, json} = conv) do
    m = r["metrics"] || %{}
    {c, v} = {AdSpend.num(m[json]), AdSpend.micros(AdSpend.num(m[json <> "Value"]))}
    Map.update(acc, key(row(r, req, conv)), {c, v}, fn {c0, v0} -> {c0 + c, v0 + v} end)
  end

  # a field of the result as a string; "" when absent or below the source's level
  defp str(r, path, true), do: to_string(get_in(r, path) || "")
  defp str(_r, _path, false), do: ""

  # 22 §9.8: only the listed conversion actions, from a query segmented by conversion action
  defp actions(url, headers, req, conv, rows) do
    case get_in(req, [:conversions, "conversion_actions"]) do
      [_ | _] = list -> by_action(url, headers, req, conv, rows, list)
      _ -> {:ok, rows}
    end
  end

  defp by_action(url, headers, req, {metric, json}, rows, list) do
    level = req[:level] || "campaign"
    quoted = Enum.map_join(list, ", ", &"'#{String.replace(&1, "'", "")}'")

    query =
      "SELECT segments.date, #{Enum.join(ids(level), ", ")}, segments.conversion_action, " <>
        "metrics.#{metric}, metrics.#{metric}_value FROM #{resource(level)} " <>
        "WHERE segments.date BETWEEN '#{Date.to_iso8601(req.from)}' AND '#{Date.to_iso8601(req.to)}' " <>
        "AND segments.conversion_action IN (#{quoted})"

    with {:ok, results, _} <- stream(url, headers, query) do
      sums = Enum.reduce(results, %{}, &add_action(&1, &2, req, {metric, json}))

      {:ok,
       Enum.map(rows, fn r ->
         {c, v} = Map.get(sums, key(r), {0.0, 0})
         %{r | "platform_conversions" => c, "platform_conversion_value_micros" => v}
       end)}
    end
  end

  defp key(r), do: {r["date"], r["campaign_id"], r["ad_group_id"], r["ad_id"]}
end
