defmodule Ket.Analytics.DorisUdfTest do
  # The ket_funnel UDAF (11 §7.6, §8; #197): the fixture file its golden runner reads is the Elixir oracle's 200
  # generated funnels (seed 192, as the differential test of the ClickHouse fold), the runner matches the oracle on
  # every one when a JDK is present (`native/doris-udf/build.sh golden`; the Linux image has none, CI's doris-udf
  # job and dev hosts do), and Doris funnels call the UDAF with the per-level exclusion masks.
  use ExUnit.Case, async: true
  @moduletag :golden

  alias Ket.Analytics.Doris.Compat
  alias Ket.Query
  alias Ket.Query.Funnels.Oracle
  alias Ket.Test.Golden

  @root Path.expand("../../../..", __DIR__)
  @javac System.find_executable("javac")
  @opts [env_id: "00000000-0000-0000-0000-0000000000e1", now: ~U[2026-04-10 12:00:00Z]]

  test "the UDAF fixture is the oracle's 200 funnels" do
    json = Oracle.to_json(Oracle.generate(192, 200))
    Golden.text!("doris", "udf", "funnel_oracle.json", json)
    assert length(Jason.decode!(json)) == 200
  end

  unless @javac, do: @tag(skip: "no JDK on PATH (native/doris-udf/mise.toml)")

  test "the ket_funnel UDAF matches the oracle on every fixture funnel" do
    jar = Path.join(System.tmp_dir!(), "ket-udf-#{System.unique_integer([:positive])}.jar")

    {out, code} =
      System.cmd("sh", [Path.join(@root, "native/doris-udf/build.sh"), "golden"],
        env: [{"KET_UDF_JAR", jar}],
        stderr_to_stdout: true
      )

    File.rm(jar)
    assert code == 0, out
    assert out =~ "ket_funnel golden: 200/200 match"
  end

  test "Doris funnels fold through ket_funnel with the mode and per-level exclusion masks" do
    ast = %{
      "kind" => "funnel",
      "date_range" => %{"from" => "-30d", "to" => nil, "timezone" => "UTC"},
      "series" => [%{"event" => "a"}, %{"event" => "b"}, %{"event" => "c"}],
      "funnel" => %{
        "order" => "ordered",
        "exclusions" => [%{"event" => "x", "from_step" => 1, "to_step" => 2}]
      }
    }

    {:ok, [c | _]} = Ket.Analytics.with_backend(:doris, fn -> Query.compile(ast, @opts) end)
    sql = Compat.rewrite(c.sql)

    assert sql =~ ~r/ket_funnel\(.*, cast\(0 AS TINYINT\), \x27\d+,\d+,\d+\x27\) AS st/
    assert sql =~ "'0,8,0'"
    refute sql =~ "arrayFold"
    # ket_canon is refused (capability_missing) until the canonical-id join (#198)
    assert Compat.unsupported(sql) == ["ket_canon"]
  end
end
