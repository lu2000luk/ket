defmodule Ket.Obs.LogQLGoldenTest do
  # #404 (21 §5.3.3, 11 §8): the SQL every LogQL construct of the subset compiles to, per analytics dialect, pinned
  # in test/support/golden/<dialect>/obs (KET_GOLDEN_UPDATE=1 rewrites them), and the refused constructs. Doris has
  # no server in the tests (R-25): its goldens and the Compat check are its proof; ClickHouse and DuckDB also run
  # them in KetWeb.ObsLokiEsTest.
  use ExUnit.Case, async: true

  alias Ket.Analytics
  alias Ket.Analytics.Dialect
  alias Ket.Analytics.Doris.Compat
  alias Ket.Obs.LogQL
  alias Ket.Obs.LogQL.Parser
  alias Ket.Test.Golden
  alias Ket.Test.LogQLCases, as: Cases

  @window %{from: ~U[2026-11-01 10:00:00Z], to: ~U[2026-11-01 12:00:00Z]}
  @opts [database: "ket"]

  defp env, do: Ket.ID.encode("env", <<1::128>>)

  defp check(name, fun) do
    stmts = Golden.check!("obs", name, fn -> LogQL.recorded(fun) end)
    assert is_list(stmts) and stmts != [], "#{inspect(name)}: #{inspect(stmts)}"

    for stmt <- Analytics.with_backend(:doris, fn -> LogQL.recorded(fun) end) do
      sql =
        Analytics.with_backend(:doris, fn -> Dialect.rewrite(Analytics.dialect(), stmt.sql) end)

      assert Compat.unsupported(IO.iodata_to_binary(sql)) == [],
             "#{inspect(name)}: no Doris equivalent"
    end
  end

  test "log queries: every selector, line filter, parser, label filter and formatter" do
    for q <- Cases.logs(), dir <- [:backward, :forward] do
      check({:logql, q, dir}, fn ->
        LogQL.query(env(), q, %{mode: :range, window: @window, limit: 100, direction: dir}, @opts)
      end)
    end
  end

  test "metric queries: every range function and aggregation, on the store and in Ket" do
    for q <- Cases.metrics() do
      check({:logql, q}, fn ->
        LogQL.query(env(), q, %{mode: :range, window: @window, step_ms: 300_000}, @opts)
      end)
    end

    check({:logql, :instant}, fn ->
      LogQL.query(
        env(),
        ~s'sum by (level) (count_over_time({service_name="checkout"}[1h]))',
        %{mode: :instant, time: @window.to},
        @opts
      )
    end)
  end

  test "labels, label values, series and stats" do
    check({:logql, :labels}, fn -> LogQL.labels(env(), %{window: @window}, @opts) end)

    for label <- ["service_name", "level", "order_id", "event"],
        sel <- [nil, ~s({service_name="checkout"}), ~s({__ket__="events"})] do
      check({:logql, :label_values, label, sel}, fn ->
        LogQL.label_values(env(), label, %{window: @window, query: sel}, @opts)
      end)
    end

    for sel <- [
          ~s({service_name="checkout"}),
          ~s({__ket__="events"}),
          ~s({__ket__="requests", status="500"})
        ] do
      check({:logql, :series, sel}, fn -> LogQL.series(env(), [sel], @window, @opts) end)
      check({:logql, :stats, sel}, fn -> LogQL.stats(env(), sel, @window, @opts) end)
    end
  end

  test "every case parses; the refused constructs are invalid_input naming them" do
    for q <- Cases.logs() ++ Cases.metrics(), do: assert({:ok, _} = Parser.parse(q), q)

    for q <- Cases.unsupported() do
      assert {:error, %Ket.Error{code: :invalid_input}} =
               LogQL.recorded(fn ->
                 LogQL.query(env(), q, %{mode: :range, window: @window, step_ms: 300_000}, @opts)
               end),
             q
    end

    assert {:error, %Ket.Error{details: %{unsupported: "pattern"}}} =
             Parser.parse(~s({a="b"} | pattern "<_>"))
  end

  test "a filter on a masked label is forbidden" do
    opts = @opts ++ [mask_pii: true, masked_keys: MapSet.new()]

    for q <- [
          ~s({user_id="u1"}),
          ~s({service_name="a"} | json | user_email="x"),
          ~s'sum by (enduser_id) (rate({service_name="a"}[5m]))'
        ] do
      assert {:error, %Ket.Error{code: :forbidden}} =
               LogQL.recorded(fn ->
                 LogQL.query(env(), q, %{mode: :range, window: @window}, opts)
               end),
             q
    end
  end
end
