defmodule Ket.TracesTest do
  # 13 §16: settings (env and instance, defaults, compile errors with positions, cache), the head pre-filter and
  # record_ratio, and the tail decision in its documented order. Shares the node's trace tables: not async.
  use Ket.RepoCase, async: false

  alias Ket.{Error, Tenancy, Traces}
  alias Ket.Traces.{Decide, Settings}

  setup do
    {:ok, org} = Tenancy.create_org(%{slug: "acme", name: "Acme"})
    {:ok, prj} = Tenancy.create_project(%{org_id: org.id, slug: "app", name: "App"})

    {:ok, prod} =
      Tenancy.create_environment(%{
        project_id: prj.id,
        slug: "prod",
        name: "P",
        kind: :production
      })

    {:ok, dev} =
      Tenancy.create_environment(%{
        project_id: prj.id,
        slug: "dev",
        name: "D",
        kind: :development
      })

    Settings.invalidate("instance")
    %{prod: prod, dev: dev, prj: prj}
  end

  # a unique budget/breaker key per test: the node's tables are shared
  defp settings(extra \\ %{}) do
    Map.merge(
      %{
        key: "t#{System.unique_integer([:positive])}",
        enabled: true,
        percent: 100.0,
        expr: nil,
        expression: "",
        always_keep_errors: true,
        slow_ms: nil,
        max_per_s: 1000
      },
      extra
    )
  end

  defp trace(vars, extra \\ %{}) do
    Map.merge(
      %{
        trace_id: <<0::64, 1::64>>,
        request_id: "req_x",
        recording: :full,
        head: nil,
        error_count: 0,
        vars: Map.merge(%{"response.status" => 200, "auth.kind" => "none"}, vars)
      },
      extra
    )
  end

  defp expr(src) do
    {:ok, {kir, head}} = Settings.load_expression(src)
    %{expr: kir, head: head, expression: src}
  end

  describe "settings" do
    test "defaults per scope: 5 % on production, 100 % elsewhere, 0 % for the instance set", c do
      assert Settings.view(c.prod).settings["percent"] == 5.0
      assert Settings.view(c.dev).settings["percent"] == 100.0

      assert %{scope: "instance", env_id: nil, settings: %{"percent" => +0.0}} =
               Settings.view(:instance)

      s = Settings.view(c.prod).settings
      assert s["enabled"] and s["always_keep_errors"]

      assert {s["ttl_days"], s["max_per_s"], s["max_spans"], s["record_ratio"]} ==
               {7, 20, 512, 1.0}

      assert s["capture"] == %{"db_statements" => true, "script_logs" => true}
    end

    test "update stores only the keys set; null returns one to its default; capture merges", c do
      assert {:ok, v, diff} =
               Settings.update(c.prod, %{
                 percent: 12.5,
                 slow_ms: 2500,
                 capture: %{script_logs: false},
                 expression: ~s(request.type == "ai")
               })

      assert v.settings["percent"] == 12.5
      assert v.settings["capture"] == %{"db_statements" => true, "script_logs" => false}
      assert Enum.sort(v.overrides) == ~w(capture expression percent slow_ms)
      assert diff["percent"] == [nil, 12.5]

      env = Tenancy.get_environment(c.prod.id)
      assert env.settings["request_traces"]["slow_ms"] == 2500

      assert {:ok, v, _} = Settings.update(env, %{"percent" => nil, "slow_ms" => nil})
      assert v.settings["percent"] == 5.0 and v.settings["slow_ms"] == nil
      assert Enum.sort(v.overrides) == ~w(capture expression)
    end

    test "invalid values and expressions are refused; compile errors carry their position", c do
      assert {:error, %Error{code: :invalid_input, details: %{errors: [e]}}} =
               Settings.update(c.prod, %{expression: "request.type ==\n  "})

      assert %{path: "expression", line: line, col: col} = e
      assert is_integer(line) and is_integer(col)

      assert {:error, %Error{details: %{errors: [%{path: "expression", message: msg}]}}} =
               Settings.update(c.prod, %{expression: "nope.var == 1"})

      assert msg =~ "unknown variable"

      for {k, v} <- [percent: 101, ttl_days: 0, max_spans: 10, record_ratio: 2, enabled: "yes"] do
        assert {:error, %Error{code: :invalid_input}} = Settings.update(c.prod, %{k => v})
      end

      assert Settings.view(Tenancy.get_environment(c.prod.id)).overrides == []
    end

    test "the instance set round-trips through instance_settings" do
      assert {:ok, v, _} =
               Settings.update(:instance, %{percent: 1, expression: ~s(request.type == "api")})

      assert v.settings["percent"] == 1.0 and Enum.sort(v.overrides) == ["expression", "percent"]
      assert Settings.compiled(nil).percent == 1.0
      assert {:ok, v, _} = Settings.update(:instance, %{percent: nil, expression: nil})
      assert v.overrides == [] and Settings.compiled(nil).percent == 0.0
    end

    test "compiled settings are cached and cleared by a change", c do
      assert Settings.compiled(c.dev.id).percent == 100.0
      assert {:ok, _, _} = Settings.update(c.dev, %{percent: 50})
      assert Settings.compiled(c.dev.id).percent == 50.0
      assert %{env_kind: "development", project_id: prj} = Settings.compiled(c.dev.id)
      assert prj == c.prj.id
    end

    test "a stored expression that no longer compiles fails closed", c do
      env = Tenancy.get_environment(c.dev.id)

      {:ok, _} =
        Tenancy.update_environment(env, %{
          settings: %{"request_traces" => %{"expression" => "gone.var"}}
        })

      Settings.invalidate(c.dev.id)
      assert %{expr: false} = s = Settings.compiled(c.dev.id)
      refute Decide.expr_match?(s, %{})
      assert %{expression_error: %{message: _}} = Settings.view(Tenancy.get_environment(c.dev.id))
    end

    test "test/2 evaluates samples and reports compile and runtime errors" do
      r =
        Settings.test(~s(request.type == "ai" && response.duration_ms > 3000), [
          %{"request.type" => "ai", "response.duration_ms" => 4100},
          %{"request.type" => "flags", "response.duration_ms" => 4100},
          %{"request.type" => "ai"}
        ])

      assert r.matches == 1
      assert [%{match: true}, %{match: false}, %{match: false}] = r.results

      assert %{error: %{line: 1}, results: []} = Settings.test("request.type ==", [%{}])
      assert %{matches: 1, results: [%{match: true}]} = Settings.test("", [%{}])
    end
  end

  describe "head" do
    test "the pre-filter drops other request types at the head; unknown values pass" do
      %{head: head} = expr(~s(request.type == "ai" && response.duration_ms > 3000))
      assert [_] = head
      refute Decide.head_match?(head, %{"request.type" => "flags"})
      assert Decide.head_match?(head, %{"request.type" => "ai"})
      assert Decide.head_match?(head, %{})

      %{head: head} =
        expr(~s{request.type in ["ai", "api"] && request.route.startsWith("/ai/v1/")})

      assert length(head) == 2
      refute Decide.head_match?(head, %{"request.type" => "api", "request.route" => "/api/v1/x"})
      assert Decide.head_match?(head, %{"request.type" => "api"})

      # a disjunction cannot be split: nothing is decided at the head
      assert %{head: []} = expr(~s(request.type == "ai" || response.status >= 500))
    end

    test "head/2 by the env's settings: off, record_ratio, pre-filter, max_spans", c do
      assert {:record, 512} = Traces.head(c.dev.id, %{"request.type" => "api"})

      {:ok, _, _} =
        Settings.update(c.dev, %{expression: ~s(request.type == "ai"), max_spans: 128})

      assert {:partial, :expr} = Traces.head(c.dev.id, %{"request.type" => "api"})
      assert {:record, 128} = Traces.head(c.dev.id, %{"request.type" => "ai"})

      {:ok, _, _} = Settings.update(c.dev, %{record_ratio: 0})

      assert {:partial, :pct} =
               Traces.head(c.dev.id, %{"trace.id" => <<1::128>>, "request.type" => "ai"})

      {:ok, _, _} = Settings.update(c.dev, %{enabled: false})
      assert :off = Traces.head(c.dev.id, %{})
    end
  end

  describe "decision order (13 §16.4)" do
    test "1. disabled: settings, kill switch, recording off" do
      assert {:drop, :disabled} = Decide.run(trace(%{}), settings(%{enabled: false}))
      assert {:drop, :disabled} = Decide.run(trace(%{}), settings(), enabled: false)
      assert {:drop, :disabled} = Decide.run(trace(%{}, %{recording: :off}), settings())

      # before force and errors
      assert {:drop, :disabled} =
               Decide.run(
                 trace(%{"response.status" => 500, "auth.kind" => "sk"}),
                 settings(%{enabled: false}),
                 force: true
               )
    end

    test "2. forced only for sk, pat, sat keys and sessions" do
      s = settings(%{percent: 0.0})

      for kind <- ~w(sk pat sat session),
          do: assert({:keep, :forced} = Decide.run(trace(%{"auth.kind" => kind}), s, force: true))

      for kind <- ~w(pk vk oauth none),
          do: assert({:drop, :pct} = Decide.run(trace(%{"auth.kind" => kind}), s, force: true))
    end

    test "3. errors and slow requests whatever the expression and percentage say" do
      s = Map.merge(settings(%{percent: 0.0, slow_ms: 1000}), expr(~s(request.type == "never")))

      assert {:keep, :error} = Decide.run(trace(%{"response.status" => 503}), s)
      assert {:keep, :error} = Decide.run(trace(%{}, %{error_count: 1}), s)
      assert {:keep, :error} = Decide.run(trace(%{"scripts.errors" => 2}), s)
      assert {:keep, :slow} = Decide.run(trace(%{"response.duration_ms" => 1001}), s)
      assert {:drop, :expr} = Decide.run(trace(%{"response.duration_ms" => 1000}), s)
      # a 4xx is not an error
      assert {:drop, :expr} = Decide.run(trace(%{"response.status" => 404}), s)
      # always_keep_errors off: an error goes through the expression like any request
      assert {:drop, :expr} =
               Decide.run(trace(%{"response.status" => 500}), %{s | always_keep_errors: false})
    end

    test "4. a request the head left out is dropped for the head's reason (errors were kept above)" do
      assert {:drop, :pct} =
               Decide.run(trace(%{}, %{recording: :partial, head: :pct}), settings())

      assert {:drop, :expr} =
               Decide.run(trace(%{}, %{recording: :partial, head: :expr}), settings())

      assert {:keep, :error} =
               Decide.run(
                 trace(%{"response.status" => 500}, %{recording: :partial, head: :pct}),
                 settings()
               )
    end

    test "5. the expression; a runtime error or the step limit is false" do
      s = Map.merge(settings(), expr(~s(request.type == "ai" && response.duration_ms > 3000)))

      assert {:keep, :sampled} =
               Decide.run(trace(%{"request.type" => "ai", "response.duration_ms" => 3500}), s)

      assert {:drop, :expr} =
               Decide.run(trace(%{"request.type" => "ai", "response.duration_ms" => 10}), s)

      # absent values are null: false
      assert {:drop, :expr} = Decide.run(trace(%{"request.type" => "ai"}), s)

      ids = for i <- 1..1000, do: "scr_#{i}"

      heavy =
        Map.merge(
          settings(),
          expr("scripts.ids.exists(a, scripts.ids.exists(b, a == b && b == \"x\"))")
        )

      assert {:drop, :expr} = Decide.run(trace(%{"scripts.ids" => ids}), heavy)
    end

    test "6. percentage by trace id: deterministic on every node" do
      s = settings(%{percent: 5.0})
      keep = trace(%{"auth.kind" => "sk"}, %{trace_id: <<123::64, 49_999::64>>})
      drop = trace(%{"auth.kind" => "sk"}, %{trace_id: <<123::64, 50_000::64>>})
      assert {:keep, :sampled} = Decide.run(keep, s)
      assert {:drop, :pct} = Decide.run(drop, s)
      assert Decide.sampled?(<<0::64, 2_000_049_999::64>>, 5.0)
      assert Decide.sampled?(<<0::64, 0::64>>, 0.01)
      refute Decide.sampled?(<<0::64, 0::64>>, 0.0)
    end

    test "6. an untrusted caller cannot pick an always-sampled traceparent (13 §12.2)" do
      s = settings(%{percent: 1.0})

      kept =
        for i <- 1..200, kind <- ["pk", "none"] do
          t = trace(%{"auth.kind" => kind}, %{trace_id: <<i::64, 0::64>>})
          Decide.run(t, s)
        end
        |> Enum.count(&match?({:keep, _}, &1))

      assert kept < 40
      assert Decide.sample_id(<<1::128>>, %{"auth.kind" => "sat"}) == <<1::128>>
      assert Decide.sample_id(<<1::128>>, %{}) != <<1::128>>
      assert Decide.sample_id(<<1::128>>, %{}) == Decide.sample_id(<<1::128>>, %{})
    end

    test "the write budget: the env's bucket (burst 5x) then the node's" do
      s = settings(%{max_per_s: 1})
      results = for _ <- 1..7, do: Decide.run(trace(%{"auth.kind" => "sk"}), s, force: true)
      assert Enum.count(results, &(&1 == {:keep, :forced})) == 5
      assert {:drop, :budget} = List.last(results)

      s = settings()
      key = "node-test-#{System.unique_integer([:positive])}"
      assert Decide.take(key, 1, 1)
      refute Decide.take(key, 1, 1)
      assert {:keep, :sampled} = Decide.run(trace(%{}), s, node_max_per_s: 1000)
    end

    test "expression errors past 100 a minute switch the expression off for 10 minutes" do
      s = Map.merge(settings(), expr(~s{request.route.startsWith("/a")}))
      bad = trace(%{"request.route" => 42})

      ok = trace(%{"request.route" => "/a/b"})
      assert {:keep, :sampled} = Decide.run(ok, s)

      # 202 errors: one minute window holds more than 100 even if the loop crosses a minute boundary
      for _ <- 1..202, do: assert({:drop, :expr} = Decide.run(bad, s))
      assert %DateTime{} = Decide.disabled_until(s.key)
      assert {:drop, :expr} = Decide.run(ok, s)
      # errors are still kept
      assert {:keep, :error} = Decide.run(trace(%{"response.status" => 500}), s)
    end
  end

  test "finish/2 decides, counts and hands a kept trace on with its trace.decide span", c do
    ref =
      :telemetry_test.attach_event_handlers(self(), [
        [:ket, :trace, :decision],
        [:ket, :trace, :kept]
      ])

    on_exit(fn -> :telemetry.detach(ref) end)

    Ket.Trace.start(trace_id: <<9::128>>, request_id: "req_fin", vars: %{"request.type" => "api"})
    Ket.Trace.env(c.dev.id)
    Ket.Trace.span("ops.run", fn -> :ok end)
    t = Ket.Trace.finish()
    t = %{t | vars: Map.merge(t.vars, %{"response.status" => 200, "auth.kind" => "none"})}

    assert {:keep, :sampled} = Traces.finish(t)

    assert_received {[:ket, :trace, :decision], ^ref, %{count: 1},
                     %{decision: :keep, reason: :sampled, request_id: "req_fin"}}

    assert_received {[:ket, :trace, :kept], ^ref, %{count: 1, spans: 3},
                     %{trace: %{request_id: "req_fin"} = kept, ttl_days: 7, env_id: env}}

    assert env == c.dev.id
    assert List.last(kept.spans).name == "trace.decide"
    assert List.last(kept.spans).attrs["ket.trace.keep_reason"] == "sampled"
    assert kept.vars["env.kind"] == "development" and kept.vars["trace.span_count"] == 2
    assert hd(kept.spans).end == kept.duration_ns
  end
end
