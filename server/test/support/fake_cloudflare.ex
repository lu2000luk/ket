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
      `hang/2` (no answer to paths that match), `lose/3` (one call that matches is carried out, but answers 502);
    * destinations are created (201), changed and deleted, and `script-settings` read and patched, on the rows of the
      token (`rows/3` reads them): a name is unique, the token's `preflight` function (`fn url, headers -> status end`)
      is Cloudflare's test request before it saves a destination, `job/4` sets a job's status and
      `deploy/4` is a `wrangler deploy`, which writes the config file's observability block over the settings.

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
          lose: nil,
          then_break: nil,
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

  @doc "The `destinations` or `scripts` of `token` as they are now (string keys)."
  def rows(%{agent: a}, token, kind), do: Agent.get(a, &plain(&1.tokens[token][kind]))

  @doc "Changes the row `ref` (a destination's name, a script's id) of `token` with `fun`; nil deletes it."
  def update_row(%{agent: a}, token, kind, ref, fun),
    do: Agent.update(a, &put_row(&1, token, kind, ref, fun))

  @doc "Cloudflare's side of a destination: `status` has `last_complete`, `last_error`, `error_message`."
  def job(fake, token, name, status),
    do:
      update_row(fake, token, :destinations, name, fn d ->
        put_in(d["configuration"]["jobStatus"], plain(status))
      end)

  @doc "`wrangler deploy` of `script` with the `observability` of its config file (nil: it has none)."
  def deploy(fake, token, script, observability),
    do:
      update_row(fake, token, :scripts, script, fn s ->
        Map.merge(s, %{
          "observability" => plain(observability || %{enabled: false}),
          "modified_on" => DateTime.to_iso8601(DateTime.utc_now()),
          "last_deployed_from" => "wrangler"
        })
      end)

  defp plain(term), do: term |> Jason.encode!() |> Jason.decode!()

  defp put_row(st, token, kind, ref, fun) do
    change = &if(named?(&1, ref), do: List.wrap(fun.(&1)), else: [&1])
    update_in(st, [:tokens, token, kind], &(&1 |> plain() |> Enum.flat_map(change)))
  end

  defp named?(row, ref), do: ref in [row["id"], row["slug"], row["name"]]

  def throttle(%{agent: a}, n, seconds),
    do: Agent.update(a, &%{&1 | throttle: n, retry_after: seconds})

  def redirect(%{agent: a}), do: Agent.update(a, &%{&1 | redirect: true})
  def break(%{agent: a}, regex), do: Agent.update(a, &%{&1 | break: regex})
  def hang(%{agent: a}, regex), do: Agent.update(a, &%{&1 | hang: regex})

  @doc "The next call whose `METHOD path` matches is carried out and answered with 502; from then on `break` as in `break/2`."
  def lose(%{agent: a}, regex, opts \\ []),
    do: Agent.update(a, &%{&1 | lose: regex, then_break: opts[:break]})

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

    call = %{method: conn.method, path: path, query: conn.query_params, body: body}
    st = Agent.get_and_update(agent, &{&1, noted(&1, call)})
    left = 1200 - st.used - 1

    conn =
      conn
      |> lost(hit?(st.lose, call))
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
        authorized(conn, path, body, Map.put(st, :agent, agent))
    end
  end

  defp noted(s, call) do
    s = %{s | calls: [call | s.calls], used: s.used + 1, throttle: max(s.throttle - 1, 0)}

    if hit?(s.lose, call),
      do: %{s | lose: nil, then_break: nil, break: s.then_break || s.break},
      else: s
  end

  defp hit?(regex, call),
    do: regex != nil and Regex.match?(regex, "#{call.method} #{Enum.join(call.path, "/")}")

  defp lost(conn, true),
    do: register_before_send(conn, &%{&1 | status: 502, resp_body: "bad gateway"})

  defp lost(conn, false), do: conn

  defp authorized(conn, path, body, st) do
    with ["Bearer " <> token] <- get_req_header(conn, "authorization"),
         %{} = spec <- st.tokens[token] do
      route(conn, conn.method, path, Map.merge(spec, %{agent: st.agent, token: token}), body)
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

  defp route(conn, "POST", ["accounts", id, "workers", "observability", "destinations"], t, body) do
    in_account(conn, t, id, :destinations_write, fn ->
      %{"name" => name, "enabled" => _, "configuration" => config} = Jason.decode!(body)
      %{"type" => "logpush", "logpushDataset" => "opentelemetry-" <> _} = config

      create = fn -> created(conn, t, name, config) end

      cond do
        not Regex.match?(~r/\A[a-z0-9][a-z0-9-]*[a-z0-9]\z/, name) ->
          bad(conn, "name has an unsupported format")

        Enum.any?(plain(t.destinations), &named?(&1, name)) ->
          bad(conn, "a destination with this name exists")

        true ->
          tested(conn, t, config, create)
      end
    end)
  end

  defp route(
         conn,
         "PATCH",
         ["accounts", id, "workers", "observability", "destinations", slug],
         t,
         body
       ) do
    in_account(conn, t, id, :destinations_write, fn ->
      change = Jason.decode!(body)
      with_row(conn, t.destinations, slug, &patch(conn, t, slug, patched(&1, change), change))
    end)
  end

  defp route(
         conn,
         "DELETE",
         ["accounts", id, "workers", "observability", "destinations", slug],
         t,
         _body
       ) do
    in_account(conn, t, id, :destinations_write, fn ->
      with_row(conn, t.destinations, slug, fn row ->
        store(conn, t, :destinations, slug, nil, row)
      end)
    end)
  end

  defp route(conn, "GET", ["accounts", id, "workers", "scripts", name, "script-settings"], t, _) do
    in_account(conn, t, id, :scripts, fn ->
      with_row(conn, t.scripts, name, &ok(conn, settings(&1), nil))
    end)
  end

  defp route(conn, "PATCH", ["accounts", id, "workers", "scripts", name, "script-settings"], t, b) do
    in_account(conn, t, id, :scripts_write, fn ->
      %{"observability" => %{"enabled" => _} = block} = Jason.decode!(b)

      with_row(conn, t.scripts, name, fn row ->
        row = Map.put(row, "observability", block)
        store(conn, t, :scripts, name, row, settings(row))
      end)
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

  defp route(conn, "POST", ["graphql"], t, body) do
    %{"query" => _, "variables" => %{"account" => account}} = Jason.decode!(body)

    if :analytics in t.can and account?(t, account) do
      json(conn, 200, %{
        data: %{
          viewer: %{accounts: [%{workersInvocationsAdaptive: [%{sum: %{requests: 12}}]}]}
        },
        errors: nil
      })
    else
      json(conn, 200, %{
        data: nil,
        errors: [
          %{
            message: "not authorized for that account",
            path: ["viewer", "accounts", 0],
            extensions: %{code: "authz"}
          }
        ]
      })
    end
  end

  defp route(conn, _method, _path, _t, _body),
    do: error(conn, 404, 7003, "Could not route to the requested path")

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

  defp patch(conn, t, slug, row, %{"configuration" => %{"type" => "logpush"} = config}),
    do: tested(conn, t, config, fn -> store(conn, t, :destinations, slug, row, row) end)

  defp patched(row, %{"enabled" => enabled, "configuration" => %{"url" => url} = config}) do
    old = row["configuration"]
    kept = if config["replaceHeaders"], do: %{}, else: old["headers"]
    new = Map.merge(old, %{"url" => url, "headers" => Map.merge(kept, config["headers"])})
    Map.merge(row, %{"enabled" => enabled, "configuration" => new})
  end

  defp created(conn, t, name, config) do
    row = %{
      slug: name,
      name: name,
      enabled: true,
      scripts: [],
      configuration: Map.put(config, "jobStatus", %{})
    }

    add = &update_in(&1, [:tokens, t.token, :destinations], fn rows -> rows ++ [row] end)
    Agent.update(t.agent, add)
    json(conn, 201, %{success: true, errors: [], messages: [], result: row})
  end

  # `cannot` takes single permissions away, also the writes: `can` has none of those
  defp allowed(conn, t, permission, fun) do
    read =
      permission
      |> to_string()
      |> String.replace_suffix("_write", "")
      |> String.to_existing_atom()

    ok? = read in t.can and permission not in Map.get(t, :cannot, [])
    if ok?, do: fun.(), else: denied(conn)
  end

  defp settings(row), do: %{observability: row["observability"], logpush: false, tags: []}

  defp with_row(conn, rows, ref, fun) do
    case Enum.find(plain(rows), &named?(&1, ref)) do
      nil -> error(conn, 404, 10_007, "This does not exist on your account.")
      row -> fun.(row)
    end
  end

  defp store(conn, t, kind, ref, row, answer) do
    Agent.update(t.agent, &put_row(&1, t.token, kind, ref, fn _ -> row end))
    ok(conn, answer, nil)
  end

  defp tested(conn, t, config, fun) do
    status = if test = t[:preflight], do: test.(config["url"], config["headers"]), else: 200

    if status in 200..299,
      do: fun.(),
      else: bad(conn, "the destination answered #{status} to the test request")
  end

  # Workers Observability's errors: no code, and the reason in `detail`
  defp bad(conn, detail),
    do:
      json(conn, 400, %{
        success: false,
        errors: [%{message: "Bad Request", detail: detail}],
        messages: [],
        result: nil
      })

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
