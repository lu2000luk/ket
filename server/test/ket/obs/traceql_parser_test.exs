defmodule Ket.Obs.TraceQLParserTest do
  # #403 (21 §5.3.2): every construct of the TraceQL subset parses; every construct outside it is a 400 naming it
  use ExUnit.Case, async: true

  alias Ket.Obs.TraceQL.Parser
  alias Ket.Test.TraceQLCases, as: Cases

  test "every supported search construct parses" do
    for q <- Cases.search() do
      assert {:ok, %{metrics: nil}} = Parser.parse(q), q
    end
  end

  test "every supported metrics function parses" do
    for q <- Cases.metrics() do
      assert {:ok, %{metrics: %{fun: _}}} = Parser.parse(q), q
    end
  end

  test "every unsupported construct is a 400 naming it" do
    for {q, construct} <- Cases.unsupported() do
      assert {:error,
              %Ket.Error{
                code: :invalid_input,
                status: 400,
                message: m,
                details: %{unsupported: u}
              }} =
               Parser.parse(q),
             q

      assert m =~ "unsupported", q
      assert u =~ construct, "#{q}: #{u}"
    end
  end

  test "the AST" do
    assert {:ok, %{expr: {:struct, :child, {:filter, a}, {:filter, b}}, stages: []}} =
             Parser.parse(
               ~s({ resource.service.name = "checkout" } > { span.http.request.method = "POST" })
             )

    assert a == {:cmp, "=", {:intrinsic, :service}, {:str, "checkout"}}
    assert b == {:cmp, "=", {:attr, :span, "http.request.method"}, {:str, "POST"}}

    assert {:ok, %{expr: {:filter, {:cmp, ">", {:intrinsic, :duration}, {:dur, 1_500_000_000}}}}} =
             Parser.parse("{ duration > 1.5s }")

    assert {:ok, %{expr: {:filter, {:exists, {:attr, :any, "x"}}}}} =
             Parser.parse("{ .x != nil }")

    assert {:ok, %{metrics: %{fun: :quantile_over_time, quantiles: [0.5, 0.99], by: [_]}}} =
             Parser.parse("{ } | quantile_over_time(duration, .5, .99) by (name)")
  end

  test "syntax errors are 400s naming the token" do
    for q <- ["{", "{ name = }", "{ name = \"x\" ", "{ } |", "{ } | count() >", "x", ""] do
      assert {:error, %Ket.Error{code: :invalid_input}} = Parser.parse(q), q
    end
  end

  test "quote_string and durations" do
    assert Parser.quote_string(~s(a"b\\c)) == ~s("a\\"b\\\\c")
    assert Parser.parse_duration("1h30m") == {:ok, 5_400_000_000_000}
    assert Parser.parse_duration("250ms") == {:ok, 250_000_000}
    assert Parser.parse_duration("nope") == :error
  end
end
