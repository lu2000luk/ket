defmodule Ket.Flags.PayloadEvalTest do
  # Payload.build/2 (05 §4.3) and its use by Eval (05 §4.4). Branch-by-branch semantics are in
  # packages/flag-vectors/flags.json (vectors_test.exs); this covers the build and determinism.
  use ExUnit.Case, async: true

  alias Ket.Flags.{Eval, Expr, Hash, Payload}

  @now 1_800_000_000_000
  @day 86_400_000

  defp row(key, over \\ %{}) do
    Map.merge(
      %{
        id: "flg_" <> key,
        key: key,
        value_type: "boolean",
        variants: [
          %{"key" => "off", "value" => false, "name" => "Off"},
          %{key: "on", value: true}
        ],
        enum_values: nil,
        salt: "k7Qz2mPa",
        archived_at: nil,
        client_visible: true,
        version: 1,
        enabled: true,
        off_variant: "off",
        default_serve: %{"variant" => "off"},
        rules: [],
        targets: %{},
        prerequisites: [],
        bucket_by: "user",
        track_exposures: true,
        hook_enabled: false,
        allow_user_overrides: false,
        locality: "local"
      },
      over
    )
  end

  defp rule(id, src, serve) do
    {:ok, c} = Expr.compile(src)
    Map.merge(%{"id" => id, "kex" => src, "kir" => c.kir, "regex" => c.regex}, serve)
  end

  defp build(rows, opts \\ []),
    do: Payload.build(rows, Keyword.merge([env: "env_1", version: 9, generated_at: @now], opts))

  defp flag(payload, key), do: Enum.find(payload["flags"], &(&1["key"] == key))

  test "§4.3 shape: sorted flags, variant pairs, target sets, renumbered regexes, segments" do
    rows = [
      row("zeta", %{
        rules: [
          rule("r1", ~s|user.props.email.matches("^a")|, %{"serve" => "on"}),
          rule("r2", ~s|user.props.name.matches("^b") \|\| user.props.email.matches("^a")|, %{
            "rollout" => 25_000,
            "split" => [["on", 100_000]],
            "salt" => "other"
          })
        ],
        targets: %{"on" => ["u2", "u1", "u1"]},
        experiment: %{id: "exp_1", rule_id: "r2"}
      }),
      row("alpha", %{
        value_type: "enum",
        enum_values: ["s", "m"],
        variants: [%{"key" => "s", "value" => "s"}, %{"key" => "m", "value" => "m"}],
        off_variant: "s",
        default_serve: %{"rollout" => 100_000, "split" => [["s", 50_000], ["m", 50_000]]},
        rules: [%{"id" => "r1", "kir" => ["seg", "c1"], "serve" => "m"}]
      })
    ]

    %{payload: p, etag: etag} = build(rows, segments: %{"c1" => true, "unused" => false})
    assert is_binary(etag)
    assert %{"v" => 1, "env" => "env_1", "version" => 9, "generatedAt" => @now} = p
    assert Enum.map(p["flags"], & &1["key"]) == ["alpha", "zeta"]

    alpha = flag(p, "alpha")
    assert alpha["type"] == "enum" and alpha["enum"] == ["s", "m"]
    assert alpha["default"] == %{"rollout" => 100_000, "split" => [["s", 50_000], ["m", 50_000]]}
    assert p["segments"] == %{"c1" => true}

    zeta = flag(p, "zeta")
    refute Map.has_key?(zeta, "enum")
    assert zeta["variants"] == [["off", false], ["on", true]]
    assert zeta["targets"] == [["on", ["set", "s0"]]]
    assert p["sets"] == %{"s0" => ["u1", "u2"]}
    assert zeta["default"] == %{"serve" => "off"}
    assert zeta["exp"] == %{"id" => "exp_1", "rule" => "r2"}
    assert zeta["fv"] == 1 and zeta["track"] and zeta["locality"] == "local"

    [r1, r2] = zeta["rules"]
    assert r1 == %{"id" => "r1", "if" => ["re", ["v", "user.props.email"], "x0"], "serve" => "on"}
    # the same regex source shares an id across rules; a new one gets the next id
    assert ["or", ["re", _, "x1"], ["re", _, "x0"]] = r2["if"]
    assert r2["salt"] == "other" and r2["rollout"] == 25_000
    assert p["regex"] == %{"x0" => "^a", "x1" => "^b"}

    # JSON round trip (what an SDK downloads) evaluates the same as the term
    json = p |> Jason.encode!() |> Jason.decode!()
    ctx = %{"user" => %{"appId" => "u1", "props" => %{"email" => "ann@x"}}}
    assert Eval.evaluate(p, "zeta", ctx) == Eval.evaluate(json, "zeta", ctx)

    assert %{variant: "on", reason: "TARGETING_MATCH", reason_detail: "TARGET"} =
             Eval.evaluate(p, "zeta", ctx)
  end

  test "server locality: stubs in the SDK form, complete in the server form, propagated to dependents" do
    rows = [
      row("ov", %{allow_user_overrides: true}),
      row("hooked", %{hook_enabled: true}),
      row("srv", %{locality: "server"}),
      row("child", %{prerequisites: [%{"flag" => "srv", "variants" => ["on"]}]}),
      row("grandchild", %{prerequisites: [%{flag: "child", variants: ["on"]}]}),
      row("local"),
      row("big", %{targets: %{"on" => Enum.map(1..50_001, &"u#{&1}")}})
    ]

    %{payload: sdk} = build(rows)

    for k <- ~w(ov hooked srv child grandchild big),
        do:
          assert(
            flag(sdk, k) == %{
              "key" => k,
              "type" => "boolean",
              "fv" => 1,
              "locality" => "server",
              "clientVisible" => true
            },
            k
          )

    assert flag(sdk, "local")["locality"] == "local"
    assert sdk["sets"] == %{}

    # client visibility on every flag of both forms (05 §6.5: SDK-local bootstraps)
    %{payload: vis} =
      build([
        row("hidden", %{client_visible: false}),
        row("ov", %{allow_user_overrides: true, client_visible: false}),
        row("pub")
      ])

    assert Enum.map(vis["flags"], &{&1["key"], &1["clientVisible"]}) == [
             {"hidden", false},
             {"ov", false},
             {"pub", true}
           ]

    %{payload: srv} = build(rows, server: true)
    ov = flag(srv, "ov")

    assert ov["locality"] == "server" and ov["overrides"] and not ov["hook"] and
             ov["clientVisible"]

    assert flag(srv, "hooked")["hook"]

    kv = %{"$flags.ov" => %{"variant" => "on"}}
    ctx = %{"user" => %{"appId" => "u1", "kv" => kv}}
    assert %{variant: "on", reason_detail: "OVERRIDE"} = Eval.evaluate(srv, "ov", ctx)

    assert %{reason: "ERROR", error_code: "NEEDS_REMOTE", value: false} =
             Eval.evaluate(sdk, "ov", ctx, default: false)
  end

  test "archived flags stay 30 days (reason STATIC), then leave the payload" do
    rows = [
      row("recent", %{archived_at: DateTime.from_unix!(@now - 29 * @day, :millisecond)}),
      row("old", %{archived_at: DateTime.from_unix!(@now - 31 * @day, :millisecond)})
    ]

    %{payload: p} = build(rows)
    assert Enum.map(p["flags"], & &1["key"]) == ["recent"]
    assert flag(p, "recent")["archived"] == true
    assert %{reason: "STATIC", variant: "off"} = Eval.evaluate(p, "recent", %{})

    assert %{error_code: "FLAG_NOT_FOUND", value: "d"} =
             Eval.evaluate(p, "old", %{}, default: "d")
  end

  test "integer and enum values keep their type" do
    rows = [
      row("n", %{
        value_type: "integer",
        variants: [%{"key" => "a", "value" => 9_007_199_254_740_991}],
        off_variant: "a",
        default_serve: %{"variant" => "a"}
      }),
      row("e", %{
        value_type: "enum",
        enum_values: ["small", "large"],
        variants: [%{"key" => "l", "value" => "large"}],
        off_variant: "l",
        default_serve: %{"variant" => "l"}
      })
    ]

    %{payload: p} = build(rows)
    assert Eval.evaluate(p, "n", %{}, type: "integer", default: 0).value === 9_007_199_254_740_991

    assert %{value: "large", error_code: nil} =
             Eval.evaluate(p, "e", %{}, type: "enum", default: "small")

    assert %{value: "huge", error_code: "TYPE_MISMATCH"} =
             Eval.evaluate(p, "e", %{}, type: "enum", default: "huge")
  end

  test "determinism: input order and generatedAt do not change the payload or etag; a change does" do
    rows =
      for i <- 1..30 do
        row("f#{i}", %{
          targets: %{"on" => ["u#{i}", "u0"]},
          rules: [rule("r1", ~s|user.props.email.matches("^#{rem(i, 4)}")|, %{"serve" => "on"})]
        })
      end

    %{payload: p, etag: etag} = build(rows)

    for seed <- 1..10 do
      :rand.seed(:exsss, {seed, seed, seed})
      shuffled = Enum.shuffle(rows)
      %{payload: q, etag: e} = build(shuffled, generated_at: @now + seed)
      assert e == etag
      assert Map.delete(q, "generatedAt") == Map.delete(p, "generatedAt")
    end

    changed = List.update_at(rows, 7, &%{&1 | version: 2})
    refute build(changed).etag == etag
    refute build(rows, version: 10).etag == etag
  end

  test "the same unit always gets the same bucket and variant; raising a rollout only adds units" do
    users = for i <- 1..2000, do: "user-#{i}"

    loaded = fn rollout ->
      rows = [
        row("r", %{
          variants: [
            %{"key" => "off", "value" => 0},
            %{"key" => "a", "value" => 1},
            %{"key" => "b", "value" => 2}
          ],
          default_serve: %{"rollout" => rollout, "split" => [["a", 30_000], ["b", 70_000]]}
        })
      ]

      Eval.load(build(rows).payload)
    end

    variants = fn l ->
      Map.new(users, &{&1, Eval.evaluate(l, "r", %{"user" => %{"appId" => &1}}).variant})
    end

    at10 = variants.(loaded.(10_000))
    at50 = variants.(loaded.(50_000))
    assert variants.(loaded.(10_000)) == at10

    for u <- users do
      # an included unit keeps its variant when the rollout grows (separate "r" and "v" purposes)
      if at10[u] != "off", do: assert(at50[u] == at10[u], u)
      assert at50[u] != "off" == Hash.bucket("k7Qz2mPa", "r", u) < 50_000
    end

    included = Enum.count(at50, fn {_, v} -> v != "off" end)
    assert included in 900..1100
  end

  test "explain/4: every 05 §4.4 step tried, up to the deciding one, and the evaluate/4 result" do
    rows = [
      row("parent"),
      row("f", %{
        prerequisites: [%{"flag" => "parent", "variants" => ["off"]}],
        targets: %{"on" => ["vip"]},
        rules: [
          rule("r1", ~s(user.props.plan == "pro"), %{"serve" => "on"}),
          rule("r2", "true", %{"rollout" => 0, "split" => [["on", 100_000]]}),
          rule("r3", ~s(user.props.n > 1), %{"serve" => "on"})
        ]
      }),
      row("off", %{enabled: false})
    ]

    p = build(rows).payload
    ctx = %{"user" => %{"appId" => "u1", "props" => %{"plan" => "free", "n" => "x"}}}
    {r, steps} = Eval.explain(p, "f", ctx)
    assert r == Eval.evaluate(p, "f", ctx)
    assert %{variant: "off", reason: "DEFAULT"} = r

    assert [
             %{step: "enabled", outcome: "pass"},
             %{step: "prerequisite", flag: "parent", variant: "off", outcome: "pass"},
             %{step: "override", outcome: "skip"},
             %{step: "target", variant: "on", outcome: "no_match"},
             %{step: "rule", id: "r1", outcome: "no_match"},
             %{step: "rule", id: "r2", outcome: "not_in_rollout", rollout: 0, unit: "u1"},
             %{step: "rule", id: "r3", outcome: _},
             %{step: "default", outcome: "match", variant: "off"}
           ] = steps

    assert {%{reason_detail: "TARGET"}, [_, _, _, %{step: "target", outcome: "match"}]} =
             Eval.explain(p, "f", %{"user" => %{"appId" => "vip"}})

    assert {_, [%{step: "enabled", outcome: "disabled"}]} = Eval.explain(p, "off", ctx)

    assert {%{error_code: "FLAG_NOT_FOUND"}, [%{outcome: "not_found"}]} =
             Eval.explain(p, "nope", ctx)
  end
end
