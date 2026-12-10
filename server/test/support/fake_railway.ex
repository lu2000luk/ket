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
    * `respond/3` answers an operation from a function of its variables (metrics and instances over time).
    * `put_answers/3` scripts the next answers of one operation (recorded sequences such as a deployment rolling
      out): each call takes the next, the last one repeats; `{:error, message}` answers a GraphQL error.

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
          handlers: %{},
          answers: %{}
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

  @doc """
  Answers operation `op` with `fun.(vars, spec)` instead of its fixture (#564: metrics and instances that change
  between calls): a data map, `{:error, message}` for a GraphQL error, or `:not_authorized`. Auth runs first.
  """
  def respond(%{agent: a}, op, fun) when is_function(fun, 2),
    do: Agent.update(a, &put_in(&1, [:handlers, op], fun))

  @doc "Answers the next calls of `op` with `answers` (data maps or `{:error, message}`) in order; the last repeats."
  def put_answers(%{agent: a}, op, [_ | _] = answers),
    do: Agent.update(a, &put_in(&1, [:answers, op], answers))

  def calls(%{agent: a}), do: Agent.get(a, &Enum.reverse(&1.calls))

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

  def call(conn, _agent), do: send_resp(conn, 404, "")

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
      op in Map.get(spec, :deny, []) ->
        not_authorized(conn)

      op == "KetMe" and spec.kind != :account ->
        not_authorized(conn)

      op == "KetProjectToken" and spec.kind != :project ->
        not_authorized(conn)

      match?({:error, _}, state.scripted) ->
        json(conn, 200, %{data: nil, errors: [%{message: elem(state.scripted, 1)}]})

      state.scripted != nil ->
        json(conn, 200, %{data: state.scripted})

      handler = state.handlers[op] ->
        handled(conn, handler.(doc["variables"] || %{}, spec))

      true ->
        fixture(conn, op, spec)
    end
  end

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
