defmodule Ket.Analytics.HealthTest do
  # #553 (26 §10.3): the analytics group of the KRM self-report, `Ket.Analytics.health/1`, on each shared-suite
  # backend (Doris: its SHOW rows golden in Ket.Krm.SelfReportTest).
  use Ket.AnalyticsCase

  alias Ket.Krm.SelfReport
  alias Ket.QueryFixture, as: F

  setup_all do
    fx = F.setup_db()
    on_exit(fn -> F.drop(fx) end)
    %{fx: fx}
  end

  test "the backend's own metrics, labelled with the backend in the self-report", %{
    fx: fx,
    backend: backend
  } do
    health = Ket.Analytics.health(conn: fx.w, database: fx.db)
    names = health |> Enum.map(&elem(&1, 0)) |> MapSet.new()

    assert Enum.all?(health, fn {name, labels, value} ->
             String.starts_with?(name, "ket.analytics.") and is_map(labels) and is_number(value)
           end)

    case backend do
      :clickhouse ->
        assert "ket.analytics.queries.running" in names
        assert "ket.analytics.memory" in names
        assert "ket.analytics.replication_queue" in names

      :duckdb ->
        assert "ket.analytics.memory" in names
        assert "ket.analytics.memory.limit" in names
        assert "ket.analytics.queue" in names
    end

    {points, _} =
      SelfReport.collect(SelfReport.init(),
        app_db: false,
        analytics: [conn: fx.w, database: fx.db]
      )

    assert Enum.any?(points, fn {name, _kind, _unit, labels, _} ->
             String.starts_with?(name, "ket.analytics.") and
               labels["backend"] == to_string(backend)
           end)
  end
end
