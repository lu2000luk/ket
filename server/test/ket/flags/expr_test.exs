defmodule Ket.Flags.ExprTest do
  # Compiler options and the evaluator's no-crash guarantee; the language itself is covered by
  # packages/flag-vectors (vectors_test.exs).
  use ExUnit.Case, async: true

  alias Ket.Flags.{Expr, KIR}
  alias Ket.Flags.KIR.Eval

  test "declared property types turn impossible comparisons into compile errors" do
    types = %{"user.props.age" => :number}
    assert {:ok, _} = Expr.compile("user.props.age == 'x'")

    assert {:error, %{line: 1, col: 16, message: "number and string can never be equal"}} =
             Expr.compile("user.props.age == 'x'", types: types)

    assert {:ok, _} = Expr.compile("user.props.age > 3", types: types)
  end

  test "cohorts: property cohorts inline as seg (local), others are server lookups" do
    assert {:ok, %{kir: ["seg", "c1"], locality: :local, cohorts: ["c1"]}} =
             Expr.compile("inCohort('c1')", cohorts: %{"c1" => :property})

    assert {:ok, %{kir: ["srv", "cohort", "c2"], locality: :server, cohorts: ["c2"]}} =
             Expr.compile("inCohort('c2')")
  end

  test "layers resolve to their salt" do
    assert {:ok, %{kir: ["layer", "lyrS4lt", 0, 5000]}} =
             Expr.compile("inLayer('checkout', 0, 5000)", layers: %{"checkout" => "lyrS4lt"})

    assert {:error, %{message: "wrong arguments for inLayer()"}} =
             Expr.compile("inLayer('checkout', 10, 5)", layers: %{"checkout" => "lyrS4lt"})
  end

  test "the evaluator never raises, whatever the context holds" do
    {:ok, c} =
      Expr.compile("user.props.a + 1 > 2 || user.props.a.matches('x') || size(user.props.a) > 0")

    {:ok, node} = KIR.load(c.kir, %{"regex" => c.regex})

    for a <- [nil, 1, 1.5, "s", true, [1], %{"k" => 1}, {:tuple}, :atom, self(), <<255>>, 1.0e308] do
      assert {status, _} =
               Eval.eval_condition(node, %{"user" => %{"props" => %{"a" => a}}}, now: 0)

      assert status in [:ok, :error]
    end
  end

  test "long left-associative chains are flat, not nested" do
    src = "user.props.a == " <> Enum.map_join(1..200, " + ", &to_string/1)
    assert {:ok, %{kir: ["==", _, 20_100]}} = Expr.compile(src)

    nested = String.duplicate("1 + (", 33) <> "1" <> String.duplicate(")", 33)

    assert {:error, %{message: "expression is nested deeper than 32"}} =
             Expr.compile("2 == " <> nested)
  end

  test "compile never raises on hostile input" do
    for src <- [
          "'\\u-123'",
          "'\\u+041'",
          "'\\u00'",
          "x == " <> String.duplicate("9", 400),
          "1e999 == 1",
          String.duplicate("(", 3000),
          <<255, 254>>,
          "ctx.a.matches('" <> String.duplicate("(", 600) <> "')"
        ] do
      assert {:error, %{line: _, col: _, message: m}} = Expr.compile(src)
      assert is_binary(m)
    end
  end

  test "Eval.num is total and huge integers fail load" do
    huge = String.to_integer("1" <> String.duplicate("0", 400))
    assert catch_throw(Eval.num(huge)) == {:kex_error, "number out of range"}
    assert {:error, "number out of range"} = KIR.load(["==", 1, huge])

    assert {:error, "number out of range"} =
             KIR.load(["in", 1, ["set", "s"]], %{"sets" => %{"s" => [huge]}})

    assert {:error, "number out of range"} =
             Eval.eval(["x"], %{}) |> then(fn _ -> Eval.eval({:var, ["a"]}, %{"a" => huge}) end)
  end

  test "validator and loader agree on regexes" do
    big = "(" <> String.duplicate("a", 990) <> "){1000}"

    assert {:error, %{message: "regex: repeated group is too large"}} =
             Expr.compile("ctx.a.matches('#{big}')")

    assert {:ok, %{regex: %{"x0" => "^(?:ab)+$"}}} = Expr.compile("ctx.a.matches('^(?:ab)+$')")
  end

  test "malformed KIR is a load error" do
    for bad <- [
          %{},
          ["v"],
          ["v", 1],
          ["layer", "s", "0", 1],
          ["seg", "nope"],
          ["re", "a", "x0"],
          [[]]
        ] do
      assert {:error, msg} = KIR.load(bad), inspect(bad)
      assert is_binary(msg)
    end

    deep = Enum.reduce(1..700, true, fn _, acc -> ["not", acc] end)
    assert {:error, "KIR nested deeper than 600"} = KIR.load(deep)
  end
end

defmodule Ket.Flags.ValidateExpressionOpTest do
  use Ket.RepoCase, async: false

  alias Ket.{Actor, Ops, Tenancy}
  alias Ket.Tenancy.{Member, ProjectGrant}

  setup do
    {:ok, org} = Tenancy.create_org(%{slug: "acme", name: "Acme"})
    {:ok, p} = Tenancy.create_project(%{org_id: org.id, slug: "app", name: "App"})
    viewer = Repo.insert!(%Member{email: "v@b.c"})
    Repo.insert!(%ProjectGrant{project_id: p.id, member_id: viewer.id, role: "viewer"})
    %{p: p, actor: %Actor{kind: :member, id: viewer.id, org_id: org.id, request_id: "r"}}
  end

  defp validate(c, expr),
    do:
      Ops.run("flags.validate_expression", c.actor, %{
        "project_id" => c.p.id,
        "expression" => expr
      })

  test "valid expression: KIR and locality", c do
    assert {:ok,
            %{
              valid: true,
              kir: ["==", ["v", "user.props.plan"], "pro"],
              locality: "local",
              errors: []
            }} =
             validate(c, "user.props.plan == 'pro'")

    assert {:ok, %{valid: true, locality: "server"}} = validate(c, "geo.country == 'IT'")
  end

  test "invalid expression: positioned error, not an Op failure", c do
    assert {:ok,
            %{
              valid: false,
              kir: nil,
              errors: [%{line: 1, col: 1, message: "unknown variable foo.bar"}]
            }} =
             validate(c, "foo.bar == 1")
  end

  test "over-long input is rejected by the schema", c do
    assert {:error, %Ket.Error{code: :invalid_input}} = validate(c, String.duplicate("a", 5000))
  end
end
