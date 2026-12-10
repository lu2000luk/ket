defmodule Ket.Test.FakeRailway do
  @moduledoc """
  The Railway public GraphQL API as a fake (27 §25), Bandit on port 0: `POST /graphql/v2` answers Ket's operations
  by `operationName` from the fixtures in `test/fixtures/railway/` (`{{project_id}}`-style placeholders filled from
  the token), with Railway's behaviours:

    * auth per token kind (`put_token/3`): a project token is accepted only in `Project-Access-Token`, workspace and
      account tokens only as `Authorization: Bearer`; a workspace token gets "Not Authorized" for `me`; a revoked or
      unknown token gets "Not Authorized" for everything; `deny` lists operations the token may not run;
    * the rate-limit headers on every answer (`X-RateLimit-Limit`, `-Remaining` counting down, `-Reset`);
      `throttle/3` answers 429 with `Retry-After` to the next n requests;
    * `KetSchemaFingerprint` introspection from the snapshot `priv/railway/schema.json`; `drift/2` removes a field;
    * `redirect/1` answers 302 to everything (the client must not follow);
    * `put_answers/3` scripts the next answers of one operation (recorded sequences such as a deployment rolling
      out): each call takes the next, the last one repeats; `{:error, message}` answers a GraphQL error;
    * `respond/3` answers an operation from a function of its variables (metrics and instances over time);
    * Railway's OAuth server (#574): `GET /oauth/.well-known/openid-configuration` and `POST /oauth/token`
      (client secret basic from `oauth_client/3`; the `authorization_code` grant for a code registered with
      `oauth_code/4` and its PKCE S256 challenge, the `refresh_token` grant rotating the refresh token); each grant
      registers its access token as an account token of the code's spec, lasting one hour.

  `calls/1` lists `%{op, auth: :project | :bearer | nil, vars}` in order; `headers/1` the auth header names seen.
  """
  use Boundary, check: [in: false, out: false]
  import Plug.Conn
  alias Ket.Railway.GQL

  @fixtures Path.expand("../fixtures/railway", __DIR__)

  def start(opts \\ []) do
    {:ok, agent} =
      Agent.start(fn ->
        %{
          tokens: %{},
          calls: [],
          limit: Keyword.get(opts, :limit, 1000),
          used: 0,
          throttle: 0,
          retry_after: 30,
          drift: nil,
          redirect: false,
          answers: %{},
          handlers: %{},
          oauth: %{client: nil, codes: %{}, refresh: %{}}
        }
      end)

    {:ok, bandit} =
      Bandit.start_link(plug: {__MODULE__, agent}, port: 0, ip: :loopback, startup_log: false)

    Process.unlink(bandit)
    {:ok, {_, port}} = ThousandIsland.listener_info(bandit)
    %{agent: agent, bandit: bandit, url: "http://127.0.0.1:#{port}/graphql/v2"}
  end

  def stop(%{agent: a, bandit: b}) do
    if Process.alive?(b), do: Supervisor.stop(b)
    if Process.alive?(a), do: Agent.stop(a)
    :ok
  end

  @doc """
  Registers `token`: `kind` (`:project`, `:workspace`, `:account`, `:revoked`), `project_id`, `environment_id`,
  `workspace_id`, `deny` (operation names answered "Not Authorized").
  """
  def put_token(%{agent: a}, token, spec),
    do: Agent.update(a, &put_in(&1, [:tokens, token], Map.new(spec)))

  @doc "The next `n` requests answer 429 with `Retry-After: seconds`."
  def throttle(%{agent: a}, n, seconds),
    do: Agent.update(a, &%{&1 | throttle: n, retry_after: seconds})

  @doc "Removes `{type, field}` from the introspection answers (a schema drift)."
  def drift(%{agent: a}, type_field), do: Agent.update(a, &%{&1 | drift: type_field})

  def redirect(%{agent: a}), do: Agent.update(a, &%{&1 | redirect: true})

  @doc "Answers the next calls of `op` with `answers` (data maps or `{:error, message}`) in order; the last repeats."
  def put_answers(%{agent: a}, op, [_ | _] = answers),
    do: Agent.update(a, &put_in(&1, [:answers, op], answers))

  @doc """
  Answers operation `op` with `fun.(vars, spec)` instead of its fixture (#564: metrics and instances that change
  between calls): a data map, `{:error, message}` for a GraphQL error, or `:not_authorized`. Auth runs first.
  """
  def respond(%{agent: a}, op, fun) when is_function(fun, 2),
    do: Agent.update(a, &put_in(&1, [:handlers, op], fun))

  def calls(%{agent: a}), do: Agent.get(a, &Enum.reverse(&1.calls))

  @doc "The OAuth app the token endpoint accepts."
  def oauth_client(%{agent: a}, id, secret),
    do: Agent.update(a, &put_in(&1, [:oauth, :client], {id, secret}))

  @doc """
  Registers authorization code `code` for PKCE `challenge` (the `code_challenge` of the authorization URL): its
  exchange issues an account token with `spec` (as `put_token/3`).
  """
  def oauth_code(%{agent: a}, code, challenge, spec),
    do:
      Agent.update(
        a,
        &put_in(&1, [:oauth, :codes, code], %{challenge: challenge, spec: Map.new(spec)})
      )

  @doc "The token requests seen: `%{grant_type, ...form}` in order."
  def oauth_requests(%{agent: a}),
    do: Agent.get(a, &Enum.reverse(Map.get(&1, :oauth_requests, [])))

  # --- plug ---------------------------------------------------------------------------------------------------------

  def init(agent), do: agent

  def call(%{method: "POST", path_info: ["graphql", "v2"]} = conn, agent) do
    {:ok, body, conn} = read_body(conn)
    doc = Jason.decode!(body)
    op = doc["operationName"]
    {auth, token} = auth(conn)

    state =
      Agent.get_and_update(agent, fn s ->
        s = %{
          s
          | calls: [%{op: op, auth: auth, vars: doc["variables"]} | s.calls],
            used: s.used + 1
        }

        {s, %{s | throttle: max(s.throttle - 1, 0)}}
      end)

    conn = rate_headers(conn, state)
    state = Map.put(state, :scripted, next_answer(agent, op))

    cond do
      state.redirect ->
        conn |> put_resp_header("location", "https://evil.example/graphql") |> send_resp(302, "")

      state.throttle > 0 ->
        conn
        |> put_resp_header("retry-after", Integer.to_string(state.retry_after))
        |> json(429, %{errors: [%{message: "Rate limit exceeded"}]})

      true ->
        answer(conn, op, doc, token_spec(state, auth, token), state)
    end
  end

  def call(
        %{method: "GET", path_info: ["oauth", ".well-known", "openid-configuration"]} = conn,
        _agent
      ) do
    base = "http://#{conn.host}:#{conn.port}"

    json(conn, 200, %{
      issuer: base,
      authorization_endpoint: base <> "/oauth/auth",
      token_endpoint: base <> "/oauth/token",
      code_challenge_methods_supported: ["S256"]
    })
  end

  def call(%{method: "POST", path_info: ["oauth", "token"]} = conn, agent) do
    {:ok, body, conn} = read_body(conn)
    form = URI.decode_query(body)
    Agent.update(agent, &Map.update(&1, :oauth_requests, [form], fn l -> [form | l] end))
    client = Agent.get(agent, & &1.oauth.client)

    with :ok <- client_ok(conn, client),
         {:ok, spec, agent_update} <- grant(agent, form) do
      access = "oat-" <> Base.url_encode64(:crypto.strong_rand_bytes(12), padding: false)
      refresh = "ort-" <> Base.url_encode64(:crypto.strong_rand_bytes(12), padding: false)

      Agent.update(agent, fn s ->
        s
        |> agent_update.()
        |> put_in([:tokens, access], Map.put(spec, :kind, :account))
        |> put_in([:oauth, :refresh, refresh], spec)
      end)

      json(conn, 200, %{
        access_token: access,
        token_type: "Bearer",
        expires_in: 3600,
        refresh_token: refresh,
        id_token: "fake.id.token"
      })
    else
      {:error, status, error} -> json(conn, status, %{error: error})
    end
  end

  def call(conn, _agent), do: send_resp(conn, 404, "")

  defp client_ok(conn, {id, secret}) do
    if get_req_header(conn, "authorization") == ["Basic " <> Base.encode64("#{id}:#{secret}")],
      do: :ok,
      else: {:error, 401, "invalid_client"}
  end

  defp client_ok(_conn, nil), do: {:error, 401, "invalid_client"}

  defp grant(agent, %{"grant_type" => "authorization_code", "code" => code, "code_verifier" => v}) do
    case Agent.get(agent, & &1.oauth.codes[code]) do
      %{challenge: c, spec: spec} ->
        pkce(code, v, c, spec)

      nil ->
        {:error, 400, "invalid_grant"}
    end
  end

  defp grant(agent, %{"grant_type" => "refresh_token", "refresh_token" => rt}) do
    case Agent.get(agent, & &1.oauth.refresh[rt]) do
      %{} = spec -> {:ok, spec, &update_in(&1, [:oauth, :refresh], fn m -> Map.delete(m, rt) end)}
      nil -> {:error, 400, "invalid_grant"}
    end
  end

  defp grant(_agent, _form), do: {:error, 400, "unsupported_grant_type"}

  defp pkce(code, verifier, challenge, spec) do
    if Base.url_encode64(:crypto.hash(:sha256, verifier), padding: false) == challenge,
      do: {:ok, spec, &update_in(&1, [:oauth, :codes], fn m -> Map.delete(m, code) end)},
      else: {:error, 400, "invalid_grant"}
  end

  defp next_answer(agent, op) do
    Agent.get_and_update(agent, fn s ->
      case s.answers[op] do
        [one] -> {one, s}
        [h | t] -> {h, put_in(s, [:answers, op], t)}
        _ -> {nil, s}
      end
    end)
  end

  defp auth(conn) do
    case {get_req_header(conn, "project-access-token"), get_req_header(conn, "authorization")} do
      {[t | _], _} -> {:project, t}
      {_, ["Bearer " <> t | _]} -> {:bearer, t}
      _ -> {nil, nil}
    end
  end

  defp token_spec(state, auth, token) do
    case state.tokens[token] do
      %{kind: :project} = s when auth == :project -> s
      %{kind: k} = s when k in [:workspace, :account] and auth == :bearer -> s
      _ -> nil
    end
  end

  defp rate_headers(conn, state) do
    conn
    |> put_resp_header("x-ratelimit-limit", Integer.to_string(state.limit))
    |> put_resp_header(
      "x-ratelimit-remaining",
      Integer.to_string(max(state.limit - state.used, 0))
    )
    |> put_resp_header(
      "x-ratelimit-reset",
      Integer.to_string(div(System.system_time(:second), 3600) * 3600 + 3600)
    )
  end

  defp answer(conn, "KetSchemaFingerprint", doc, _spec, state),
    do: introspect(conn, doc["query"], state.drift)

  defp answer(conn, _op, _doc, nil, _state), do: not_authorized(conn)

  defp answer(conn, op, doc, spec, state) do
    cond do
      denied?(op, spec) -> not_authorized(conn)
      state.scripted != nil -> handled(conn, state.scripted)
      handler = state.handlers[op] -> handled(conn, handler.(doc["variables"] || %{}, spec))
      true -> fixture(conn, op, spec)
    end
  end

  defp denied?(op, spec),
    do:
      op in Map.get(spec, :deny, []) or (op == "KetMe" and spec.kind != :account) or
        (op == "KetProjectToken" and spec.kind != :project)

  defp handled(conn, :not_authorized), do: not_authorized(conn)

  defp handled(conn, {:error, message}),
    do: json(conn, 200, %{data: nil, errors: [%{message: message}]})

  defp handled(conn, data), do: json(conn, 200, %{data: data})

  defp fixture(conn, op, spec) do
    path = Path.join(@fixtures, "#{op}.json")

    if File.exists?(path) do
      text =
        Enum.reduce(
          [:project_id, :environment_id, :workspace_id, :service_id],
          File.read!(path),
          fn k, t ->
            String.replace(t, "{{#{k}}}", to_string(Map.get(spec, k, "")))
          end
        )

      json(conn, 200, %{data: Jason.decode!(text)})
    else
      json(conn, 200, %{errors: [%{message: "Cannot query #{op}"}]})
    end
  end

  # `t0: __type(name: "X")` aliases answered from the snapshot, back in introspection form
  defp introspect(conn, query, drift) do
    types = GQL.schema()["types"]

    data =
      for [alias, name] <-
            Regex.scan(~r/(t\d+): __type\(name: "([A-Za-z_0-9]+)"\)/, query,
              capture: :all_but_first
            ),
          into: %{} do
        {alias, type_json(name, types[name], drift)}
      end

    json(conn, 200, %{data: data})
  end

  defp type_json(_name, nil, _drift), do: nil

  defp type_json(name, t, drift) do
    fields =
      for {f, %{"type" => ty, "args" => args}} <- t["fields"] || %{}, drift != {name, f} do
        %{name: f, type: ref(ty), args: for({a, at} <- args, do: %{name: a, type: ref(at)})}
      end

    %{
      name: name,
      kind: t["kind"],
      fields: if(t["fields"], do: fields),
      inputFields:
        if(t["inputFields"], do: for({f, ty} <- t["inputFields"], do: %{name: f, type: ref(ty)})),
      enumValues: if(t["enumValues"], do: for(v <- t["enumValues"], do: %{name: v}))
    }
  end

  defp ref(t) do
    cond do
      String.ends_with?(t, "!") ->
        %{kind: "NON_NULL", name: nil, ofType: ref(String.trim_trailing(t, "!"))}

      String.starts_with?(t, "[") ->
        %{kind: "LIST", name: nil, ofType: ref(String.slice(t, 1..-2//1))}

      true ->
        %{kind: "SCALAR", name: t, ofType: nil}
    end
  end

  defp not_authorized(conn),
    do: json(conn, 200, %{data: nil, errors: [%{message: "Not Authorized"}]})

  defp json(conn, status, body) do
    conn |> put_resp_content_type("application/json") |> send_resp(status, Jason.encode!(body))
  end
end
