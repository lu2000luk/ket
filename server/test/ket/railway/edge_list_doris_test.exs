defmodule Ket.Railway.EdgeListDorisTest do
  # #568 (27 §11.2) on Doris (R-25: no server, goldens): the edge log list with every filter and the cursor after
  # the Doris rewrite, with nothing left that Doris lacks. ClickHouse and DuckDB run it live in Ket.Railway.EdgeTest.
  use ExUnit.Case, async: true

  alias Ket.Analytics.Doris.Compat
  alias Ket.Railway.EdgeList
  alias Ket.Test.Golden

  test "the edge log list renders for Doris" do
    out = Compat.rewrite(EdgeList.list_sql(EdgeList.all_conds()))
    assert Compat.unsupported(out) == []
    Golden.text!("doris", "railway", "edge_list.sql", "-- list\n#{String.trim(out)};\n")
  end
end
