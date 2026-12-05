defmodule Ket.Traces.SourceTest do
  # Owner feedback 2026-12-05: the request source of a kept trace (Ket.Traces.Vars.source/1), set in the request's
  # variables and stored on the summary row; rows stored before the column read as other.
  use ExUnit.Case, async: true

  alias Ket.Ingest.EnvConfig
  alias Ket.Traces.{Store, Vars}

  test "classifies dashboard, AI proxy, custom routes, scripts and the rest" do
    assert Vars.source(%{"auth.kind" => "session", "request.type" => "api"}) == "dashboard"
    # a dashboard session wins over the path (the AI playground is the dashboard)
    assert Vars.source(%{"auth.kind" => "session", "request.type" => "ai"}) == "dashboard"
    assert Vars.source(%{"auth.kind" => "sk", "request.type" => "ai"}) == "ai_proxy"

    assert Vars.source(%{
             "auth.kind" => "pk",
             "request.type" => "computed",
             "request.route" => "/c/v1/fn/billing/charge"
           }) == "custom_route"

    assert Vars.source(%{"auth.kind" => "script", "request.type" => "api"}) == "scripts"
    assert Vars.source(%{"auth.kind" => "none", "request.type" => "webhook"}) == "scripts"
    assert Vars.source(%{"auth.kind" => "pk", "request.type" => "ingest"}) == "other"
    assert Vars.source(%{"auth.kind" => "pat", "request.type" => "api"}) == "other"
    assert Vars.source(%{}) == "other"
    assert Enum.sort(Vars.sources()) == ~w(ai_proxy custom_route dashboard other scripts)
    assert Map.has_key?(Vars.schema(), "request.source")
  end

  test "the summary row stores the source of the request's variables" do
    base = %{
      env_id: nil,
      request_id: Ket.ID.generate("req"),
      trace_id: <<1::128>>,
      root_span_id: <<1::64>>,
      parent_span_id: nil,
      tracestate: nil,
      start_unix_ns: System.os_time(:nanosecond),
      duration_ns: 1_000_000,
      ttfb_ns: 500_000,
      response_end_ns: nil,
      recording: :full,
      spans: [],
      links: []
    }

    build = fn vars ->
      {summary, _} =
        Store.build(Map.put(base, :vars, vars), %{reason: :sampled}, EnvConfig.default())

      summary.source
    end

    assert build.(%{"request.type" => "ai"}) == "ai_proxy"
    assert build.(%{"request.source" => "dashboard", "request.type" => "ai"}) == "dashboard"
    assert build.(%{"request.type" => "flags"}) == "other"
  end
end
