defmodule Ket.Flags.EvalHookTest do
  # 05 §4.4 step 9 inside Ket.Flags.Eval: the caller's `:hook` function, which results it sees, how a returned
  # variant is applied, prerequisites and the explain trace. The script side is Ket.Scripts.FlagHookTest.
  use ExUnit.Case, async: true

  alias Ket.Flags.{Eval, Payload}

  defp row(key, over \\ %{}) do
    Map.merge(
      %{
        id: "flg_" <> key,
        key: key,
        value_type: "string",
        variants: [
          %{"key" => "a", "value" => "A"},
          %{"key" => "b", "value" => "B"},
          %{"key" => "c", "value" => "C"}
        ],
        enum_values: nil,
        salt: "k7Qz2mPa",
        archived_at: nil,
        client_visible: true,
        version: 4,
        enabled: true,
        off_variant: "a",
        default_serve: %{"variant" => "b"},
        rules: [],
        targets: %{},
        prerequisites: [],
        bucket_by: "user",
        track_exposures: true,
        hook_enabled: true,
        allow_user_overrides: false,
        locality: "local",
        experiment: nil
      },
      over
    )
  end

  defp loaded(rows), do: Eval.load(Payload.build(rows, server: true, version: 1).payload)

  @ctx %{"user" => %{"appId" => "u1"}}

  # returns `variant` for every flag and reports each call to the test process
  defp hook(variant) do
    me = self()

    fn f, r, ctx ->
      send(me, {:hook, f.key, r.variant, ctx})
      Eval.hooked(f, r, variant)
    end
  end

  test "a returned variant replaces the rules' result with reason TARGETING_MATCH / HOOK" do
    l = loaded([row("x")])
    r = Eval.evaluate(l, "x", @ctx, hook: hook("c"))

    assert %{
             variant: "c",
             value: "C",
             reason: "TARGETING_MATCH",
             reason_detail: "HOOK",
             rule_id: nil
           } =
             r

    assert r.flag_version == 4 and r.flag_id == "flg_x" and r.unit == "u1"
    assert_received {:hook, "x", "b", @ctx}
  end

  test "no hook function, hook_enabled false, undefined, an unknown or the same variant keep the result" do
    l = loaded([row("x"), row("off", %{hook_enabled: false})])
    assert %{variant: "b", reason: "DEFAULT"} = Eval.evaluate(l, "x", @ctx)
    assert %{variant: "b", reason: "DEFAULT"} = Eval.evaluate(l, "off", @ctx, hook: hook("c"))
    refute_received {:hook, "off", _, _}

    for v <- [nil, "nope", "b", 7] do
      assert %{variant: "b", reason: "DEFAULT", reason_detail: nil} =
               Eval.evaluate(l, "x", @ctx, hook: hook(v))
    end
  end

  test "the hook does not see the kill switch, a failed prerequisite, an override, an archived flag or UNVERIFIED" do
    l =
      loaded([
        row("disabled", %{enabled: false}),
        row("gate", %{hook_enabled: false, default_serve: %{"variant" => "a"}}),
        row("pre", %{prerequisites: [%{"flag" => "gate", "variants" => ["b"]}]}),
        row("ov", %{allow_user_overrides: true}),
        row("arch", %{archived_at: System.os_time(:millisecond)}),
        row("srv", %{locality: "server"})
      ])

    over = %{"user" => %{"appId" => "u1", "kv" => %{"$flags.ov" => %{"variant" => "a"}}}}

    assert %{reason: "DISABLED"} = Eval.evaluate(l, "disabled", @ctx, hook: hook("c"))

    assert %{reason_detail: "PREREQUISITE_FAILED"} =
             Eval.evaluate(l, "pre", @ctx, hook: hook("c"))

    assert %{variant: "a", reason_detail: "OVERRIDE"} =
             Eval.evaluate(l, "ov", over, hook: hook("c"))

    assert %{reason: "STATIC"} = Eval.evaluate(l, "arch", @ctx, hook: hook("c"))

    assert %{reason: "UNVERIFIED"} =
             Eval.evaluate(l, "srv", @ctx, hook: hook("c"), unverified: true)

    refute_received {:hook, _, _, _}
  end

  test "rule, split and default results are hooked; a hooked result loses its experiment" do
    l =
      loaded([
        row("exp", %{
          default_serve: %{"rollout" => 100_000, "split" => [["a", 100_000]]},
          experiment: %{"id" => "exp_1", "rule_id" => "$default"}
        })
      ])

    assert %{reason: "SPLIT", experiment_id: "exp_1"} = Eval.evaluate(l, "exp", @ctx)

    assert %{variant: "c", reason_detail: "HOOK", experiment_id: nil} =
             Eval.evaluate(l, "exp", @ctx, hook: hook("c"))

    # the same variant keeps the result, experiment included
    assert %{variant: "a", reason: "SPLIT", experiment_id: "exp_1"} =
             Eval.evaluate(l, "exp", @ctx, hook: hook("a"))
  end

  test "a prerequisite sees its hooked result, and each flag's hook runs once per evaluation" do
    l =
      loaded([
        row("gate"),
        row("child", %{
          prerequisites: [%{"flag" => "gate", "variants" => ["c"]}],
          hook_enabled: false
        }),
        row("child2", %{
          prerequisites: [%{"flag" => "gate", "variants" => ["c"]}],
          hook_enabled: false
        })
      ])

    assert %{reason_detail: "PREREQUISITE_FAILED"} = Eval.evaluate(l, "child", @ctx)

    all = Eval.evaluate_all(l, @ctx, hook: hook("c"))
    assert %{variant: "b", reason: "DEFAULT"} = all["child"]
    assert %{variant: "b"} = all["child2"]
    assert %{variant: "c", reason_detail: "HOOK"} = all["gate"]
    assert_received {:hook, "gate", "b", _}
    refute_received {:hook, "gate", _, _}
  end

  test "explain runs a prerequisite's hook once and traces the variant the evaluation used" do
    l =
      loaded([
        row("gate"),
        row("child", %{
          prerequisites: [%{"flag" => "gate", "variants" => ["c"]}],
          hook_enabled: false
        })
      ])

    {r, steps} = Eval.explain(l, "child", @ctx, hook: hook("c"))
    assert %{variant: "b", reason: "DEFAULT"} = r

    assert Enum.any?(
             steps,
             &match?(%{step: "prerequisite", flag: "gate", variant: "c", outcome: "pass"}, &1)
           )

    assert_received {:hook, "gate", "b", _}
    refute_received {:hook, "gate", _, _}
  end

  test "the typed accessor checks the hooked value" do
    l = loaded([row("x")])

    assert %{value: "C", reason_detail: "HOOK"} =
             Eval.evaluate(l, "x", @ctx, hook: hook("c"), type: "string")

    assert %{reason: "ERROR", error_code: "TYPE_MISMATCH"} =
             Eval.evaluate(l, "x", @ctx, hook: hook("c"), type: "boolean", default: false)
  end

  test "explain ends with the hook step: match, keep or skip" do
    l = loaded([row("x"), row("dis", %{enabled: false}), row("plain", %{hook_enabled: false})])

    {r, steps} = Eval.explain(l, "x", @ctx, hook: hook("c"))
    assert r.reason_detail == "HOOK"
    assert List.last(steps) == %{step: "hook", outcome: "match", variant: "c"}

    {_, steps} = Eval.explain(l, "x", @ctx, hook: hook(nil))
    assert List.last(steps) == %{step: "hook", outcome: "keep"}

    {_, steps} = Eval.explain(l, "x", @ctx)
    assert List.last(steps) == %{step: "hook", outcome: "skip"}

    {_, steps} = Eval.explain(l, "dis", @ctx, hook: hook("c"))
    assert List.last(steps) == %{step: "hook", outcome: "skip"}

    {_, steps} = Eval.explain(l, "plain", @ctx, hook: hook("c"))
    refute Enum.any?(steps, &(&1.step == "hook"))
  end
end
