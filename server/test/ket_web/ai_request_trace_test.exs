Code.require_file("../../../bench/mock-provider/lib/ket_mock_provider.ex", __DIR__)

defmodule KetWeb.AIRequestTraceTest do
  # 13 §15.1 (#257): the owner's example as a recorded request over a real listener against bench/mock-provider: an
  # AI streaming request with a routing rule, an AI hook, a fallback attempt and a drained client abort keeps the
  # span tree of 13 §15.1 (golden), with cached and post-response markers and its links; a 10 000-chunk stream is two
  # stream spans. Shares the key cache, the AI snapshot, the hook registry and the trace tables: not async.
  use Ket.RepoCase, async: false

  alias Ket.AI.{Aliases, Catalog, Providers, RoutingRules}
  alias Ket.{Keys, Tenancy}
  alias Ket.Scripts.Bridge.Registry, as: BridgeRegistry
  alias Ket.Scripts.{Dispatch, ElixirHooks}

  @moduletag :tmp_dir

  @hook """
  defmodule Hooks do
    use Ket.Hooks

    @impl true
    def hooks, do: [{"ai.onRequest.initialPickModel", timeout_ms: 500}]

    @impl true
    def capabilities, do: []

    @impl true
    def handle("ai.onRequest.initialPickModel", _ctx, _api), do: {:ok, nil, []}
  end
  """

  setup %{tmp_dir: dir} do
    previous = Application.get_env(:ket, Ket.AI)
    storage = Application.get_env(:ket, Ket.Storage)
    Application.put_env(:ket, Ket.AI, allow_hosts: ["127.0.0.1"], keepalive_ms: 50)
    Application.put_env(:ket, Ket.Storage, root: Path.join(dir, "objects"))
    Catalog.invalidate()

    ref = :telemetry_test.attach_event_handlers(self(), [[:ket, :trace, :kept]])

    on_exit(fn ->
      :telemetry.detach(ref)
      Catalog.invalidate()

      if previous,
        do: Application.put_env(:ket, Ket.AI, previous),
        else: Application.delete_env(:ket, Ket.AI)

      if storage,
        do: Application.put_env(:ket, Ket.Storage, storage),
        else: Application.delete_env(:ket, Ket.Storage)
    end)

    mock = start_supervised!({KetMock.Provider, notify: self()})
    up = "http://127.0.0.1:#{KetMock.Provider.port(mock)}"

    {:ok, org} = Tenancy.create_org(%{slug: "acme", name: "Acme"})
    {:ok, prj} = Tenancy.create_project(%{org_id: org.id, slug: "app", name: "App"})

    {:ok, env} =
      Tenancy.create_environment(%{
        project_id: prj.id,
        slug: "prod",
        name: "P",
        kind: :production
      })

    {:ok, sk, _} = Keys.issue(%{kind: :sk, org_id: org.id, env_id: env.id, name: "sk"})
    target = %{org_id: org.id, project_id: prj.id}

    providers =
      for {slug, type, base} <- [
            {"oai", :openai, up <> "/v1"},
            {"or", :openrouter, up <> "/api/v1"}
          ],
          into: %{} do
        {:ok, %{row: row}} =
          Providers.create(
            target,
            %{slug: slug, api_type: type, base_url: base, api_key: "k"},
            "t"
          )

        {slug, row.id}
      end

    bandit =
      start_supervised!(
        {Bandit,
         plug: KetWeb.PathDispatch,
         port: 0,
         ip: :loopback,
         startup_log: false,
         thousand_island_options: [shutdown_timeout: 100]}
      )

    {:ok, {_, port}} = ThousandIsland.listener_info(bandit)
    %{org: org, prj: prj, env: env.id, sk: sk, port: port, providers: providers, target: target}
  end

  # --- helpers ------------------------------------------------------------------------------------------------------

  defp alias!(c, slug, targets) do
    {:ok, _} = Aliases.create(c.prj.id, %{slug: slug})

    targets =
      for {p, m, x} <- targets,
          do: Map.merge(%{provider_id: c.providers[p], upstream_model: m}, x)

    {:ok, _} = Aliases.set_targets(c.env, slug, %{targets: targets})
  end

  defp hook!(c) do
    if :ets.whereis(:ket_bridge_calls) == :undefined, do: start_supervised!(BridgeRegistry)
    start_supervised!({Dispatch, workerd_procs: 1, scripts_max_inflight: 1})

    {:ok, v} =
      ElixirHooks.create(c.target, %{slug: "keep-pick", files: %{"hooks.ex" => @hook}}, "mem_t")

    {:ok, _} = ElixirHooks.load(c.prj.id, v.id)
    {:ok, hooks} = ElixirHooks.handlers(v.id, %{deployment_id: "dpl_trace"}, script: "keep-pick")

    :ok =
      Dispatch.install(c.env, %{version: 1, project_id: c.prj.id, org_id: c.org.id, hooks: hooks})
  end

  # a streamed chat the client drops once content arrived (13 §15.1: the drained rest is post-response work)
  defp abort_midway(c, model) do
    {:ok, sock} = :gen_tcp.connect(~c"127.0.0.1", c.port, [:binary, active: false])
    body = JSON.encode!(%{model: model, stream: true, messages: [%{role: "user", content: "hi"}]})

    head =
      Enum.map_join(
        [
          {"authorization", "Bearer " <> c.sk},
          {"content-type", "application/json"},
          {"ket-on-client-abort", "drain"},
          {"ket-trace", "force"}
        ],
        fn {k, v} -> "#{k}: #{v}\r\n" end
      )

    :ok =
      :gen_tcp.send(
        sock,
        "POST /ai/v1/chat/completions HTTP/1.1\r\nhost: x\r\ncontent-length: #{byte_size(body)}\r\n" <>
          head <> "\r\n" <> body
      )

    wait_for_content(sock, "")
    :gen_tcp.close(sock)
  end

  defp wait_for_content(sock, buf) do
    {:ok, data} = :gen_tcp.recv(sock, 0, 5_000)
    buf = buf <> data
    unless buf =~ "tok ", do: wait_for_content(sock, buf)
  end

  defp stream(c, model) do
    {:ok, conn} = Mint.HTTP.connect(:http, "127.0.0.1", c.port, mode: :passive)

    {:ok, conn, ref} =
      Mint.HTTP.request(
        conn,
        "POST",
        "/ai/v1/chat/completions",
        [
          {"content-type", "application/json"},
          {"authorization", "Bearer " <> c.sk},
          {"ket-trace", "force"}
        ],
        JSON.encode!(%{model: model, stream: true, messages: [%{role: "user", content: "hi"}]})
      )

    drain(conn, ref)
  end

  defp drain(conn, ref) do
    {:ok, conn, responses} = Mint.HTTP.recv(conn, 0, 20_000)

    if Enum.any?(responses, &match?({:done, ^ref}, &1)),
      do: Mint.HTTP.close(conn),
      else: drain(conn, ref)
  end

  defp kept do
    assert_receive {[:ket, :trace, :kept], _, _, %{trace: trace}}, 20_000
    trace
  end

  # the span-name tree: children by start, app-DB queries left out (their number is not the pipeline's shape)
  defp tree(trace) do
    spans = Enum.reject(trace.spans, &(&1.name == "db.query"))
    by_parent = Enum.group_by(spans, & &1.parent)
    [root | _] = trace.spans
    {root.name, children(by_parent, root.id)}
  end

  defp children(by_parent, id) do
    by_parent
    |> Map.get(id, [])
    |> Enum.sort_by(& &1.start)
    |> Enum.map(&{&1.name, children(by_parent, &1.id)})
  end

  defp names({name, kids}), do: [name | Enum.flat_map(kids, &names/1)]
  defp child_names({_, kids}), do: Enum.map(kids, &elem(&1, 0))
  defp find({name, _} = node, name), do: node

  defp find({_, kids}, name) do
    Enum.find_value(kids, fn k -> find(k, name) end)
  end

  defp span(trace, name), do: Enum.find(trace.spans, &(&1.name == name))

  # --- the owner's example ------------------------------------------------------------------------------------------

  test "an AI stream with a routing rule, a hook, a fallback and a drained abort records the 13 §15.1 tree",
       c do
    alias!(c, "smart", [
      {"oai", "bad;status=503", %{priority: 0}},
      {"or", "m;chunks=40;chunk_ms=20", %{priority: 1}}
    ])

    {:ok, _} =
      RoutingRules.create(c.env, %{
        name: "streams",
        when: "request.stream",
        then: %{params: %{temperature: 0.2}}
      })

    hook!(c)
    abort_midway(c, "smart")
    trace = kept()
    t = tree(trace)

    # golden: the request's top level and the handler's pipeline
    assert {"POST /ai/v1/chat/completions",
            [
              {"ket.route", []},
              {"ai.auth", _},
              {"ai.handle", _},
              {"trace.decide", []}
            ]} = t

    assert child_names(find(t, "ai.handle")) == [
             "ai.parse",
             "ai.route",
             "ai.budgets",
             "ai.credentials",
             "ai.upstream",
             "ai.credentials",
             "ai.upstream",
             "ai.cleanup"
           ]

    route = find(t, "ai.route")

    assert child_names(route) == [
             "ai.hooks.check",
             "ai.route.resolve",
             "ai.route.rules",
             "ai.route.conversation",
             "ai.route.hook",
             "ai.route.targets"
           ]

    assert child_names(find(route, "ai.route.rules")) == ["kex.compile", "kex.vars", "kex.eval"]

    hook = "script keep-pick ai.onRequest.initialPickModel"
    assert child_names(find(route, "ai.route.hook")) == ["script.resolve", hook]
    assert "script.result" in names(find(t, hook))

    # the failed first attempt ends before the second starts; the second streams, forwards and drains
    upstreams = Enum.filter(trace.spans, &(&1.name == "ai.upstream"))

    assert [%{status: :error} = first, %{status: :ok} = second] =
             Enum.sort_by(upstreams, & &1.start)

    assert first.end <= second.start
    assert first.kind == :client
    second_kids = trace.spans |> Enum.filter(&(&1.parent == second.id)) |> Enum.map(& &1.name)

    for name <- ~w(net.connect http.send http.ttfb ai.stream ai.forward ai.drain ai.observe),
        do:
          assert(
            name in second_kids,
            "#{name} not under the second attempt: #{inspect(second_kids)}"
          )

    # markers: the drained rest, the observation and the cleanup are post-response; the KEX came compiled
    for name <- ~w(ai.drain ai.observe ai.cleanup),
        do: assert(span(trace, name).attrs["ket.phase"] == "post_response", name)

    assert span(trace, "kex.compile").attrs["ket.cached"] == true
    assert span(trace, "ai.stream").attrs["ket.aggregate.count"] >= 1
    assert span(trace, "ai.stream").attrs["ket.bytes"] > 0
    [root | _] = trace.spans
    assert Enum.any?(root.events, &(&1.name == "response.end"))
    assert trace.vars["response.client_aborted"] == true
    assert "kex" in trace.vars["cache.hits"]
    assert trace.vars["ai.provider"] == "or"
    assert trace.vars["scripts.count"] >= 1

    # links (13 §15.5): the AI request record and the hook's invocation
    assert span(trace, "ai.handle").attrs["ket.link.kind"] == "ai_request"
    assert "air_" <> _ = span(trace, "ai.handle").attrs["ket.link.id"]

    assert %{"ket.link.kind" => "script_invocation", "ket.link.id" => "inv_" <> _} =
             span(trace, hook).attrs

    assert Enum.any?(trace.links, &String.starts_with?(&1, "ai_request:air_"))
    assert Enum.any?(trace.links, &String.starts_with?(&1, "script_invocation:inv_"))

    # the provider saw the attempt's span as its parent (13 §12.2)
    assert_receive {:mock_request, %{headers: h1}}, 5_000
    assert_receive {:mock_request, %{headers: h2}}, 5_000
    tps = for h <- [h1, h2], {"traceparent", v} <- h, do: v
    hex = Base.encode16(trace.trace_id, case: :lower)
    assert [_, _] = tps
    assert Enum.all?(tps, &String.starts_with?(&1, "00-" <> hex <> "-"))
  end

  test "a 10 000-chunk stream is two stream spans (13 §15.3)", c do
    {:ok, _} = Providers.set_direct(c.env, c.providers["oai"], "gpt;chunks=10000", true, :cancel)
    stream(c, "oai/gpt;chunks=10000")
    trace = kept()

    assert [stream] = Enum.filter(trace.spans, &(&1.name == "ai.stream"))
    assert [forward] = Enum.filter(trace.spans, &(&1.name == "ai.forward"))
    assert stream.attrs["ket.aggregate.count"] >= 1
    assert forward.attrs["ket.aggregate.count"] >= 1
    assert trace.span_count < 64
  end
end
