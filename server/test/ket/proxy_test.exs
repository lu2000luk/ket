defmodule Ket.ProxyTest do
  # 12 §3 (#231): trust, client IP headers, presets, geo and the ranges. Node-global app env and persistent terms:
  # not async.
  use Ket.RepoCase, async: false
  use ExUnitProperties

  import ExUnit.CaptureLog

  alias Ket.Config
  alias Ket.Config.Instance
  alias Ket.Ingest.{Enrich, EnvConfig, Region}
  alias Ket.Proxy
  alias Ket.Proxy.{CIDR, Parse, Presets, Ranges}
  alias Ket.Proxy.Jobs.RefreshRanges

  @cf_peer {173, 245, 48, 1}
  @fastly_peer {151, 101, 1, 1}
  @lb {10, 0, 0, 2}

  setup do
    boot = Application.get_env(:ket, :boot)
    ingest = Application.get_env(:ket, :ingest)

    on_exit(fn ->
      Application.put_env(:ket, :boot, boot)
      Application.put_env(:ket, :ingest, ingest)
      Ranges.put(Ranges.bundled())
      System.delete_env("KET_INGEST_TRUSTED_PROXIES")
    end)

    put_ingest(trusted_proxies: [], region_header: nil, region_subdivision_header: nil)
    :ok
  end

  defp put_boot(kv),
    do: Application.put_env(:ket, :boot, Keyword.merge(Application.get_env(:ket, :boot, []), kv))

  defp put_ingest(kv),
    do:
      Application.put_env(
        :ket,
        :ingest,
        Keyword.merge(Application.get_env(:ket, :ingest, []), kv)
      )

  defp trust(entries, extra \\ []), do: put_boot([trusted_proxies: entries] ++ extra)

  defp ip(text) do
    {:ok, ip} = :inet.parse_strict_address(to_charlist(text))
    ip
  end

  defp client(peer, headers), do: Proxy.ntoa(Proxy.resolve(peer, headers).client)

  describe "X-Forwarded-For and Forwarded parsing (fixtures)" do
    test "XFF: merged lines, rightmost untrusted, all trusted the leftmost, garbage yields nothing" do
      trust(["10.0.0.0/8"])

      for {headers, want} <- [
            {[{"x-forwarded-for", "1.2.3.4"}], "1.2.3.4"},
            {[{"x-forwarded-for", "6.6.6.6, 1.2.3.4, 10.1.1.1"}], "1.2.3.4"},
            # two header lines are one list, in order
            {[{"x-forwarded-for", "6.6.6.6"}, {"x-forwarded-for", "1.2.3.4, 10.9.9.9"}],
             "1.2.3.4"},
            {[{"x-forwarded-for", "10.1.1.1, 10.2.2.2"}], "10.1.1.1"},
            {[{"x-forwarded-for", "1.2.3.4:5678"}], "1.2.3.4"},
            {[{"x-forwarded-for", "[2001:db8::7]:443"}], "2001:db8::7"},
            {[{"x-forwarded-for", "2001:db8::7"}], "2001:db8::7"},
            # a client-sent entry left of garbage is never reached
            {[{"x-forwarded-for", "9.9.9.9, not-an-ip"}], "10.0.0.2"},
            {[{"x-forwarded-for", "1.2.3"}], "10.0.0.2"},
            {[{"x-forwarded-for", ""}], "10.0.0.2"},
            {[], "10.0.0.2"}
          ] do
        assert client(@lb, headers) == want, inspect(headers)
      end
    end

    test "Forwarded: RFC 7239 elements, quoting, ports, case, unknown and obfuscated nodes" do
      trust(["10.0.0.0/8"])
      ref = :telemetry_test.attach_event_handlers(self(), [[:ket, :proxy, :unknown_client]])

      for {value, want} <- [
            {"for=192.0.2.60;proto=http;by=203.0.113.43", "192.0.2.60"},
            {~s(For="[2001:db8:cafe::17]:4711"), "2001:db8:cafe::17"},
            {"for=192.0.2.43, for=198.51.100.17", "198.51.100.17"},
            {"for=192.0.2.43, for=10.0.0.9", "192.0.2.43"},
            {~s(for="192.0.2.43:80";proto=https), "192.0.2.43"},
            {"FOR=192.0.2.1", "192.0.2.1"},
            # client unknown: the last trusted hop
            {"for=unknown, for=10.0.0.9", "10.0.0.9"},
            {"for=_hidden", "10.0.0.2"},
            # no for=, or garbage: the header yields nothing (the peer)
            {"by=10.0.0.1", "10.0.0.2"},
            {"for=999.1.1.1", "10.0.0.2"}
          ] do
        assert client(@lb, [{"forwarded", value}]) == want, value
      end

      assert_received {[:ket, :proxy, :unknown_client], ^ref, %{count: 1}, %{header: "forwarded"}}

      # Forwarded comes before X-Forwarded-For in the auto order; its proto sets the scheme
      r =
        Proxy.resolve(@lb, [
          {"x-forwarded-for", "5.5.5.5"},
          {"forwarded", "for=7.7.7.7;proto=https"}
        ])

      assert {Proxy.ntoa(r.client), r.header, r.scheme} == {"7.7.7.7", "forwarded", "https"}
    end

    test "Parse.addr and viewer_address" do
      assert Parse.addr(~s("[::1]:80")) == {:ok, {0, 0, 0, 0, 0, 0, 0, 1}}
      assert Parse.addr("1.2.3.4:99999999") == :error
      assert Parse.viewer_address("2001:db8::1:443") == {:ok, ip("2001:db8::1")}
      assert Parse.viewer_address("198.51.100.10:46532") == {:ok, ip("198.51.100.10")}
      assert Parse.viewer_address("garbage") == :error
    end

    test "X-Forwarded-Proto: first entry, only http/https, only from a trusted peer" do
      trust(["10.0.0.0/8"])
      assert Proxy.resolve(@lb, [{"x-forwarded-proto", "https, http"}]).scheme == "https"
      assert Proxy.resolve(@lb, [{"x-forwarded-proto", "gopher"}]).scheme == nil
      assert Proxy.resolve(@lb, [{"cloudfront-forwarded-proto", "https"}]).scheme == "https"
      assert Proxy.resolve({8, 8, 8, 8}, [{"x-forwarded-proto", "https"}]).scheme == nil
    end
  end

  describe "properties" do
    property "spoofed headers from untrusted peers never change the client IP, scheme or geo" do
      trust(["cloudflare", "fastly", "private", "198.51.100.0/24"], geo_headers: :auto)
      put_ingest(region_header: "x-country")

      names = [
        "x-forwarded-for",
        "forwarded",
        "x-forwarded-proto",
        "x-country",
        "cf-ipcountry",
        "cf-ipcity"
      ]

      names = names ++ Presets.dedicated_headers()

      check all(
              peer <- ipv4(),
              not Proxy.trusted?(peer),
              headers <- list_of(tuple({member_of(names), header_value()}), max_length: 6),
              max_runs: 300
            ) do
        r = Proxy.resolve(peer, headers)
        assert {r.client, r.trusted, r.header, r.scheme, r.geo} == {peer, false, nil, nil, nil}
        assert Region.resolve(peer, headers, Proxy.ntoa(peer)) == nil
      end
    end

    property "a dedicated header counts only from its own preset's ranges" do
      trust(["cloudflare", "fastly"])
      cf = Enum.map(Ranges.list("cloudflare"), &CIDR.compile([&1]))

      check all(spoof <- ipv4(), max_runs: 100) do
        text = Proxy.ntoa(spoof)
        # Fastly cannot set Cloudflare's header, and the other way round
        assert client(@fastly_peer, [{"cf-connecting-ip", text}]) == "151.101.1.1"
        assert client(@cf_peer, [{"fastly-client-ip", text}]) == "173.245.48.1"
        assert client(@cf_peer, [{"cf-connecting-ip", text}]) == text
        assert client(@fastly_peer, [{"fastly-client-ip", text}]) == text
      end

      assert Enum.any?(cf, &CIDR.member?(&1, @cf_peer))
    end

    property "XFF: the first untrusted hop from the right, else the leftmost" do
      trust(["10.0.0.0/8"])

      check all(
              hops <-
                list_of(one_of([ipv4(), constant({10, 1, 2, 3})]), min_length: 1, max_length: 8)
            ) do
        xff = Enum.map_join(hops, ", ", &Proxy.ntoa/1)
        rev = Enum.reverse(hops)
        want = Enum.find(rev, &(elem(&1, 0) != 10)) || List.first(hops)
        assert client(@lb, [{"x-forwarded-for", xff}]) == Proxy.ntoa(want)
      end
    end
  end

  defp ipv4, do: tuple({integer(1..223), integer(0..255), integer(0..255), integer(1..254)})

  defp header_value,
    do:
      one_of([
        map(ipv4(), &Proxy.ntoa/1),
        constant("for=1.2.3.4;proto=https"),
        constant("https"),
        constant("DE"),
        string(:printable, max_length: 20)
      ])

  describe "presets and header order" do
    test "auto order: the active presets' headers, then forwarded, then x-forwarded-for" do
      trust(["fastly", "cloudflare"])

      assert Proxy.snapshot().headers ==
               ~w(cf-connecting-ipv6 cf-connecting-ip true-client-ip fastly-client-ip forwarded x-forwarded-for)

      assert client(@cf_peer, [
               {"cf-connecting-ipv6", "2001:db8::9"},
               {"cf-connecting-ip", "1.1.1.1"}
             ]) ==
               "1.1.1.1"

      # CF-Connecting-IPv6 counts only when CF-Connecting-IP is a Pseudo IPv4 address (240.0.0.0/4)
      assert client(@cf_peer, [
               {"cf-connecting-ipv6", "2001:db8::9"},
               {"cf-connecting-ip", "240.1.2.3"}
             ]) ==
               "2001:db8::9"

      # a dedicated header wins over XFF; without it XFF is walked
      assert client(@cf_peer, [{"cf-connecting-ip", "1.1.1.1"}, {"x-forwarded-for", "2.2.2.2"}]) ==
               "1.1.1.1"

      assert client(@cf_peer, [{"x-forwarded-for", "2.2.2.2"}]) == "2.2.2.2"
    end

    test "cloudfront-viewer-address, vercel and akamai use their headers; listed CIDRs are their ranges" do
      trust(["cloudfront", "vercel", "198.51.100.0/24"])
      [first | _] = Ranges.list("cloudfront")
      {:ok, {4, prefix, len}} = CIDR.parse(first)
      <<a, b, c, d>> = <<prefix::size(len), 1::size(32 - len)>>
      cf_peer = {a, b, c, d}

      assert client(cf_peer, [{"cloudfront-viewer-address", "203.0.113.5:4433"}]) == "203.0.113.5"

      assert client({198, 51, 100, 4}, [{"x-vercel-forwarded-for", "203.0.113.6"}]) ==
               "203.0.113.6"

      assert client({198, 51, 100, 4}, [{"x-real-ip", "203.0.113.8"}]) == "203.0.113.8"
      # the cloudfront peer is not vercel's
      assert client(cf_peer, [{"x-real-ip", "203.0.113.8"}]) == Proxy.ntoa(cf_peer)

      trust(["akamai", "198.51.100.0/24"])
      assert client({198, 51, 100, 4}, [{"true-client-ip", "203.0.113.9"}]) == "203.0.113.9"
    end

    test "a header no active preset owns is the operator's choice (Cloudflare Tunnel on loopback)" do
      trust(["127.0.0.1"], client_ip_headers: ["cf-connecting-ip"], geo_headers: :cloudflare)

      r =
        Proxy.resolve({127, 0, 0, 1}, [
          {"cf-connecting-ip", "203.0.113.1"},
          {"cf-ipcountry", "fr"}
        ])

      assert {Proxy.ntoa(r.client), r.header, r.geo} ==
               {"203.0.113.1", "cf-connecting-ip", %{country_code: "FR"}}

      # with the cloudflare preset active its header and mapping are honoured only from Cloudflare's ranges
      trust(["127.0.0.1", "cloudflare"],
        client_ip_headers: ["cf-connecting-ip"],
        geo_headers: :cloudflare
      )

      r =
        Proxy.resolve({127, 0, 0, 1}, [
          {"cf-connecting-ip", "203.0.113.1"},
          {"cf-ipcountry", "fr"}
        ])

      assert {r.client, r.geo} == {{127, 0, 0, 1}, nil}
    end

    test "private preset, IPv4-mapped peers, the deprecated alias and the admin listener" do
      trust(["private"])
      assert client({192, 168, 1, 1}, [{"x-forwarded-for", "8.8.8.8"}]) == "8.8.8.8"

      assert client({0, 0, 0, 0, 0, 0xFFFF, 0xC0A8, 0x0101}, [{"x-forwarded-for", "8.8.8.8"}]) ==
               "8.8.8.8"

      assert client({8, 8, 4, 4}, [{"x-forwarded-for", "1.1.1.1"}]) == "8.8.4.4"

      trust([])
      put_ingest(trusted_proxies: ["10.0.0.0/8"])
      assert Ket.Ingest.client_ip(@lb, "9.9.9.9") == "9.9.9.9"
      assert Ket.Ingest.trusted_peer?(@lb)
    end
  end

  describe "geo headers (12 §3.4)" do
    setup do
      db = Path.expand("../fixtures/geoip/GeoIP2-City-Test.mmdb", __DIR__)
      :ok = :locus.start_loader(:proxy_test_city, db)
      {:ok, _} = :locus.await_loader(:proxy_test_city, 10_000)
      on_exit(fn -> :locus.stop_loader(:proxy_test_city) end)
    end

    test "preset mappings, percent-decoding, validation, custom and off" do
      trust(["cloudflare", "198.51.100.0/24", "vercel"])

      cf =
        Proxy.resolve(@cf_peer, [
          {"cf-ipcountry", "us"},
          {"cf-region-code", "CA"},
          {"cf-region", "California"},
          {"cf-ipcity", "San Francisco"},
          {"cf-iplatitude", "37.7"},
          {"cf-timezone", "America/Los_Angeles"}
        ]).geo

      assert cf == %{
               country_code: "US",
               region_code: "CA",
               region: "California",
               city: "San Francisco",
               latitude: "37.7",
               timezone: "America/Los_Angeles"
             }

      vercel =
        Proxy.resolve({198, 51, 100, 1}, [
          {"x-vercel-ip-country", "DE"},
          {"x-vercel-ip-city", "M%C3%BCnchen"}
        ]).geo

      assert vercel == %{country_code: "DE", city: "München"}

      # Tor and unknown countries, control characters and oversized values are dropped
      assert Proxy.resolve(@cf_peer, [{"cf-ipcountry", "T1"}]).geo == nil
      assert Proxy.resolve(@cf_peer, [{"cf-ipcountry", "XX"}, {"cf-ipcity", "a\nb"}]).geo == nil
      assert Proxy.resolve(@cf_peer, [{"cf-ipcity", String.duplicate("x", 200)}]).geo == nil

      put_boot(geo_headers: :off)
      assert Proxy.resolve(@cf_peer, [{"cf-ipcountry", "US"}]).geo == nil

      trust(["10.0.0.0/8"],
        geo_headers: :custom,
        geo_custom_headers: ["country_code=x-geo-c", "city=x-geo-city"]
      )

      assert Proxy.resolve(@lb, [{"x-geo-c", "it"}, {"x-geo-city", "Roma"}]).geo == %{
               country_code: "IT",
               city: "Roma"
             }

      put_boot(geo_source: :geoip)
      assert Proxy.resolve(@lb, [{"x-geo-c", "it"}]).geo == nil
    end

    # the address is in the fixture's London network (GB, England, London)
    defp located(geo, extra \\ %{}) do
      meta =
        Map.merge(
          %{
            env_id: Ket.ID.generate("env"),
            key_kind: :pk,
            key_id: "key_x",
            ip: "81.2.69.142",
            received_at: 1_795_168_805_250,
            geo: geo
          },
          extra
        )

      ev =
        {"e", 1_795_168_805_250, "anon-1", nil, nil, nil, 0, :crypto.strong_rand_bytes(16), "{}",
         nil, nil, [], [], false}

      {[{_, cols}], _} = Enrich.run([ev], EnvConfig.default(), meta, geo_db: :proxy_test_city)
      cols |> Map.take([:country_code, :region, :city]) |> Map.reject(fn {_, v} -> is_nil(v) end)
    end

    test "precedence: a header field wins; GeoIP fills the rest only for the same country" do
      assert located(%{country_code: "GB", city: "Westminster"}) ==
               %{country_code: "GB", region: "England", city: "Westminster"}

      assert located(%{country_code: "GB"}) == %{
               country_code: "GB",
               region: "England",
               city: "London"
             }

      # a VPN exit in another country: none of the database's region and city
      assert located(%{country_code: "FR", city: "Paris"}) == %{country_code: "FR", city: "Paris"}

      # lat/long and friends never reach events
      assert located(%{country_code: "FR", latitude: "48.8", timezone: "Europe/Paris"}) == %{
               country_code: "FR"
             }

      # a server key's request is not the end user's: its headers are ignored
      assert located(%{country_code: "FR"}, %{key_kind: :sk}) ==
               %{country_code: "GB", region: "England", city: "London"}

      assert located(nil) == %{country_code: "GB", region: "England", city: "London"}

      # KET_GEO_SOURCE=headers: the GeoIP file is never read
      put_boot(geo_source: :headers)
      assert located(%{country_code: "FR"}) == %{country_code: "FR"}
      assert located(nil) == %{}
    end

    test "the consent region comes from the geo fields first" do
      assert Region.resolve(%{country_code: "US", region_code: "CA"}, "1.2.3.4") == "US-CA"
      assert Region.resolve(%{country_code: "DE", region_code: "??"}, "1.2.3.4") == "DE"
      assert Region.resolve(%{city: "Berlin"}, "1.2.3.4") == nil
    end
  end

  describe "settings and hot reload" do
    test "the env var parsers" do
      assert {:ok, ["cloudflare", "10.0.0.0/8", "::1"]} =
               Config.parse_setting(:trusted_proxies, "Cloudflare, 10.0.0.0/8, ::1")

      assert {:error, "KET_TRUSTED_PROXIES: expected a comma list of IPs, CIDRs and presets" <> _} =
               Config.parse_setting(:trusted_proxies, "cloudflair")

      assert {:ok, ["auto"]} = Config.parse_setting(:client_ip_headers, "AUTO")

      assert {:ok, ["cf-connecting-ip", "x-forwarded-for"]} =
               Config.parse_setting(:client_ip_headers, "CF-Connecting-IP, x-forwarded-for")

      assert {:error, _} = Config.parse_setting(:client_ip_headers, "auto, forwarded")
      assert {:error, _} = Config.parse_setting(:client_ip_headers, "bad header")
      assert {:ok, :cloudfront} = Config.parse_setting(:geo_headers, "cloudfront")
      assert {:error, _} = Config.parse_setting(:geo_headers, "akamai")
      assert {:ok, :headers} = Config.parse_setting(:geo_source, "headers")
      assert {:ok, false} = Config.parse_setting(:proxy_ranges_auto_update, "false")

      assert {:ok, ["country_code=x-c", "city=x-city"]} =
               Config.parse_setting(:geo_custom_headers, "Country_Code=X-C, city=x-city")

      assert {:error, _} = Config.parse_setting(:geo_custom_headers, "planet=x-p")

      {:ok, c} = Config.from_env(%{})

      assert {c[:trusted_proxies], c[:client_ip_headers], c[:geo_headers], c[:geo_source],
              c[:proxy_ranges_auto_update]} == {[], ["auto"], :auto, :headers_then_geoip, true}
    end

    test "the presets Config validates are the presets Ket.Proxy knows" do
      for name <- Presets.names(),
          do: assert({:ok, [^name]} = Config.parse_setting(:trusted_proxies, name))
    end

    test "a stored change reaches the resolution at once, without a restart" do
      trust([])
      assert client(@lb, [{"x-forwarded-for", "9.9.9.9"}]) == "10.0.0.2"

      # what Instance.update multicasts to every node
      Instance.apply_values(trusted_proxies: ["private"])
      assert client(@lb, [{"x-forwarded-for", "9.9.9.9"}]) == "9.9.9.9"

      assert {:ok, %{trusted_proxies: [nil, "10.0.0.0/8"]}} =
               Proxy.update(%{trusted_proxies: ["10.0.0.0/8"]})

      assert client(@lb, [{"x-forwarded-for", "9.9.9.9"}]) == "9.9.9.9"
      assert Proxy.view().trusted_cidrs == ["10.0.0.0/8"]

      assert {:error, %Ket.Error{code: :invalid_input}} =
               Proxy.update(%{trusted_proxies: ["nope"]})
    end

    test "KET_INGEST_TRUSTED_PROXIES still works and warns at boot" do
      System.put_env("KET_INGEST_TRUSTED_PROXIES", "10.0.0.0/8")
      {:ok, c} = Config.from_env(%{"KET_INGEST_TRUSTED_PROXIES" => "10.0.0.0/8"})
      assert c[:ingest_trusted_proxies] == ["10.0.0.0/8"]

      log = capture_log(fn -> assert Proxy.load() == :ignore end)
      assert log =~ "KET_INGEST_TRUSTED_PROXIES is deprecated: use KET_TRUSTED_PROXIES"
      assert Proxy.view().deprecated_alias
    end
  end

  describe "ranges" do
    @cf ~s({"result":{"ipv4_cidrs":["1.0.0.0/24"],"ipv6_cidrs":["2001:db8::/32"],"etag":"x"},"success":true})
    @fastly ~s({"addresses":["2.0.0.0/24"],"ipv6_addresses":[]})
    @aws ~s({"prefixes":[{"ip_prefix":"3.0.0.0/24","service":"CLOUDFRONT_ORIGIN_FACING"},
             {"ip_prefix":"4.0.0.0/24","service":"EC2"}],
             "ipv6_prefixes":[{"ipv6_prefix":"2600:9000::/28","service":"CLOUDFRONT_ORIGIN_FACING"}]})

    test "the bundled snapshot has every provider" do
      b = Ranges.bundled()

      for p <- ["cloudflare", "fastly", "cloudfront"],
          do: assert(b.lists[p] != [] and Enum.all?(b.lists[p], &CIDR.valid?/1))
    end

    test "parse per provider; bad bodies are refused" do
      assert Ranges.parse("cloudflare", @cf) == {:ok, ["1.0.0.0/24", "2001:db8::/32"]}
      assert Ranges.parse("fastly", @fastly) == {:ok, ["2.0.0.0/24"]}
      assert Ranges.parse("cloudfront", @aws) == {:ok, ["3.0.0.0/24", "2600:9000::/28"]}
      assert Ranges.parse("cloudflare", "<html>") == {:error, :invalid_json}
      assert Ranges.parse("fastly", ~s({"addresses":["nope"]})) == {:error, :invalid_cidr}
      assert Ranges.parse("fastly", ~s({"addresses":[]})) == {:error, :no_ranges}
      assert Ranges.parse("fastly", ~s({"addresses":["0.0.0.0/0"]})) == {:error, :range_too_broad}

      assert Ranges.parse("fastly", ~s({"ipv6_addresses":["2000::/3"]})) ==
               {:error, :range_too_broad}
    end

    test "refresh: fetched lists apply and are stored; a failing provider keeps its last good list" do
      trust(["cloudflare", "fastly", "cloudfront"])
      bundled_fastly = Ranges.list("fastly")

      fake = fn
        "cloudflare", "https://api.cloudflare.com/client/v4/ips" -> {:ok, @cf}
        "fastly", _ -> {:error, {:http_status, 503}}
        "cloudfront", _ -> {:ok, @aws}
      end

      assert {:ok, d} = Ranges.refresh(fake)
      assert d.lists["cloudflare"] == ["1.0.0.0/24", "2001:db8::/32"]
      assert d.lists["fastly"] == bundled_fastly
      assert %{source: "fetched", count: 2, error: nil} = d.status["cloudflare"]
      assert %{source: "bundled", error: "HTTP 503"} = d.status["fastly"]

      # the new ranges are trusted at once; the old Cloudflare peer no longer is
      assert client({1, 0, 0, 9}, [{"cf-connecting-ip", "203.0.113.1"}]) == "203.0.113.1"
      assert client(@cf_peer, [{"cf-connecting-ip", "203.0.113.1"}]) == "173.245.48.1"

      # a node that boots later loads the stored lists
      Ranges.put(Ranges.bundled())
      assert Ranges.load() == :ignore
      assert Ranges.list("cloudfront") == ["3.0.0.0/24", "2600:9000::/28"]

      # every provider failing changes nothing
      assert {:error, %{"cloudflare" => "timeout"}} =
               Ranges.refresh(fn _, _ -> {:error, :timeout} end)

      assert Ranges.list("cloudfront") == ["3.0.0.0/24", "2600:9000::/28"]

      # auto-update off: bundled only, and the Op path refuses to fetch
      put_boot(proxy_ranges_auto_update: false)
      Ranges.put(Ranges.bundled())
      Ranges.load()
      assert Ranges.list("cloudfront") == Ranges.bundled().lists["cloudfront"]
      assert {:error, %Ket.Error{code: :unavailable}} = Proxy.fetch_ranges()
      assert RefreshRanges.perform(%Oban.Job{}) == :ok
    end
  end
end
