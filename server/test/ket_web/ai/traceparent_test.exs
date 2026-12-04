defmodule KetWeb.AI.TraceparentTest do
  # #235 (12 §6.2): an AI proxy request's W3C `traceparent` gives ai_requests.trace_id (unless `ket-trace-id` is
  # set) and span_id, so the customer's OTel trace links to the AI call.
  use ExUnit.Case, async: true

  import Plug.Test

  alias KetWeb.AI.Proxy

  test "parses a valid traceparent, lowercase; anything else is nil" do
    assert Proxy.traceparent("00-0AF7651916CD43DD8448EB211C80319C-B7AD6B7169203331-01") ==
             {"0af7651916cd43dd8448eb211c80319c", "b7ad6b7169203331"}

    for bad <- [
          nil,
          "",
          "00-00000000000000000000000000000000-b7ad6b7169203331-01",
          "00-0af7651916cd43dd8448eb211c80319c-0000000000000000-01",
          "00-0af7651916cd43dd8448eb211c80319g-b7ad6b7169203331-01",
          "00-0af7651916cd43dd8448eb211c80319c-b7ad6b7169203331"
        ] do
      assert Proxy.traceparent(bad) == {nil, nil}, inspect(bad)
    end
  end

  test "observe fields take the trace and span; ket-trace-id wins for the trace" do
    tp = "00-0af7651916cd43dd8448eb211c80319c-b7ad6b7169203331-01"
    auth = %{kind: :sk, env_id: "env_x", key_id: "key_x"}
    req = %{body: %{}}

    conn = :post |> conn("/ai/v1/chat/completions") |> Plug.Conn.put_req_header("traceparent", tp)
    f = Proxy.observe_fields(conn, auth, req)
    assert {f.trace_id, f.span_id} == {"0af7651916cd43dd8448eb211c80319c", "b7ad6b7169203331"}

    f = Proxy.observe_fields(Plug.Conn.put_req_header(conn, "ket-trace-id", "mine"), auth, req)
    assert {f.trace_id, f.span_id} == {"mine", "b7ad6b7169203331"}
  end
end
