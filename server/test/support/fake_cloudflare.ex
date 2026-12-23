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
    * Logpush jobs per account and zone (`jobs/1`, `put_job/3`): creating one uploads the test file to its
      `destination_conf` first and refuses it when that is not answered with 200, `ownership/2` makes it ask for an
      ownership challenge before, which it writes to the destination like a batch;
    * destinations are created (201), changed and deleted, and `script-settings` read and patched, on the rows of the
      token (`rows/3` reads them): a name is unique, the token's `preflight` function (`fn url, headers -> status end`)
      is Cloudflare's test request before it saves a destination, `job/4` sets a job's status and
      `deploy/4` is a `wrangler deploy`, which writes the config file's observability block over the settings;
    * a script is uploaded (`PUT`, multipart: its row then has `bindings` and `source`) and deleted; the `deployments` and
      `schedules` of its row are its deployments and Cron Triggers, `queues` of the token the account's queues;
    * Workers Logs: `telemetry/2` answers `telemetry/query`, `keys` and `values`; `zones/{id}/observability/tracing/settings`
      is read and patched in the token's `tracing`;
    * GraphQL Analytics: `respond/3` answers a query by its operation name, `graphql_limit/2` refuses the next ones
      as Cloudflare does over 300 queries in 5 minutes (HTTP 200 with an error).

  `calls/1` lists `%{method, path, query, body}` in order. `send_logpush/4` is the Logpush sender: it posts a gzipped
  NDJSON batch to a job's `destination_conf`, with its `header_*` parameters as request headers, as Cloudflare does.
  """
  use Boundary, check: [in: false, out: false]
  import Plug.Conn

  @permissions ~w(accounts zones destinations scripts logpush zone_logpush analytics queues zone_tracing)a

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
          answer: false,
          used: 0,
          jobs: [],
          next_job: 146,
          ownership: nil,
          graphql: %{},
          graphql_limit: 0,
          telemetry: fn _what, _body -> [] end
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
  `zones` (`[{id, name}]`, zones `[{id, name, account_id}]`), `can` (its permissions, default all), `scripts`,
  `destinations` and `queues` (rows), `tracing` (settings by zone id).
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
      destinations: [],
      queues: [],
      tracing: %{}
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

  @doc ~S(The stored Logpush jobs, `%{"id", "place" => "accounts/<id>" | "zones/<id>", ...}`, oldest first.)
  def jobs(%{agent: a}), do: Agent.get(a, & &1.jobs)

  @doc "Stores a job as if someone had created it in `place` (`accounts/<id>` or `zones/<id>`); its id."
  def put_job(%{agent: a}, place, job) do
    Agent.get_and_update(a, fn s ->
      id = s.next_job

      job =
        Map.merge(%{"id" => id, "place" => place, "enabled" => true, "error_message" => nil}, job)

      {id, %{s | jobs: s.jobs ++ [job], next_job: id + 1}}
    end)
  end

  @doc "Changes the stored job `id`, e.g. its `last_error`."
  def change_job(%{agent: a}, id, changes) do
    Agent.update(a, fn s ->
      %{s | jobs: Enum.map(s.jobs, &if(&1["id"] == id, do: Map.merge(&1, changes), else: &1))}
    end)
  end

  @doc "From now on a new destination needs `token` as its ownership challenge."
  def ownership(%{agent: a}, token), do: Agent.update(a, &%{&1 | ownership: token})

  @doc "The next call whose `METHOD path` matches is carried out and answered with 502; from then on `break` as in `break/2`. With `answer: true` that call is answered normally."
  def lose(%{agent: a}, regex, opts \\ []),
    do:
      Agent.update(
        a,
        &%{&1 | lose: regex, then_break: opts[:break], answer: opts[:answer] == true}
      )

  @doc """
  Answers Workers Logs with `fun.(what, body)`: the events of `"query"` (newest first), the rows of `"keys"` and
  `"values"`.
  """
  def telemetry(%{agent: a}, fun), do: Agent.update(a, &%{&1 | telemetry: fun})

  @doc "Answers GraphQL operation `name` with `fun.(variables)`: the dataset's rows, or a map of several datasets."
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
        rows -> Enum.map_join(rows, "\n", &if(opts[:raw], do: &1, else: Jason.encode!(&1)))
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
        Keyword.merge([allow_hosts: ["127.0.0.1", "localhost"]], Keyword.delete(opts, :raw))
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
      |> lost(hit?(st.lose, call) and not st.answer)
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

    s =
      if call.path == ["graphql"], do: %{s | graphql_limit: max(s.graphql_limit - 1, 0)}, else: s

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
      extra = Map.take(st, [:agent, :graphql, :graphql_limit])
      spec = Map.merge(spec, Map.merge(extra, %{fake: st, token: token}))
      route(conn, conn.method, path, spec, body)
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
      name = conn.query_params["name"]

      paged(
        conn,
        for(
          {id, n, acc} <- t.zones,
          name in [nil, n],
          do: %{id: id, name: n, account: %{id: acc}}
        )
      )
    end)
  end

  defp route(conn, "GET", ["zones", id], t, _body) do
    allowed(conn, t, :zones, fn ->
      case List.keyfind(t.zones, id, 0) do
        {id, n, acc} -> ok(conn, %{id: id, name: n, account: %{id: acc}}, nil)
        nil -> denied(conn)
      end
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
      change = Jason.decode!(b)
      [_ | _] = Map.keys(change)
      [] = Map.keys(change) -- ~w(observability tail_consumers)
      with %{"observability" => block} <- change, do: %{"enabled" => _} = block

      with_row(conn, t.scripts, name, fn row ->
        row = Map.merge(row, change)
        store(conn, t, :scripts, name, row, settings(row))
      end)
    end)
  end

  defp route(conn, "GET", ["accounts", id, "workers", "scripts"], t, _body),
    do: in_account(conn, t, id, :scripts, fn -> ok(conn, t.scripts, nil) end)

  defp route(conn, "GET", ["accounts", id, "workers", "scripts", name, what], t, _body)
       when what in ["deployments", "schedules"] do
    in_account(conn, t, id, :scripts, fn ->
      with_row(conn, t.scripts, name, &ok(conn, %{what => &1[what] || []}, nil))
    end)
  end

  defp route(conn, "PUT", ["accounts", id, "workers", "scripts", name], t, body) do
    in_account(conn, t, id, :scripts_write, fn ->
      %{"metadata" => metadata, "index.js" => source} = parts(conn, body)

      %{"main_module" => "index.js", "compatibility_date" => _, "bindings" => bindings} =
        Jason.decode!(metadata)

      row = %{"id" => name, "bindings" => bindings, "source" => source}

      upload = fn rows ->
        rows |> plain() |> Enum.reject(&named?(&1, name)) |> Enum.concat([row])
      end

      Agent.update(t.agent, &update_in(&1, [:tokens, t.token, :scripts], upload))
      ok(conn, %{id: name}, nil)
    end)
  end

  defp route(conn, "DELETE", ["accounts", id, "workers", "scripts", name], t, _body) do
    in_account(conn, t, id, :scripts_write, fn ->
      with_row(conn, t.scripts, name, fn _ -> store(conn, t, :scripts, name, nil, nil) end)
    end)
  end

  defp route(conn, "POST", ["accounts", id, "workers", "observability", "telemetry", what], t, b)
       when what in ["query", "keys", "values"] do
    in_account(conn, t, id, :destinations, fn ->
      found = t.fake.telemetry.(what, Jason.decode!(b))
      ok(conn, if(what == "query", do: %{events: %{events: found}}, else: found), nil)
    end)
  end

  defp route(conn, "GET", ["accounts", id, "queues"], t, _body),
    do: in_account(conn, t, id, :queues, fn -> paged(conn, t.queues) end)

  defp route(conn, method, ["zones", id, "observability", "tracing", "settings"], t, body)
       when method in ["GET", "PATCH"] do
    permission = if method == "GET", do: :zone_tracing, else: :zone_tracing_write

    allowed(conn, t, permission, fn ->
      default = %{
        "enabled" => false,
        "forward_context" => false,
        "propagation_policy" => "accept",
        "sampling_ratio" => 1,
        "persist" => true
      }

      change = if method == "PATCH", do: Jason.decode!(body), else: %{}
      now = default |> Map.merge(t.tracing[id] || %{}) |> Map.merge(change)
      Agent.update(t.agent, &put_in(&1, [:tokens, t.token, :tracing, id], now))
      ok(conn, now, nil)
    end)
  end

  defp route(conn, method, [scope, id, "logpush" | rest], t, body)
       when scope in ["accounts", "zones"] do
    {known?, permission} =
      if scope == "accounts",
        do: {account?(t, id), :logpush},
        else: {Enum.any?(t.zones, &(elem(&1, 0) == id)), :zone_logpush}

    body = if body != "", do: Jason.decode!(body)
    run = fn -> logpush(conn, method, rest, "#{scope}/#{id}", t.fake, body) end
    if known?, do: allowed(conn, t, permission, run), else: denied(conn)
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
        found = rows.(vars)
        found = if is_map(found), do: found, else: %{workersInvocationsAdaptive: found}
        data(conn, :accounts, found)

      true ->
        refuse(conn, "not authorized for that account", "authz")
    end
  end

  defp route(conn, _method, _path, _t, _body),
    do: error(conn, 404, 7003, "Could not route to the requested path")

  defp logpush(conn, "GET", ["jobs"], place, st, _),
    do: ok(conn, for(%{"place" => ^place} = j <- st.jobs, do: j), nil)

  defp logpush(conn, "POST", ["jobs"], place, st, job) do
    cond do
      st.ownership && job["ownership_challenge"] != st.ownership ->
        error(conn, 400, 1002, "ownership_challenge is missing or wrong for this destination")

      st.ownership == nil and elem(send_logpush(job["destination_conf"], :validate), 0) != 200 ->
        error(conn, 400, 1002, "error validating destination #{job["destination_conf"]}")

      true ->
        id = put_job(%{agent: st.agent}, place, Map.delete(job, "ownership_challenge"))
        ok(conn, Map.merge(job, %{"id" => id, "last_complete" => nil, "last_error" => nil}), nil)
    end
  end

  defp logpush(conn, "POST", ["ownership"], _place, st, %{"destination_conf" => conf}) do
    {200, _} = send_logpush(conf, [st.ownership], raw: true)
    ok(conn, %{filename: "ownership-challenge.txt", valid: true, message: ""}, nil)
  end

  defp logpush(conn, "POST", ["ownership", "validate"], _place, st, %{
         "ownership_challenge" => token
       }),
       do: ok(conn, %{valid: token == st.ownership}, nil)

  defp logpush(conn, method, ["jobs", id], place, st, body) do
    case Enum.find(st.jobs, &(&1["place"] == place and to_string(&1["id"]) == id)) do
      nil ->
        error(conn, 404, 1003, "job not found")

      job when method == "GET" ->
        ok(conn, job, nil)

      job when method == "PUT" ->
        change_job(%{agent: st.agent}, job["id"], body)
        ok(conn, Map.merge(job, body), nil)

      job when method == "DELETE" ->
        Agent.update(st.agent, &%{&1 | jobs: List.delete(&1.jobs, job)})
        ok(conn, %{id: job["id"]}, nil)
    end
  end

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

  defp settings(row),
    do: %{
      observability: row["observability"],
      tail_consumers: row["tail_consumers"],
      logpush: false,
      tags: []
    }

  # the parts of a multipart body by name
  defp parts(conn, body) do
    [type] = get_req_header(conn, "content-type")
    "multipart/form-data; boundary=" <> boundary = type

    for part <- String.split(body, "--" <> boundary),
        [head, content] <- [String.split(part, "\r\n\r\n", parts: 2)],
        [_, name] <- [Regex.run(~r/ name="([^"]+)"/, head)],
        into: %{},
        do: {name, String.replace_suffix(content, "\r\n", "")}
  end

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
