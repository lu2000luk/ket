defmodule Ket.Otel.Forward.PreviewTest do
  # #402: forward_rules.preview over stored items on every shared-suite backend (ClickHouse, DuckDB): the collector
  # fixtures as the receiver stores them come back as the entries the forwarders would see. Doris runs the same
  # statements through its goldens (Ket.Otel.Forward.PreviewGoldenTest).
  use Ket.AnalyticsCase, repo: true

  alias Ket.Compliance.PII.Policy
  alias Ket.Fixtures.Otlp
  alias Ket.Ingest.Rows
  alias Ket.{Keys, Ops}
  alias Ket.Otel.{Decode, Normalize, Settings}
  alias Ket.QueryFixture, as: F
  alias Ket.Test.ConnectorsFixture

  setup_all do
    fx = F.setup_db()
    on_exit(fn -> F.drop(fx) end)
    %{fx: fx}
  end

  setup %{fx: fx} do
    c = ConnectorsFixture.tenancy()

    {:ok, _} =
      Ops.run("integrations.create", c.admin, %{
        org_id: c.org,
        project_id: c.project,
        kind: "otlp",
        name: "collector",
        config: %{"endpoint" => "https://otlp.example.com"},
        credentials: %{}
      })

    at = System.os_time(:second) - 300
    for s <- [:traces, :logs, :metrics], do: write!(fx, c, s, at)
    Map.put(c, :at, at)
  end

  defp entries(c, signal, at) do
    {:ok, msg} = Decode.decode(signal, :json, Otlp.json_body(signal, at * 1_000_000_000))

    ctx = %{
      env_id: c.env,
      format: :json,
      verified: 1,
      policy: Policy.default(),
      settings: Settings.defaults(),
      retention: %{otel: 14, otel_metrics: 90},
      now_ms: System.os_time(:millisecond)
    }

    Normalize.run(signal, msg, ctx).entries
  end

  defp write!(fx, c, signal, at) do
    [e | _] = entries = entries(c, signal, at)
    table = Rows.table(e)
    {_n, data} = Rows.encode(table, c.env, entries)

    :ok =
      Ket.Analytics.insert_encoded("#{fx.db}.#{table}", data,
        columns: Rows.columns(table),
        conn: fx.w
      )
  end

  defp preview(c, input, actor \\ nil) do
    input = Map.merge(%{"env_id" => c.env, "destination" => "collector"}, input)
    opts = [conn: c.fx.r, database: c.fx.db]
    Ops.run("forward_rules.preview", actor || c.admin, input, opts)
  end

  test "stored items run through the rules, with the rate they would have", c do
    {:ok, p} = preview(c, %{"rule" => %{}, "sample" => %{"minutes" => 60, "limit" => 300}})

    want =
      for s <- [:traces, :logs, :metrics], into: %{}, do: {"#{s}", length(entries(c, s, c.at))}

    assert Enum.frequencies_by(p.items, & &1.signal) == want
    assert Enum.all?(p.items, &(&1.after == &1.before))
    assert p.sent == length(p.items)

    for %{signal: s} = e <- p.estimate do
      assert_in_delta e.received_per_s, want[s] / 3600, 0.001
      assert_in_delta e.items_per_s, want[s] / 3600, 0.001
      assert e.bytes_per_s > 0
    end

    root = Enum.find(p.items, &(&1.name == "POST /cart/checkout"))
    assert root.before["duration_ms"] == 250.0
    assert root.before["attributes"]["http.response.status_code"] == 200
    assert DateTime.to_unix(root.time) == c.at

    kinds = for %{signal: "metrics"} = i <- p.items, uniq: true, do: i.before["kind"]
    assert "histogram" in kinds
    parity(Enum.sort(for i <- p.items, do: {i.name, i.before["attributes"]}), :forward_preview)
  end

  test "drafts drop, exclude and need the right to read telemetry", c do
    drafts = [
      %{
        "name" => "no errors",
        "signals" => ["traces"],
        "filter" => ~s(status == "error"),
        "sample_pct" => 0,
        "keep_errors" => false
      },
      %{"signals" => ["traces"], "attributes" => [%{"op" => "keep_only", "keys" => ["http.*"]}]}
    ]

    {:ok, p} = preview(c, %{"rules" => drafts, "sample" => %{"minutes" => 60}})
    assert {p.matched, p.sampled_out, p.sent} == {3, 1, 2}
    assert [%{rule: "no errors", after: nil}] = Enum.filter(p.items, &(&1.dropped_by == "sample"))
    root = Enum.find(p.items, &(&1.name == "POST /cart/checkout"))
    assert Enum.all?(Map.keys(root.after["attributes"]), &String.starts_with?(&1, "http."))

    {:ok, token, _} =
      Keys.issue(%{
        kind: :sk,
        org_id: c.org,
        env_id: c.env,
        name: "ops",
        scopes: ["integrations:read"]
      })

    {:ok, actor} = Keys.authenticate(token)
    assert {:error, %{code: :forbidden}} = preview(c, %{"rule" => %{}}, actor)

    body = Otlp.json(:logs, c.at * 1_000_000_000)

    assert {:ok, %{estimate: nil}} =
             preview(c, %{"rule" => %{}, "sample" => %{"otlp" => body}}, actor)
  end
end
