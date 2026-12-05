defmodule KetWeb.ClientIPTest do
  # 12 §3.2/§3.4 through the public listener's first plug: the client address reaches API-key IP allowlists and
  # audit entries on /api/v1, `/_ket/whoami` and `proxy_settings.*`. App env and the key cache: not async.
  use Ket.RepoCase, async: false

  alias Ket.Audit.Entry
  alias Ket.Keys
  alias Ket.Proxy.Ranges
  alias Ket.Tenancy
  alias Ket.Tenancy.{Member, Membership}

  setup do
    boot = Application.get_env(:ket, :boot)
    ingest = Application.get_env(:ket, :ingest)

    on_exit(fn ->
      Application.put_env(:ket, :boot, boot)
      Application.put_env(:ket, :ingest, ingest)
      Ranges.put(Ranges.bundled())
    end)

    put(:boot, trusted_proxies: [])
    put(:ingest, trusted_proxies: [])

    {:ok, org} = Tenancy.create_org(%{slug: "acme", name: "Acme"})
    m = Repo.insert!(%Member{email: "o@example.com", name: "Owner"})
    Repo.insert!(%Membership{org_id: org.id, member_id: m.id, role: "owner"})
    exp = DateTime.utc_now() |> DateTime.add(86_400) |> DateTime.truncate(:second)

    pat = fn allow ->
      {:ok, token, _} =
        Keys.issue(%{
          kind: :pat,
          org_id: org.id,
          member_id: m.id,
          name: "p",
          expires_at: exp,
          surfaces: ["rest"],
          ip_allow: allow
        })

      {"authorization", "Bearer " <> token}
    end

    %{org: org, pat: pat}
  end

  defp put(app_key, kv),
    do:
      Application.put_env(
        :ket,
        app_key,
        Keyword.merge(Application.get_env(:ket, app_key, []), kv)
      )

  # Plug.Test peers are 127.0.0.1
  defp req(method, path, headers, body \\ nil) do
    conn = Plug.Test.conn(method, path, body && Jason.encode!(body))

    headers
    |> Enum.reduce(conn, fn {k, v}, c -> Plug.Conn.put_req_header(c, k, v) end)
    |> then(
      &if(body, do: Plug.Conn.put_req_header(&1, "content-type", "application/json"), else: &1)
    )
    |> KetWeb.PathDispatch.call(KetWeb.PathDispatch.init([]))
  end

  test "API-key IP allowlists and audit entries see the client IP behind a trusted proxy", c do
    key = c.pat.(["203.0.113.0/24"])
    xff = {"x-forwarded-for", "198.51.100.9, 203.0.113.7"}
    path = "/api/v1/orgs/#{c.org.id}/admin/network"

    # not trusted: the peer (127.0.0.1) is the client, outside the allowlist; the header changes nothing
    assert req(:get, path, [key, xff]).status == 401

    put(:boot, trusted_proxies: ["private"])
    conn = req(:get, path, [key, xff])
    assert conn.status == 200
    body = Jason.decode!(conn.resp_body)

    assert %{
             "peer" => "127.0.0.1",
             "trusted" => true,
             "preset" => "private",
             "header" => "x-forwarded-for",
             "client_ip" => "203.0.113.7"
           } = body["request"]

    assert Enum.find(body["presets"], &(&1["name"] == "private"))["active"]

    conn =
      req(:patch, path, [key, xff, {"x-forwarded-proto", "https"}], %{
        "geo_source" => "headers",
        "trusted_proxies" => ["private"]
      })

    assert conn.status == 200
    assert Application.get_env(:ket, :boot)[:geo_source] == :headers

    entry = Repo.one!(from(e in Entry, where: e.op == "proxy_settings.update"))
    assert entry.ip == "203.0.113.7"

    # a key without the client in its allowlist
    assert req(:get, path, [c.pat.(["192.0.2.0/24"]), xff]).status == 401
  end

  test "GET /_ket/whoami: any key or session; the peer, trust, header, client, scheme and geo",
       c do
    assert req(:get, "/_ket/whoami", []).status == 401
    assert req(:get, "/_ket/whoami", [{"authorization", "Bearer nope"}]).status == 401

    key = c.pat.([])
    conn = req(:get, "/_ket/whoami", [key, {"x-forwarded-for", "203.0.113.7"}])
    assert conn.status == 200
    assert Plug.Conn.get_resp_header(conn, "cache-control") == ["no-store"]

    assert Jason.decode!(conn.resp_body) == %{
             "peer" => "127.0.0.1",
             "trusted" => false,
             "preset" => nil,
             "presets" => [],
             "header" => nil,
             "client_ip" => "127.0.0.1",
             "scheme" => nil,
             "geo" => nil
           }

    put(:boot,
      trusted_proxies: ["127.0.0.1"],
      client_ip_headers: ["cf-connecting-ip"],
      geo_headers: :cloudflare
    )

    conn =
      req(:get, "/_ket/whoami", [
        key,
        {"cf-connecting-ip", "2001:db8::5"},
        {"cf-ipcountry", "de"},
        {"cf-ipcity", "Berlin"},
        {"x-forwarded-proto", "https"}
      ])

    assert %{
             "trusted" => true,
             "header" => "cf-connecting-ip",
             "client_ip" => "2001:db8::5",
             "scheme" => "https",
             "geo" => %{"country_code" => "DE", "city" => "Berlin"}
           } = Jason.decode!(conn.resp_body)

    assert conn.scheme == :https
    assert conn.remote_ip == {0x2001, 0xDB8, 0, 0, 0, 0, 0, 5}
    assert conn.private[:ket_peer_ip] == {127, 0, 0, 1}
  end

  test "refresh_ranges is refused with auto-update off", c do
    put(:boot, proxy_ranges_auto_update: false)
    conn = req(:post, "/api/v1/orgs/#{c.org.id}/admin/network/refresh", [c.pat.([])], %{})
    assert conn.status == 503
  end
end
