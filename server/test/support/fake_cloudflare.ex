defmodule Ket.Test.FakeCloudflare do
  @moduledoc """
  The Cloudflare API as a fake (28 §24), Bandit on port 0: the REST paths Ket reads under `/client/v4` and
  `POST /client/v4/graphql`, with Cloudflare's behaviours:

    * bearer tokens with a permission set (`put_token/3`): a missing permission answers 403 with error 10000
      "Authentication error", an unknown token 401 with 1000 "Invalid API Token"; a user token verifies at
      `/user/tokens/verify`, an account-owned one at `/accounts/{id}/tokens/verify` only;
    * the success envelope, `result_info` paging (none on destinations, whose page size parameter is `perPage`,
      5 to 50), the `Ratelimit` header and `cf-ray` on every answer;
    * `throttle/3` (429 with `retry-after`), `redirect/1` (302 to everything), `break/2` (500 for paths that match),
      `hang/2` (no answer to paths that match);
    * GraphQL Analytics: `respond/3` answers a query by its operation name, `graphql_limit/2` refuses the next ones
      as Cloudflare does over 300 queries in 5 minutes (HTTP 200 with an error).

  `calls/1` lists `%{method, path, query, body}` in order. `send_logpush/4` is the Logpush sender: it posts a gzipped
  NDJSON batch to a job's `destination_conf`, with its `header_*` parameters as request headers, as Cloudflare does.
  """
  use Boundary, check: [in: false, out: false]
  import Plug.Conn

  @permissions ~w(accounts zones destinations scripts logpush zone_logpush analytics)a

  def start do
    {:ok, agent} =
      Agent.start(fn ->
        %{
          tokens: %{},
          calls: [],
          throttle: 0,
          retry_after: 30,
          redirect: false,
          break: nil,
          hang: nil,
          graphql: %{},
          graphql_limit: 0,
          used: 0
        }
      end)

    {:ok, bandit} =
      Bandit.start_link(
        plug: {__MODULE__, agent},
        port: 0,
        ip: :loopback,
        startup_log: false,
        # a request `hang/2` holds must not hold up stop/1
        thousand_island_options: [shutdown_timeout: 100]
      )

    Process.unlink(bandit)
    {:ok, {_, port}} = ThousandIsland.listener_info(bandit)
    %{agent: agent, bandit: bandit, url: "http://127.0.0.1:#{port}/client/v4"}
  end

  def stop(%{agent: a, bandit: b}) do
    if Process.alive?(b), do: Supervisor.stop(b)
    if Process.alive?(a), do: Agent.stop(a)
    :ok
  end

  @doc "Every permission a token can have."
  def permissions, do: @permissions

  @doc """
  Registers `token`: `kind` (`:user` default, `:account`), `status` (`"active"`), `expires_on`, `accounts` and
  `zones` (`[{id, name}]`, zones `[{id, name, account_id}]`), `can` (its permissions, default all), `scripts` and
  `destinations` (rows).
  """
  def put_token(%{agent: a}, token, spec \\ %{}) do
    default = %{
      kind: :user,
      status: "active",
      expires_on: nil,
      accounts: [{"acc-1", "Shop"}],
      zones: [{"zone-1", "example.com", "acc-1"}],
      can: @permissions,
      scripts: [%{id: "shop-api"}],
      destinations: []
    }

    Agent.update(a, &put_in(&1, [:tokens, token], Map.merge(default, Map.new(spec))))
  end

  def throttle(%{agent: a}, n, seconds),
    do: Agent.update(a, &%{&1 | throttle: n, retry_after: seconds})

  def redirect(%{agent: a}), do: Agent.update(a, &%{&1 | redirect: true})
  def break(%{agent: a}, regex), do: Agent.update(a, &%{&1 | break: regex})
  def hang(%{agent: a}, regex), do: Agent.update(a, &%{&1 | hang: regex})

  @doc "Answers GraphQL operation `name` with `fun.(variables)`: the dataset's rows."
  def respond(%{agent: a}, name, fun), do: Agent.update(a, &put_in(&1, [:graphql, name], fun))

  @doc "The next `n` GraphQL queries are over the limit."
  def graphql_limit(%{agent: a}, n), do: Agent.update(a, &%{&1 | graphql_limit: n})

  @doc "The GraphQL calls so far: `[{operation name, variables}]`."
  def queries(fake) do
    for %{path: ["graphql"], body: body} <- calls(fake) do
      %{"query" => q, "variables" => vars} = Jason.decode!(body)
      {operation(q), vars}
    end
  end

  defp operation(query), do: ~r/query (\w+)/ |> Regex.run(query) |> List.wrap() |> List.last()

  def calls(%{agent: a}), do: Agent.get(a, &Enum.reverse(&1.calls))

  @doc "Posts `lines` (maps; `:validate` = the job validation upload) to `destination_conf`; `{status, body}`."
  def send_logpush(destination_conf, lines, opts \\ []) do
    uri = URI.parse(destination_conf)

    {headers, query} =
      (uri.query || "")
      |> URI.query_decoder()
      |> Enum.split_with(fn {k, _} -> String.starts_with?(k, "header_") end)

    url = URI.to_string(%{uri | query: if(query == [], do: nil, else: URI.encode_query(query))})

    ndjson =
      case lines do
        :validate -> ~s({"content":"tests"})
        rows -> Enum.map_join(rows, "\n", &Jason.encode!/1)
      end

    headers =
      [{"content-type", "application/x-ndjson"}, {"content-encoding", "gzip"}] ++
        for({"header_" <> k, v} <- headers, do: {String.downcase(k), v})

    {:ok, r} =
      Ket.Egress.request(
        "POST",
        url,
        headers,
        :zlib.gzip(ndjson),
        Keyword.merge([allow_hosts: ["127.0.0.1", "localhost"]], opts)
      )

    {r.status, r.body}
  end

  # --- plug -----------------------------------------------------------------------------------------------------------

  def init(agent), do: agent

  def call(conn, agent) do
    conn = fetch_query_params(conn)
    {:ok, body, conn} = read_body(conn)
    ["client", "v4" | path] = conn.path_info

    st =
      Agent.get_and_update(agent, fn s ->
        call = %{method: conn.method, path: path, query: conn.query_params, body: body}

        left = if path == ["graphql"], do: max(s.graphql_limit - 1, 0), else: s.graphql_limit
        s1 = %{s | calls: [call | s.calls], used: s.used + 1, throttle: max(s.throttle - 1, 0)}
        {s, %{s1 | graphql_limit: left}}
      end)

    left = 1200 - st.used - 1

    conn =
      conn
      |> put_resp_header("ratelimit", ~s("default";r=#{left};t=300))
      |> put_resp_header("cf-ray", "8f3a1c2d4e5f#{st.used}-AMS")

    if st.hang && Regex.match?(st.hang, Enum.join(path, "/")), do: Process.sleep(:infinity)

    cond do
      st.redirect ->
        conn |> put_resp_header("location", "http://127.0.0.1:1/") |> send_resp(302, "")

      st.throttle > 0 ->
        conn
        |> put_resp_header("retry-after", to_string(st.retry_after))
        |> error(
          429,
          10_429,
          "Rate limited. Please wait and consider throttling your request speed"
        )

      st.break && Regex.match?(st.break, Enum.join(path, "/")) ->
        send_resp(conn, 500, "upstream connect error")

      true ->
        authorized(conn, path, body, st)
    end
  end

  defp authorized(conn, path, body, st) do
    with ["Bearer " <> token] <- get_req_header(conn, "authorization"),
         %{} = spec <- st.tokens[token] do
      route(
        conn,
        conn.method,
        path,
        Map.merge(spec, Map.take(st, [:graphql, :graphql_limit])),
        body
      )
    else
      _ -> error(conn, 401, 1000, "Invalid API Token")
    end
  end

  defp route(conn, "GET", ["user", "tokens", "verify"], %{kind: :user} = t, _body),
    do: verify(conn, t)

  defp route(conn, "GET", ["user", "tokens", "verify"], _t, _body),
    do: error(conn, 401, 1000, "Invalid API Token")

  defp route(conn, "GET", ["accounts", id, "tokens", "verify"], %{kind: :account} = t, _body) do
    if account?(t, id), do: verify(conn, t), else: denied(conn)
  end

  defp route(conn, "GET", ["accounts"], t, _body) do
    # like Cloudflare, a token without account access gets an empty list, not an error
    rows = if :accounts in t.can, do: for({id, n} <- t.accounts, do: %{id: id, name: n}), else: []
    paged(conn, rows)
  end

  defp route(conn, "GET", ["zones"], t, _body) do
    allowed(conn, t, :zones, fn ->
      paged(conn, for({id, n, acc} <- t.zones, do: %{id: id, name: n, account: %{id: acc}}))
    end)
  end

  defp route(conn, "GET", ["zones", id], t, _body) do
    case List.keyfind(t.zones, id, 0) do
      {^id, name, acc} ->
        allowed(conn, t, :zones, fn ->
          ok(conn, %{id: id, name: name, account: %{id: acc}}, nil)
        end)

      nil ->
        denied(conn)
    end
  end

  defp route(conn, "GET", ["accounts", id, "workers", "observability", "destinations"], t, _body) do
    in_account(conn, t, id, :destinations, fn ->
      per = String.to_integer(conn.query_params["perPage"] || "20")

      if per in 5..50 do
        page = String.to_integer(conn.query_params["page"] || "1")
        rows = t.destinations |> Enum.drop((page - 1) * per) |> Enum.take(per)
        ok(conn, rows, nil)
      else
        error(conn, 400, 10_001, "perPage must be between 5 and 50")
      end
    end)
  end

  defp route(conn, "GET", ["accounts", id, "workers", "scripts"], t, _body),
    do: in_account(conn, t, id, :scripts, fn -> ok(conn, t.scripts, nil) end)

  defp route(conn, "GET", ["accounts", id, "logpush", "jobs"], t, _body),
    do: in_account(conn, t, id, :logpush, fn -> ok(conn, [], nil) end)

  defp route(conn, "GET", ["zones", id, "logpush", "jobs"], t, _body) do
    if Enum.any?(t.zones, &(elem(&1, 0) == id)),
      do: allowed(conn, t, :zone_logpush, fn -> ok(conn, [], nil) end),
      else: denied(conn)
  end

  defp route(conn, "POST", ["graphql"], %{graphql_limit: n}, _body) when n > 0 do
    refuse(conn, "limit reached, please try reduced time period or fewer queries", "budget")
  end

  defp route(conn, "POST", ["graphql"], t, body) do
    %{"query" => query, "variables" => vars} = Jason.decode!(body)
    rows = Map.get(t.graphql, operation(query), fn _ -> [%{sum: %{requests: 12}}] end)

    cond do
      :analytics not in t.can ->
        refuse(conn, "not authorized for that account", "authz")

      vars["zone"] ->
        data(conn, :zones, %{httpRequestsAdaptiveGroups: rows.(vars)})

      account?(t, vars["account"]) ->
        data(conn, :accounts, %{workersInvocationsAdaptive: rows.(vars)})

      true ->
        refuse(conn, "not authorized for that account", "authz")
    end
  end

  defp route(conn, _method, _path, _t, _body),
    do: error(conn, 404, 7003, "Could not route to the requested path")

  defp data(conn, key, answer),
    do: json(conn, 200, %{data: %{viewer: %{key => [answer]}}, errors: nil})

  defp refuse(conn, message, code) do
    json(conn, 200, %{
      data: nil,
      errors: [%{message: message, path: ["viewer"], extensions: %{code: code}}]
    })
  end

  defp verify(conn, t) do
    ok(
      conn,
      %{id: "ed17574386854bf78a67040be0a770b0", status: t.status, expires_on: t.expires_on},
      nil
    )
  end

  defp account?(t, id), do: Enum.any?(t.accounts, &(elem(&1, 0) == id))

  defp in_account(conn, t, id, permission, fun),
    do: if(account?(t, id), do: allowed(conn, t, permission, fun), else: denied(conn))

  defp allowed(conn, t, permission, fun),
    do: if(permission in t.can, do: fun.(), else: denied(conn))

  defp denied(conn), do: error(conn, 403, 10_000, "Authentication error")

  defp paged(conn, rows) do
    page = String.to_integer(conn.query_params["page"] || "1")
    per = String.to_integer(conn.query_params["per_page"] || "20")

    ok(conn, rows |> Enum.drop((page - 1) * per) |> Enum.take(per), %{
      page: page,
      per_page: per,
      total_count: length(rows),
      total_pages: div(length(rows) + per - 1, per)
    })
  end

  defp ok(conn, result, info),
    do:
      json(conn, 200, %{
        success: true,
        errors: [],
        messages: [],
        result: result,
        result_info: info
      })

  defp error(conn, status, code, message),
    do:
      json(conn, status, %{
        success: false,
        errors: [%{code: code, message: message}],
        messages: [],
        result: nil
      })

  defp json(conn, status, body),
    do:
      conn |> put_resp_content_type("application/json") |> send_resp(status, Jason.encode!(body))
end
