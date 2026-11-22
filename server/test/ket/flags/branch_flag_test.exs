defmodule Ket.Flags.BranchFlagTest do
  # R-15 save-time validation of `branch` flags (05 §2.1, roadmap #160); pure.
  use ExUnit.Case, async: true

  alias Ket.Flags.Check
  alias Ket.Scripts.BranchRouting

  defp define(attrs),
    do:
      Check.definition(
        Map.merge(
          %{key: "route", name: "Route", value_type: "branch", branch_scope: ["checkout"]},
          Map.put_new(attrs, :branch_priority, 1)
        ),
        nil
      )

  defp path({:error, %{details: %{errors: [%{path: p}]}}}), do: p

  test "a branch flag: never client-visible, a scope, a priority, branch-shaped values" do
    assert {:ok, d} =
             define(%{
               branch_scope: ["checkout", "pricing-*#http.route:*", "*#events.trigger:signup"],
               variants: [
                 %{key: "control", value: nil},
                 %{key: "new", value: "feature/new-checkout"},
                 %{key: "mixed", value: %{base: nil, scripts: %{"pricing-a" => "exp"}}},
                 %{key: "both", value: %{base: "main", scripts: %{"checkout" => "v2"}}}
               ]
             })

    assert d.value_type == :branch and d.client_visible == false and d.branch_priority == 1

    # a literal route hook holds a space: specificity 3 must be reachable for routes (03 §21.7)
    sel = "pay#http.route:GET /pay/:id"
    assert {:ok, _} = define(%{branch_scope: [sel]})
    assert BranchRouting.specificity([sel], "pay", "http.route:GET /pay/:id") == 3

    assert Enum.map(d.variants, & &1["value"]) |> Enum.at(2) == %{
             "base" => nil,
             "scripts" => %{"pricing-a" => "exp"}
           }

    # the default variants: one control that routes nobody
    assert {:ok, %{variants: [%{"key" => "off", "value" => nil}]}} = define(%{})
  end

  test "branch flag errors" do
    assert path(define(%{client_visible: true})) == "client_visible"
    assert path(define(%{branch_priority: nil})) == "branch_priority"
    assert path(define(%{branch_priority: -1})) == "branch_priority"
    assert path(define(%{branch_scope: []})) == "branch_scope"
    assert path(define(%{branch_scope: nil})) == "branch_scope"
    assert path(define(%{branch_scope: ["Bad Name"]})) == "branch_scope[0]"
    assert path(define(%{branch_scope: ["a", "b#x	y"]})) == "branch_scope[1]"
    assert path(define(%{branch_scope: ["a", "a"]})) == "branch_scope"
    assert path(define(%{branch_scope: Enum.map(1..51, &"s#{&1}")})) == "branch_scope"

    for bad <- [
          true,
          1,
          "env/production",
          "../x",
          "",
          %{"base" => 1},
          %{"other" => "x"},
          %{"scripts" => %{"Bad Slug" => "x"}},
          %{"scripts" => %{"a" => nil}}
        ] do
      assert path(define(%{variants: [%{key: "v", value: bad}]})) == "variants[0].value",
             inspect(bad)
    end

    # scope and priority belong to branch flags
    assert path(
             Check.definition(
               %{
                 key: "k",
                 name: "K",
                 value_type: "string",
                 variants: [%{key: "a", value: "a"}],
                 branch_priority: 1
               },
               nil
             )
           ) ==
             "branch_priority"

    assert path(
             Check.definition(
               %{key: "k", name: "K", value_type: "boolean", branch_scope: ["x"]},
               nil
             )
           ) ==
             "branch_scope"
  end

  test "branch flag state: no flags.evaluate hook, no policy rule" do
    {:ok, d} = define(%{variants: [%{key: "off", value: nil}, %{key: "on", value: "feature"}]})

    base = %{
      enabled: false,
      off_variant: "off",
      default_serve: %{"variant" => "off"},
      rules: [],
      targets: %{},
      prerequisites: [],
      bucket_by: "user",
      track_exposures: true,
      hook_enabled: false,
      allow_user_overrides: false,
      allow_script_control: false
    }

    flag = Map.put(d, :key, "route")

    assert {:ok, %{enabled: true}} =
             Check.state(%{enabled: true, default_serve: %{"variant" => "on"}}, base, flag, %{})

    assert path(Check.state(%{hook_enabled: true}, base, flag, %{})) == "hook_enabled"

    # dispatch only knows the app user id: another unit would route nobody
    for b <- ["anonymous", "usr", "attr:user.plan"],
        do: assert(path(Check.state(%{bucket_by: b}, base, flag, %{})) == "bucket_by", b)

    assert path(
             Check.state(
               %{rules: [%{"policy" => %{"id" => "pol_x", "fallback" => "off"}}]},
               base,
               flag,
               %{}
             )
           ) == "rules"
  end
end
