defmodule Ket.Test.FakeAds do
  @moduledoc """
  The Google Ads, Meta Marketing (Graph) and LinkedIn Marketing APIs as one fake for `Ket.Integrations.AdSpend`
  (22 §28), Bandit on port 0. Hand-built from the vendors' documentation; no real token is involved.

    * Google: `POST /token` (refresh and code grants), `GET /{v}/customers:listAccessibleCustomers`,
      `POST /{v}/customers/{id}/googleAds:searchStream` answering the `:google` rows of the GAQL date range in
      batches of 2; `fail(:google_stream)` adds a batch with an `error` (a failure mid-stream),
      `fail(:google_accounts)` answers 403 to the account list.
    * Meta: `GET /{v}/oauth/access_token` (code, then `fb_exchange_token`; `fail(:meta_exchange)` answers 400),
      `GET /{v}/me/adaccounts`, `GET|POST /{v}/act_{id}/insights` (pages of 2 with `paging.cursors.after`, the
      `X-Business-Use-Case-Usage` header at 96 % on the first page), async report runs (`POST` → `report_run_id`,
      `GET /{v}/{run}` "Job Running" once then "Job Completed", `GET /{v}/{run}/insights`).
    * LinkedIn: `POST /oauth/v2/accessToken`, `/rest/adAccounts?q=search`, `/rest/adAccounts/{id}`,
      `/rest/adAccounts/{id}/adCampaigns|adCampaignGroups?q=search`, `/rest/adAnalytics` (refuses a request
      without `LinkedIn-Version` or `X-Restli-Protocol-Version: 2.0.0`, and caps a response at `:linkedin_cap`
      elements: one at the cap must be split by the client).
    * The script source pack's six platforms (#543): `Ket.Test.FakeAdsPack`, rows in state key `:pack`.

  State keys (`put/3`): `:google` (searchStream results), `:meta` (insights rows), `:linkedin` (analytics
  elements), `:linkedin_campaigns`, `:linkedin_groups`, `:linkedin_cap`. `log/1` lists `{method, path, query}`.
  """
  use Boundary, check: [in: false, out: false]
  import Plug.Conn

  alias Ket.Test.FakeAdsPack

  def start do
    {:ok, agent} =
      Agent.start(fn ->
        %{
          google: [],
          meta: [],
          linkedin: [],
          linkedin_campaigns: [],
          linkedin_groups: [],
          linkedin_cap: 15_000,
          fails: MapSet.new(),
          polls: %{},
          log: [],
          versions: []
        }
      end)

    {:ok, bandit} =
      Bandit.start_link(plug: {__MODULE__, agent}, port: 0, ip: :loopback, startup_log: false)

    Process.unlink(bandit)
    {:ok, {_, port}} = ThousandIsland.listener_info(bandit)
    %{agent: agent, bandit: bandit, url: "http://127.0.0.1:#{port}"}
  end

  def stop(%{agent: a, bandit: b}) do
    if Process.alive?(b), do: Supervisor.stop(b)
    if Process.alive?(a), do: Agent.stop(a)
    :ok
  end

  @doc "The base URLs for `config :ket, Ket.Integrations.AdSpend, base_urls:`."
  def base_urls(%{url: u}),
    do:
      Map.new(
        ~w(google_ads google_oauth google_dialog meta_ads meta_dialog linkedin_ads linkedin_oauth),
        &{&1, u}
      )

  def put(%{agent: a}, key, value), do: Agent.update(a, &Map.put(&1, key, value))
  def fail(%{agent: a}, what), do: Agent.update(a, &%{&1 | fails: MapSet.put(&1.fails, what)})
  @doc "Clears every `fail/2` mode."
  def heal(%{agent: a}), do: Agent.update(a, &%{&1 | fails: MapSet.new()})
  def log(%{agent: a}), do: Agent.get(a, &Enum.reverse(&1.log))
  @doc "The `LinkedIn-Version` headers seen."
  def versions(%{agent: a}), do: Agent.get(a, &Enum.reverse(&1.versions))

  # --- plug ---------------------------------------------------------------------------------------------------------

  def init(agent), do: agent

  def call(conn, agent) do
    conn = fetch_query_params(conn)
    {:ok, body, conn} = read_body(conn)

    Agent.update(
      agent,
      &%{&1 | log: [{conn.method, conn.request_path, conn.query_params} | &1.log]}
    )

    st = Agent.get(agent, & &1)
    path = String.split(conn.request_path, "/", trim: true)

    case FakeAdsPack.route(conn, path, body, st, agent) do
      :pass -> route(conn, path, body, st, agent)
      conn -> conn
    end
  end

  # Google ------------------------------------------------------------------------------------------------------------

  defp route(conn, ["token"], body, _st, _a) do
    form = URI.decode_query(body)

    case {form["grant_type"], form["refresh_token"]} do
      {"refresh_token", "g-refresh"} ->
        json(conn, 200, %{"access_token" => "g-access"})

      {"authorization_code", _} ->
        json(conn, 200, %{"access_token" => "g-access", "refresh_token" => "g-refresh"})

      _ ->
        json(conn, 400, %{"error" => "invalid_grant", "error_description" => "Bad Request"})
    end
  end

  defp route(conn, [_v, "customers:listAccessibleCustomers"], _body, st, _a) do
    cond do
      MapSet.member?(st.fails, :google_accounts) ->
        json(conn, 403, %{"error" => %{"message" => "The caller does not have permission"}})

      google_auth?(conn) ->
        json(conn, 200, %{"resourceNames" => ["customers/1234567890", "customers/2222222222"]})

      true ->
        json(conn, 401, %{
          "error" => %{"message" => "Request is missing required authentication credential."}
        })
    end
  end

  defp route(conn, [_v, "customers", _id, "googleAds:searchStream"], body, st, _a) do
    query = Jason.decode!(body)["query"]
    [from, to] = Regex.run(~r/BETWEEN '([\d-]+)' AND '([\d-]+)'/, query, capture: :all_but_first)

    results =
      Enum.filter(st.google, fn r ->
        d = get_in(r, ["segments", "date"])
        d >= from and d <= to
      end)

    batches =
      results
      |> Enum.chunk_every(2)
      |> Enum.map(&%{"results" => &1, "fieldMask" => "segments.date"})

    batches =
      if MapSet.member?(st.fails, :google_stream),
        do:
          batches ++
            [
              %{
                "error" => %{
                  "code" => 13,
                  "message" => "Internal error encountered.",
                  "status" => "INTERNAL"
                }
              }
            ],
        else: batches

    if google_auth?(conn), do: json(conn, 200, batches), else: json(conn, 401, %{})
  end

  # Meta --------------------------------------------------------------------------------------------------------------

  defp route(conn, [_v, "oauth", "access_token"], _body, st, _a) do
    q = conn.query_params

    cond do
      q["code"] == "meta-code" ->
        json(conn, 200, %{
          "access_token" => "m-short",
          "token_type" => "bearer",
          "expires_in" => 3600
        })

      q["grant_type"] == "fb_exchange_token" and MapSet.member?(st.fails, :meta_exchange) ->
        json(conn, 400, %{
          "error" => %{"message" => "Error validating access token: Session has expired"}
        })

      q["grant_type"] == "fb_exchange_token" and q["client_secret"] == "app-secret" ->
        json(conn, 200, %{
          "access_token" => "m-long-" <> q["fb_exchange_token"],
          "token_type" => "bearer",
          "expires_in" => 5_184_000
        })

      true ->
        json(conn, 400, %{"error" => %{"message" => "Invalid OAuth access token"}})
    end
  end

  defp route(conn, [_v, "me", "adaccounts"], _body, _st, _a) do
    json(conn, 200, %{
      "data" => [
        %{
          "account_id" => "111",
          "name" => "Shop",
          "currency" => "EUR",
          "timezone_name" => "Europe/Rome"
        }
      ]
    })
  end

  defp route(%{method: "POST"} = conn, [_v, "act_" <> _id, "insights"], _body, _st, a) do
    Agent.update(a, &put_in(&1.polls["run-1"], 0))
    json(conn, 200, %{"report_run_id" => "run-1"})
  end

  defp route(conn, [_v, "act_" <> _id, "insights"], _body, st, _a) do
    %{"since" => from, "until" => to} = Jason.decode!(conn.query_params["time_range"])
    rows = Enum.filter(st.meta, &(&1["date_start"] >= from and &1["date_start"] <= to))
    meta_page(conn, rows)
  end

  defp route(conn, [_v, "run-1", "insights"], _body, st, _a), do: meta_page(conn, st.meta)

  defp route(conn, [_v, "run-1"], _body, st, a) do
    n = st.polls["run-1"] || 0
    Agent.update(a, &put_in(&1.polls["run-1"], n + 1))
    status = if n == 0, do: "Job Running", else: "Job Completed"

    json(conn, 200, %{
      "id" => "run-1",
      "async_status" => status,
      "async_percent_completion" => n * 100
    })
  end

  # LinkedIn ----------------------------------------------------------------------------------------------------------

  defp route(conn, ["oauth", "v2", "accessToken"], body, _st, _a) do
    form = URI.decode_query(body)

    case form["grant_type"] do
      "authorization_code" ->
        json(conn, 200, %{
          "access_token" => "li-access",
          "expires_in" => 5_184_000,
          "refresh_token" => "li-refresh",
          "refresh_token_expires_in" => 31_536_000
        })

      "refresh_token" when :erlang.map_get("refresh_token", form) == "li-refresh" ->
        json(conn, 200, %{"access_token" => "li-access", "expires_in" => 5_184_000})

      _ ->
        json(conn, 400, %{
          "error" => "invalid_grant",
          "error_description" => "the refresh token is invalid"
        })
    end
  end

  defp route(conn, ["rest" | path], _body, st, a) do
    version = header(conn, "linkedin-version")
    Agent.update(a, &%{&1 | versions: [version | &1.versions]})

    cond do
      version == nil or header(conn, "x-restli-protocol-version") != "2.0.0" ->
        json(conn, 400, %{"message" => "A version must be present", "status" => 400})

      header(conn, "authorization") != "Bearer li-access" ->
        json(conn, 401, %{"message" => "Invalid access token", "status" => 401})

      true ->
        linkedin(conn, path, st)
    end
  end

  defp route(conn, _path, _body, _st, _a),
    do: json(conn, 404, %{"error" => %{"message" => "no such route"}})

  defp linkedin(conn, ["adAccounts"], _st),
    do:
      json(conn, 200, %{
        "elements" => [%{"id" => 507_000_001, "name" => "B2B", "currency" => "USD"}],
        "metadata" => %{}
      })

  defp linkedin(conn, ["adAccounts", id], _st),
    do: json(conn, 200, %{"id" => String.to_integer(id), "currency" => "USD"})

  defp linkedin(conn, ["adAccounts", _id, "adCampaigns"], st),
    do: json(conn, 200, %{"elements" => st.linkedin_campaigns})

  defp linkedin(conn, ["adAccounts", _id, "adCampaignGroups"], st),
    do: json(conn, 200, %{"elements" => st.linkedin_groups})

  defp linkedin(conn, ["adAccounts", _id, "creatives"], _st),
    do: json(conn, 200, %{"elements" => []})

  defp linkedin(conn, ["adAnalytics"], st) do
    [from, to] = range(conn.query_string)
    els = Enum.filter(st.linkedin, &(day(&1) >= from and day(&1) <= to))

    json(conn, 200, %{
      "elements" => Enum.take(els, st.linkedin_cap),
      "paging" => %{"count" => length(els)}
    })
  end

  defp linkedin(conn, _path, _st), do: json(conn, 404, %{"message" => "Not Found"})

  # dateRange=(start:(year:2026,month:12,day:1),end:(year:2026,month:12,day:5)) as ISO dates
  defp range(qs) do
    qs = URI.decode(qs)

    for part <- ["start", "end"] do
      [y, m, d] =
        Regex.run(~r/#{part}:\(year:(\d+),month:(\d+),day:(\d+)\)/, qs, capture: :all_but_first)

      Date.new!(String.to_integer(y), String.to_integer(m), String.to_integer(d))
      |> Date.to_iso8601()
    end
  end

  defp day(e) do
    s = e["dateRange"]["start"]
    Date.new!(s["year"], s["month"], s["day"]) |> Date.to_iso8601()
  end

  # --- helpers --------------------------------------------------------------------------------------------------------

  defp google_auth?(conn),
    do:
      header(conn, "authorization") == "Bearer g-access" and
        header(conn, "developer-token") == "dev-token"

  defp meta_page(conn, rows) do
    after_ = String.to_integer(conn.query_params["after"] || "0")
    page = Enum.slice(rows, after_, 2)
    more = after_ + 2 < length(rows)

    paging =
      if more,
        do: %{
          "cursors" => %{"after" => Integer.to_string(after_ + 2)},
          "next" => "https://graph.example/next"
        },
        else: %{"cursors" => %{"after" => Integer.to_string(after_ + length(page))}}

    usage =
      Jason.encode!(%{
        "111" => [
          %{
            "type" => "ads_insights",
            "call_count" => if(after_ == 0, do: 96, else: 10),
            "total_cputime" => 5,
            "total_time" => 5,
            "estimated_time_to_regain_access" => 0
          }
        ]
      })

    conn
    |> put_resp_header("x-business-use-case-usage", usage)
    |> json(200, %{"data" => page, "paging" => paging})
  end

  defp header(conn, name) do
    case get_req_header(conn, name) do
      [v | _] -> v
      [] -> nil
    end
  end

  defp json(conn, status, body) do
    conn |> put_resp_content_type("application/json") |> send_resp(status, Jason.encode!(body))
  end
end
