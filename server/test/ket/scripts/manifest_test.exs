defmodule Ket.Scripts.ManifestTest do
  # Manifest validation (03 §9.2 step 7) and the capability model (03 §9.4): pure functions.
  use ExUnit.Case, async: true

  alias Ket.Scripts.Bridge.{Catalog, Grants}
  alias Ket.Scripts.{Build, Capabilities, Manifest}

  defp m(hooks, extra \\ %{}),
    do:
      Map.merge(
        %{"apiVersion" => "2026-11", "hooks" => hooks, "capabilities" => %{}, "schedules" => []},
        extra
      )

  defp h(id, opts \\ %{}), do: %{"id" => id, "options" => opts}

  test "a valid manifest gives the stored manifest and the script_hooks rows" do
    raw =
      m(
        [
          h("crash.report", %{"priority" => 3}),
          h("events.trigger.background:signup", %{"durable" => true, "maxAttempts" => 7}),
          h("schedules.cron:daily", %{"catchUp" => true}),
          h("http.route:GET /x/:id", %{
            "auth" => "pk",
            "cors" => %{"origins" => ["https://a.example"]},
            "rateLimit" => %{"perSecond" => 5}
          })
        ],
        %{
          "capabilities" => %{"kv" => "write", "jobs" => false},
          "schedules" => [%{"name" => "daily", "cron" => "0 9 * * *"}]
        }
      )

    assert {:ok, manifest, rows, []} = Manifest.check(raw)
    assert manifest["capabilities"] == %{"kv" => "write"}
    assert manifest["schedules"] == [%{"name" => "daily", "cron" => "0 9 * * *", "tz" => "UTC"}]
    assert length(manifest["hooks"]) == 4

    by_id = Map.new(rows, &{&1.hook_id, &1})
    assert %{priority: 3, durable: false, timeout_ms: t} = by_id["crash.report"]
    assert is_integer(t) and t > 0

    assert %{durable: true, priority: 100, timeout_ms: dt} =
             by_id["events.trigger.background:signup"]

    assert dt > t
  end

  test "hook ids and option ranges are checked" do
    bad = [
      {h("nope.hook"), "unknown hook"},
      {h("events.trigger"), "needs a key"},
      {h("crash.report", %{"durable" => true}), "durable is only for .background"},
      {h("crash.report", %{"timeoutMs" => 10_000_000}), "timeoutMs must be"},
      {h("crash.report", %{"sample" => 2}), "sample must be 0..1"},
      {h("crash.report", %{"onError" => "closed"}), "onError"},
      {h("crash.report", %{"auth" => "pk"}), "http.route"},
      {h("crash.report", %{"catchUp" => true}), "schedules.cron"},
      {h("crash.report", %{"maxAttempts" => 99}), "maxAttempts must be 1..20"},
      {h("http.route:GET /a", %{"rateLimit" => %{"perSecond" => 0}}), "rateLimit"},
      {%{"options" => %{}}, "string id"}
    ]

    for {hook, msg} <- bad do
      assert {:error, [%{"severity" => "error", "message" => got}]} = Manifest.check(m([hook])),
             msg

      assert got =~ msg, "#{inspect(hook)}: #{got}"
    end

    assert {:error, [%{"message" => "a hook id is registered twice"}]} =
             Manifest.check(m([h("crash.report"), h("crash.report")]))

    assert {:ok, _, _, _} =
             Manifest.check(m([h("ai.onRequest.beforeSend", %{"onError" => "closed"})]))
  end

  test "unknown options, `when` and orphan schedules are warnings" do
    raw =
      m(
        [
          h("crash.report", %{"when" => "user.verified", "colour" => "red"}),
          h("schedules.cron:lonely")
        ],
        %{
          "schedules" => [%{"name" => "unused", "cron" => "@daily", "tz" => "Europe/Rome"}]
        }
      )

    assert {:ok, _, _, warnings} = Manifest.check(raw)
    msgs = Enum.map(warnings, & &1["message"])
    assert Enum.any?(msgs, &(&1 =~ "unknown hook option colour"))
    assert Enum.any?(msgs, &(&1 =~ "not evaluated yet"))
    assert Enum.any?(msgs, &(&1 =~ "schedule unused has no schedules.cron:unused handler"))
    assert Enum.any?(msgs, &(&1 =~ "schedules.cron:lonely has no schedule"))
  end

  test "capabilities and schedules are validated" do
    assert {:error, [%{"message" => m1}]} =
             Manifest.check(m([], %{"capabilities" => %{"net" => "write"}}))

    assert m1 =~ "capabilities.net: unknown capability"

    assert {:error, [%{"message" => m2}]} =
             Manifest.check(m([], %{"capabilities" => %{"kv" => "admin"}}))

    assert m2 =~ "expected one of read, write"

    assert {:error, [%{"message" => m3}]} =
             Manifest.check(m([], %{"schedules" => [%{"name" => "x", "cron" => "nope"}]}))

    assert m3 =~ "invalid cron"

    # the install rules: a schedule Dispatch.install/2 rejects would block the env's whole registry
    for {bad, msg} <- [
          {%{"cron" => "@reboot"}, "@reboot"},
          {%{"cron" => "0 9 * * *", "tz" => "Europe/Roma"}, "unknown time zone"}
        ] do
      assert {:error, [%{"message" => m}]} =
               Manifest.check(m([], %{"schedules" => [Map.put(bad, "name", "x")]}))

      assert m =~ msg
    end

    assert {:error, [%{"message" => m4}]} =
             Manifest.check(
               m([], %{
                 "schedules" => [
                   %{"name" => "x", "cron" => "@daily"},
                   %{"name" => "x", "cron" => "@daily"}
                 ]
               })
             )

    assert m4 =~ "declared twice"
    assert {:error, _} = Manifest.check("nope")
  end

  test "capabilities: validation, escalation diff and bridge grants" do
    assert {:ok, caps} =
             Capabilities.validate(%{
               "kv" => "write",
               "events" => ["b", "a", "a"],
               "connectors" => %{"main" => "read"},
               "ai" => ["decide"],
               "flags" => "override",
               "pii" => true,
               "offers" => false
             })

    assert caps["events"] == ["a", "b"]
    refute Map.has_key?(caps, "offers")
    assert {:error, _} = Capabilities.validate(%{"connectors" => %{"main" => "admin"}})
    assert {:error, _} = Capabilities.validate(%{"ai" => ["think"]})
    assert {:error, _} = Capabilities.validate([])

    assert Capabilities.grants(caps) ==
             ["ai:read", "connectors:read", "events:write", "flags:write", "kv:write", "pii:read"]

    assert Capabilities.escalation(nil, %{}) == []
    assert Capabilities.escalation(%{"kv" => "write"}, %{"kv" => "read"}) == []
    assert Capabilities.escalation(%{"kv" => "read"}, %{"kv" => "write"}) == ["kv: write"]
    assert Capabilities.escalation(%{"events" => "*"}, %{"events" => ["signup"]}) == []

    assert Capabilities.escalation(%{"events" => ["a"]}, %{"events" => ["a", "b"]}) == [
             "events: b"
           ]

    assert Capabilities.escalation(%{"flags" => "override"}, %{"flags" => "write"}) == [
             "flags: write"
           ]

    assert Capabilities.escalation(%{}, %{"jobs" => true, "connectors" => %{"x" => "read"}}) == [
             "connectors.x: read",
             "jobs: true"
           ]
  end

  describe "capabilities(\"all\") (R-26)" do
    @all %{"all" => true}

    test "validation: {all: true} alone or the string \"all\"; nothing else" do
      assert Capabilities.validate("all") == {:ok, @all}
      assert Capabilities.validate(@all) == {:ok, @all}
      assert Capabilities.validate(%{all: true}) == {:ok, @all}

      assert {:ok, %{"capabilities" => @all}, _, _} =
               Manifest.check(m([], %{"capabilities" => @all}))

      for bad <- [
            "everything",
            "*",
            %{"all" => true, "kv" => "read"},
            %{"all" => false},
            %{"all" => "yes"}
          ],
          do: assert({:error, _} = Capabilities.validate(bad), inspect(bad))

      assert {:error, [%{"message" => msg}]} =
               Manifest.check(m([], %{"capabilities" => %{"all" => true, "kv" => "read"}}))

      assert msg =~ "capabilities.all"
      assert {:error, _} = Manifest.check(m([], %{"capabilities" => "everything"}))
    end

    test "escalation: object -> all escalates, all -> object is a removal" do
      label = "all capabilities (current and future)"
      assert Capabilities.escalation(nil, @all) == [label]
      assert Capabilities.escalation(%{"kv" => "write", "ai" => ["decide"]}, @all) == [label]
      assert Capabilities.escalation(@all, @all) == []

      assert Capabilities.escalation(@all, %{"kv" => "write", "connectors" => %{"x" => "write"}}) ==
               []

      assert Capabilities.escalation(@all, nil) == []
      # the version diff's `removed` side (Ket.Scripts.Store) reads it the other way round
      assert Capabilities.escalation(%{"kv" => "read"}, @all) == [label]
    end

    test "ketPeers and obs (21 §10): levels, the grant diff, bridge permissions" do
      caps = %{"ketPeers" => %{"partner" => "read"}, "obs" => "read"}
      assert Capabilities.validate(caps) == {:ok, caps}

      for bad <- [
            %{"ketPeers" => %{"p" => "admin"}},
            %{"ketPeers" => "read"},
            %{"obs" => "write"}
          ],
          do: assert({:error, _} = Capabilities.validate(bad))

      assert Capabilities.escalation(nil, caps) == ["ketPeers.partner: read", "obs: read"]
      more = put_in(caps, ["ketPeers", "partner"], "write")
      assert Capabilities.escalation(caps, more) == ["ketPeers.partner: write"]
      assert Capabilities.escalation(more, caps) == []

      # utils.obs.promql is a bridge op of metrics
      assert Capabilities.grants(caps) == ["ket_peers:read", "metrics:read", "obs:read"]
      assert "ket_peers:write" in Capabilities.grants(more)
      assert Grants.peer(%{grants: caps}, "partner") == {:ok, :read}
      assert Grants.peer(%{grants: @all}, "anything") == {:ok, :write}
      assert {:error, %{code: :forbidden}} = Grants.peer(%{grants: caps}, "other")
      assert "obs:read" in Capabilities.grants(@all)
    end

    test "grants: every coarse permission the bridge catalog knows" do
      g = Capabilities.grants(@all)

      # these change the deployment or the Cloudflare account, so `all` leaves them out (R-46, R-47: by name only)
      for cap <-
            (Catalog.capabilities() -- ~w(railway:admin cloudflare:admin)) ++
              ~w(connectors:write events:write flags:write ai:read ai:write jobs:write pii:read),
          do: assert(cap in g, cap)

      refute "railway:admin" in g
      refute "cloudflare:admin" in g

      assert Capabilities.grants(%{all: true}) == g
      assert Capabilities.decide?(@all)
      assert Capabilities.decide?(%{"ai" => ["decide"]})
      refute Capabilities.decide?(%{"ai" => ["complete"]})
    end

    test "the AI decision hook gets the ai: [\"decide\"] deadline" do
      {:ok, manifest, [row], _} =
        Manifest.check(m([h("ai.onRequest.initialPickModel")], %{"capabilities" => @all}))

      {:ok, _, [plain], _} = Manifest.check(m([h("ai.onRequest.initialPickModel")]))
      assert manifest["capabilities"] == @all
      assert row.timeout_ms > plain.timeout_ms
    end

    test "Bridge.Grants passes every fine-grained check; scripts.test still reads connectors" do
      call = %{grants: @all}

      for {op, args} <- [
            {"events.trigger", %{"name" => "anything"}},
            {"flags.set_state", %{}},
            {"flags.set_rollout_plan", %{}},
            {"flags.override", %{}},
            {"ai.smart_decide", %{}},
            {"ai.complete", %{}},
            {"jobs.enqueue", %{}},
            {"offers.grant", %{}},
            {"offers.revoke", %{}},
            {"journeys.enroll", %{}},
            {"messages.send", %{}}
          ],
          do: assert(Grants.check(call, op, args) == :ok, op)

      assert Grants.check(%{grants: %{all: true}}, "jobs.enqueue", %{}) == :ok
      assert Grants.connector(call, "main") == {:ok, :prefer_write}
      assert Grants.connector(Map.put(call, :test, %{}), "main") == {:ok, :read}
      assert Grants.connector(Map.put(call, :scratch, %{read_only: true}), "main") == {:ok, :read}
      # an object without the grant is still refused
      assert {:error, :forbidden_capability, _, _} =
               Grants.check(%{grants: %{}}, "jobs.enqueue", %{})
    end
  end

  test "esbuild and tsc diagnostics are parsed with locations" do
    esbuild = """
    ✘ [ERROR] Could not resolve "./nope"

        src/index.ts:2:7:
          2 │ import "./nope";
            ╵        ~~~~~~~~

    ▲ [WARNING] Comparison with -0 using the "===" operator will also match 0 [equals-negative-zero]

        src/util.ts:1:4:
          1 │ if (x === -0) {}

    1 warning and 1 error
    """

    assert [
             %{
               "severity" => "error",
               "message" => ~s|Could not resolve "./nope"|,
               "file" => "index.ts",
               "line" => 2,
               "column" => 7
             },
             %{"severity" => "warning", "file" => "util.ts", "line" => 1, "column" => 4}
           ] = Build.parse_esbuild(esbuild)

    tsc =
      "src/index.ts(3,7): error TS2322: Type 'string' is not assignable to type 'number'.\n  more detail\n"

    assert [
             %{
               "source" => "tsc",
               "severity" => "warning",
               "code" => "TS2322",
               "file" => "index.ts",
               "line" => 3,
               "message" => msg
             }
           ] =
             Build.parse_tsc(tsc, "warning")

    assert msg =~ "not assignable" and msg =~ "more detail"
  end
end
