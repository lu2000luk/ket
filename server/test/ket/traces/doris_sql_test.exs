defmodule Ket.Traces.DorisSQLTest do
  # #258 (13 §18) on Doris (R-25: no server, goldens): the request trace reads (list with every filter and the
  # cursor, get per id form, the span and invocation statements, #583: the Cloudflare joins) after the Doris rewrite,
  # with nothing left that Doris lacks. ClickHouse and DuckDB run the same statements live in Ket.Traces.StoreTest.
  use ExUnit.Case, async: true

  alias Ket.Analytics.Doris.Compat
  alias Ket.Cloudflare.Edge
  alias Ket.Test.Golden
  alias Ket.Traces.{Read, Workers}

  test "the request trace statements render for Doris" do
    {:ok, by_req, _} = Read.lookup(Ket.ID.generate("req"), [])
    {:ok, by_trace, _} = Read.lookup(String.duplicate("ab", 16), [])
    {:ok, by_client, _} = Read.lookup("cli-1", [])
    {:ok, by_ray, _} = Read.lookup("8f3a1c2d4e5f6071-FRA", [])

    statements = [
      {"list", Read.list_sql(Read.all_conds())},
      {"get_request", Read.get_sql(by_req)},
      {"get_trace", Read.get_sql(by_trace)},
      {"get_client", Read.get_sql(by_client)},
      {"get_ray", Read.get_sql(by_ray)},
      {"spans", Read.spans_sql()},
      {"worker_spans", Read.worker_spans_sql()},
      {"parent_ray", Workers.parent_sql()},
      {"cloudflare_events", Edge.events_sql()},
      {"invocations", Read.invocations_sql()}
    ]

    text =
      Enum.map_join(statements, "\n", fn {name, sql} ->
        out = Compat.rewrite(sql)
        assert Compat.unsupported(out) == [], "#{name}: #{inspect(Compat.unsupported(out))}"
        "-- #{name}\n#{String.trim(out)};\n"
      end)

    Golden.text!("doris", "request_traces", "read.sql", text)
  end
end
