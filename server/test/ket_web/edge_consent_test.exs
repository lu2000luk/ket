defmodule KetWeb.EdgeConsentTest do
  # consent at the edge end to end: region from a trusted geo header, enforcement before the WAL, warnings
  use Ket.RepoCase, async: false

  import Plug.Conn
  import Plug.Test

  alias Ket.Ingest.{RateLimit, Region}
  alias Ket.{IngestWALMemory, Keys, Tenancy}

  defmodule Lookup do
    @behaviour Ket.Ingest.Region
    @impl true
    def lookup("198.51.100." <> _), do: "us-ca"
    def lookup(_), do: nil
  end

  setup do
    {:ok, org} = Tenancy.create_org(%{slug: "acme", name: "Acme"})
    {:ok, prj} = Tenancy.create_project(%{org_id: org.id, slug: "app", name: "App"})

    {:ok, env} =
      Tenancy.create_environment(%{
        project_id: prj.id,
        slug: "prod",
        name: "P",
        kind: :production
      })

    {:ok, pk, _} = Keys.issue(%{kind: :pk, org_id: org.id, env_id: env.id, name: "pk"})
    {:ok, sk, _} = Keys.issue(%{kind: :sk, org_id: org.id, env_id: env.id, name: "sk"})

    IngestWALMemory.reset()
    :ets.delete_all_objects(RateLimit.table())
    :ets.delete_all_objects(:ket_ingest_dedup)

    old = Application.get_env(:ket, :ingest, [])

    Application.put_env(
      :ket,
      :ingest,
      Keyword.merge(old,
        trusted_proxies: ["127.0.0.1"],
        region_header: "CF-IPCountry",
        region_subdivision_header: "cf-region-code"
      )
    )

    on_exit(fn -> Application.put_env(:ket, :ingest, old) end)
    %{pk: pk, sk: sk, env: env}
  end

  defp send_events(key, events, headers) do
    body = Jason.encode!(%{"events" => events})

    [{"authorization", "Bearer " <> key}, {"content-type", "application/json"} | headers]
    |> Enum.reduce(conn(:post, "/i/v1/batch", body), fn {k, v}, c -> put_req_header(c, k, v) end)
    |> KetWeb.PathDispatch.call(KetWeb.PathDispatch.init([]))
  end

  defp events(n, consent \\ nil) do
    for i <- 1..n do
      e = %{"event" => "view", "anonymous_id" => "a#{i}", "properties" => %{"utm_source" => "x"}}
      if consent, do: Map.put(e, "consent", consent), else: e
    end
  end

  # the WAL rows are {event, enrichment columns}
  defp appended,
    do: IngestWALMemory.appended() |> Enum.flat_map(&elem(&1, 1)) |> Enum.map(&elem(&1, 0))

  test "EEA visitor without a choice: nothing reaches the WAL, the drops are warnings", %{pk: pk} do
    conn = send_events(pk, events(3), [{"cf-ipcountry", "DE"}])
    assert conn.status == 200

    assert Jason.decode!(conn.resp_body) ==
             %{
               "accepted" => 0,
               "rejected" => [],
               "duplicate" => false,
               "warnings" => %{"consent_dropped" => 3},
               "cfg_version" => 0
             }

    assert appended() == []
  end

  test "US visitor: kept with every purpose", %{pk: pk} do
    conn = send_events(pk, events(2), [{"cf-ipcountry", "US"}, {"cf-region-code", "CA"}])
    assert %{"accepted" => 2} = Jason.decode!(conn.resp_body)
    assert Enum.map(appended(), &elem(&1, 6)) == [0x1F, 0x1F]
  end

  test "a mixed batch: only the events without analytics are dropped", %{pk: pk} do
    batch = events(1, 0x4001) ++ events(1, 0x4000) ++ events(1, 0x4003)
    conn = send_events(pk, batch, [{"cf-ipcountry", "FR"}])

    assert %{"accepted" => 2, "warnings" => %{"consent_dropped" => 1}} =
             Jason.decode!(conn.resp_body)

    [a, b] = appended()
    # marketing denied on the first one only
    assert {:json.decode(elem(a, 8)), :json.decode(elem(b, 8))} == {%{}, %{"utm_source" => "x"}}
  end

  test "unknown region is the strictest mode; server keys are not region-bound", %{pk: pk, sk: sk} do
    assert %{"accepted" => 0} = Jason.decode!(send_events(pk, events(1), []).resp_body)

    assert %{"accepted" => 0} =
             Jason.decode!(send_events(pk, events(1), [{"cf-ipcountry", "XX"}]).resp_body)

    assert %{"accepted" => 1} = Jason.decode!(send_events(sk, events(1), []).resp_body)
  end

  test "Sec-GPC denies marketing", %{pk: pk} do
    send_events(pk, events(1), [{"cf-ipcountry", "US"}, {"sec-gpc", "1"}])
    assert [e] = appended()
    assert elem(e, 6) == 0x1D
    assert :json.decode(elem(e, 8)) == %{}
  end

  test "an env override (GB opt_out) applies to the next request", %{pk: pk, env: env} do
    assert %{"accepted" => 0} =
             Jason.decode!(send_events(pk, events(1), [{"cf-ipcountry", "GB"}]).resp_body)

    {:ok, _} =
      Ket.Ops.run(
        "consent_configs.update",
        %Ket.Actor{kind: :system, id: "system", org_id: env_org(env)},
        %{
          "env_id" => env.id,
          "region_overrides" => %{"GB" => "opt_out"}
        }
      )

    assert %{"accepted" => 1} =
             Jason.decode!(send_events(pk, events(1), [{"cf-ipcountry", "GB"}]).resp_body)
  end

  defp env_org(env), do: Tenancy.get_project(env.project_id).org_id

  describe "Region.resolve/3" do
    test "the header is read only from a trusted peer, with an optional subdivision" do
      h = [{"cf-ipcountry", "us"}, {"cf-region-code", "ca"}]
      assert Region.resolve({127, 0, 0, 1}, h, "1.2.3.4") == "US-CA"
      assert Region.resolve({127, 0, 0, 1}, [{"cf-ipcountry", "DE"}], "1.2.3.4") == "DE"
      assert Region.resolve({10, 0, 0, 1}, h, "1.2.3.4") == nil
      assert Region.resolve({127, 0, 0, 1}, [{"cf-ipcountry", "T1"}], "1.2.3.4") == nil
      assert Region.resolve({127, 0, 0, 1}, [{"cf-ipcountry", "Germany"}], "1.2.3.4") == nil
    end

    test "duplicate geo headers: the last one (the proxy's, appended after the client's) wins" do
      h = [{"cf-ipcountry", "US"}, {"cf-ipcountry", "DE"}]
      assert Region.resolve({127, 0, 0, 1}, h, "1.2.3.4") == "DE"
    end

    test "without a header the pluggable lookup (GeoIP) decides" do
      Application.put_env(
        :ket,
        :ingest,
        Keyword.put(Application.get_env(:ket, :ingest), :region_lookup, Lookup)
      )

      assert Region.resolve({10, 0, 0, 1}, [], "198.51.100.9") == "US-CA"
      assert Region.resolve({10, 0, 0, 1}, [], "192.0.2.1") == nil
      assert Region.resolve({127, 0, 0, 1}, [{"cf-ipcountry", "DE"}], "198.51.100.9") == "DE"
    end
  end
end
