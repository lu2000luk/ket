defmodule Ket.Otel.Forward.PreviewGoldenTest do
  # #402: the sample statements of forward_rules.preview per analytics dialect, pinned in
  # test/support/golden/<dialect>/otel (KET_GOLDEN_UPDATE=1 rewrites them); ClickHouse and DuckDB also run them in
  # Ket.Otel.Forward.PreviewTest.
  use ExUnit.Case, async: true

  alias Ket.Analytics
  alias Ket.Analytics.Dialect
  alias Ket.Analytics.Doris.Compat
  alias Ket.Otel.Forward.Preview
  alias Ket.Test.Golden

  @ed {"00000000-0000-0000-0000-000000000001", "ket"}
  @args %{from: ~U[2026-11-01 10:00:00Z], to: ~U[2026-11-01 10:15:00Z], limit: 200}

  for kind <- [:traces, :logs, :metrics, :count] do
    test "#{kind}" do
      args = Map.put(@args, :signal, :logs)
      build = fn -> Preview.statement(unquote(kind), @ed, args) end
      Golden.check!("otel", {:forward_preview, unquote(kind)}, fn -> [build.()] end)

      sql =
        Analytics.with_backend(:doris, fn ->
          Dialect.rewrite(Analytics.dialect(), build.().sql)
        end)

      assert Compat.unsupported(IO.iodata_to_binary(sql)) == []
    end
  end
end
