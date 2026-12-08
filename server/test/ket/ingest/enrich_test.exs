defmodule Ket.Ingest.EnrichTest do
  # real lookups: UA strings through Ket.Ingest.UA, geo from MaxMind's test City database (test/fixtures/geoip)
  # under a loader id of our own, passed as `geo_db:`
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Ket.Ingest.{Enrich, EnvConfig, Rows}

  @received 1_795_168_805_250
  @env Ket.ID.generate("env")
  @geo :enrich_test_city
  @promoted ~w($os $os_version $browser $browser_version $device_type $device_model $device_manufacturer
               $app_version $app_build $lib $lib_version $locale $timezone $current_url $host $pathname
               $referrer $screen_name $device_id $ip $user_agent $geoip_disable)
  @firefox "Mozilla/5.0 (Macintosh; Intel Mac OS X 10.15; rv:140.0) Gecko/20100101 Firefox/140.0"
  @googlebot "Mozilla/5.0 (compatible; Googlebot/2.1; +http://www.google.com/bot.html)"
  @headless "Mozilla/5.0 (X11; Linux x86_64) AppleWebKit/537.36 (KHTML, like Gecko) HeadlessChrome/120.0.0.0 Safari/537.36"

  setup_all do
    db = Path.expand("../../fixtures/geoip/GeoIP2-City-Test.mmdb", __DIR__)
    :ok = :locus.start_loader(@geo, db)
    {:ok, _} = :locus.await_loader(@geo, 10_000)
    on_exit(fn -> :locus.stop_loader(@geo) end)
  end

  defp ev(props, name \\ "e") do
    {name, @received, "anon-1", nil, nil, nil, 0, :crypto.strong_rand_bytes(16),
     if(is_binary(props), do: props, else: Jason.encode!(props)), nil, nil, [], [], false}
  end

  # the client address is in the fixture's London network
  defp meta(opts \\ []) do
    Map.merge(
      %{env_id: @env, key_kind: :pk, key_id: "key_x", ip: "81.2.69.142", received_at: @received},
      Map.new(opts)
    )
  end

  defp cfg(opts), do: Map.merge(EnvConfig.default(), Map.new(opts))

  defp run(events, cfg, meta), do: Enrich.run(events, cfg, meta, geo_db: @geo)

  defp one(props, opts \\ []) do
    {[{ev, cols}], ws} = run([ev(props)], cfg(opts[:cfg] || []), meta(opts[:meta] || []))
    {Jason.decode!(elem(ev, 8)), cols, ws}
  end

  describe "offset/3 (clock skew, 02 §6.5 step 2)" do
    test "below the threshold untouched, at or above it the full offset, no sent_at none" do
      assert Enrich.offset(10_000, 9_500, 1000) == 0
      assert Enrich.offset(10_000, 11_000, 1000) == -1000
      assert Enrich.offset(100_000, 40_000, 1000) == 60_000
      assert Enrich.offset(10_000, nil, 1000) == 0
      assert Enrich.offset(10_000, 0, 1000) == 0
    end
  end

  describe "IP (02 §3.4)" do
    test "$ip overrides the client address only for a server key, and never stays in properties" do
      {props, cols, _} = one(%{"$ip" => "89.160.20.112"})
      assert {cols.country_code, cols.region, cols.city} == {"GB", "England", "London"}
      refute Map.has_key?(props, "$ip")

      {props, cols, _} = one(%{"$ip" => "89.160.20.112"}, meta: [key_kind: :sk])
      assert {cols.country_code, cols.city} == {"SE", "Linköping"}
      refute Map.has_key?(props, "$ip")

      # an unparsable override is no IP at all, not the backend's
      {_, cols, _} = one(%{"$ip" => "nope"}, meta: [key_kind: :sk])
      refute Map.has_key?(cols, :country_code)
    end

    test "store_ip: none stores nothing, full the address, truncated /24 and /48" do
      v4 = %{"$ip" => "198.51.100.7"}
      v6 = %{"$ip" => "2001:db8:1234:5678::1"}
      sk = [key_kind: :sk]

      assert {_, %{} = c, _} = one(v4, meta: sk)
      refute Map.has_key?(c, :ip)

      for {props, mode, ip} <- [
            {v4, :full, {0, 0, 0, 0, 0, 0xFFFF, 0xC633, 0x6407}},
            {v4, :truncated, {0, 0, 0, 0, 0, 0xFFFF, 0xC633, 0x6400}},
            {v6, :full, {0x2001, 0xDB8, 0x1234, 0x5678, 0, 0, 0, 1}},
            {v6, :truncated, {0x2001, 0xDB8, 0x1234, 0, 0, 0, 0, 0}},
            # an IPv4-mapped peer is truncated as IPv4
            {%{"$ip" => "::ffff:198.51.100.7"}, :truncated,
             {0, 0, 0, 0, 0, 0xFFFF, 0xC633, 0x6400}}
          ] do
        assert {_, %{ip: ^ip}, _} = one(props, meta: sk, cfg: [store_ip: mode])
      end

      assert {_, %{ip: {0, 0, 0, 0, 0, 0xFFFF, 0x5102, 0x458E}}, _} =
               one(%{}, cfg: [store_ip: :full])
    end

    test "$geoip_disable skips the lookup and is not stored" do
      {props, cols, _} = one(%{"$geoip_disable" => true})
      refute Map.has_key?(cols, :country_code)
      assert props == %{}
    end

    test "an explicit $geo_country / $geoip_country_code fills the country only when no trusted source gives one" do
      no_ip = [meta: [key_kind: :sk]]
      {props, cols, _} = one(%{"$geo_country" => "br", "$ip" => "nope"}, no_ip)
      assert {cols.country_code, cols[:region], cols[:city]} == {"BR", nil, nil}
      assert props == %{"$geo_country" => "br"}

      {_, cols, _} = one(%{"$geoip_country_code" => "de", "$ip" => "nope"}, no_ip)
      assert cols.country_code == "DE"

      {_, cols, _} = one(%{"$geo_country" => "DE", "$geoip_disable" => true})
      assert cols.country_code == "DE"

      # the IP database and a trusted proxy header win over the client's claim
      {_, cols, _} = one(%{"$geo_country" => "BR"})
      assert {cols.country_code, cols.city} == {"GB", "London"}

      {_, cols, _} = one(%{"$geo_country" => "BR"}, meta: [region: "FR"])
      assert cols.country_code == "FR"

      # not an ISO code: ignored
      for bad <- ["Brazil", "1A", "XX", 7] do
        {_, cols, _} = one(%{"$geo_country" => bad, "$ip" => "nope"}, no_ip)
        refute Map.has_key?(cols, :country_code), inspect(bad)
      end
    end
  end

  describe "UA and bots (02 §3.5)" do
    test "the request UA of a publishable key is parsed when $os is absent" do
      {_, cols, ws} = one(%{}, meta: [user_agent: @firefox])

      assert %{browser: "Firefox", browser_version: "140.0", os: "Mac", device_type: "desktop"} =
               cols

      assert ws == []
    end

    test "$os present: no UA parse; a server key's request UA is its SDK's; $user_agent is dropped" do
      {_, cols, _} = one(%{"$os" => "iOS"}, meta: [user_agent: @firefox])
      assert {cols.os, cols[:browser]} == {"iOS", nil}

      {_, cols, _} = one(%{}, meta: [user_agent: @firefox, key_kind: :sk])
      refute Map.has_key?(cols, :browser)

      {props, cols, _} = one(%{"$user_agent" => @firefox}, meta: [key_kind: :sk])
      assert cols.browser == "Firefox"
      refute Map.has_key?(props, "$user_agent")
    end

    test "an @ket/js-shaped event (the dev seed's) gets os, browser and device type from $user_agent" do
      iphone =
        "Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) " <>
          "Version/18.0 Mobile/15E148 Safari/604.1"

      ctx = %{
        "$lib" => "web",
        "$lib_version" => "1.0.0",
        "$user_agent" => iphone,
        "$locale" => "en-US"
      }

      {props, cols, _} = one(ctx, meta: [key_kind: :sk])

      assert %{
               os: "iOS",
               os_version: "18.0",
               browser: "Mobile Safari",
               browser_version: "18.0",
               device_type: "mobile",
               lib: "web",
               lib_version: "1.0.0",
               locale: "en-US"
             } = cols

      assert props == %{}
    end

    test "is_bot through Ket.Ingest.Bots: known bot, automation (UA or SDK flags), human" do
      assert {_, %{is_bot: 1}, _} = one(%{"$user_agent" => @googlebot})
      assert {_, %{is_bot: 1}, _} = one(%{"$user_agent" => @googlebot, "$webdriver" => true})
      assert {_, %{is_bot: 2}, _} = one(%{"$user_agent" => @headless})
      assert {_, %{is_bot: 2}, _} = one(%{"$webdriver" => true})
      assert {_, %{is_bot: 2}, _} = one(%{"$headless" => true})
      assert {_, %{is_bot: 0}, _} = one(%{"$user_agent" => @firefox})
    end

    test "bot_policy drop removes bots with a per-event warning whose event has no IP" do
      bot = ev(%{"$user_agent" => @googlebot, "$ip" => "198.51.100.7", "plan" => "x"})
      {rows, ws} = run([bot, ev(%{})], cfg(bot_policy: :drop), meta(key_kind: :sk))

      assert length(rows) == 1
      assert [{:bot_dropped, dropped}] = ws
      assert elem(dropped, 7) == elem(bot, 7)
      assert Jason.decode!(elem(dropped, 8)) == %{"plan" => "x"}
    end
  end

  describe "URL, UTM and referrer (02 §3.6)" do
    for {name, props, cols, extra} <- [
          {"host, path and UTM from the URL",
           %{
             "$current_url" =>
               "https://shop.example/p/a?utm_source=news&utm_medium=email&utm_campaign=bf&utm_content=c&utm_term=t"
           },
           %{
             host: "shop.example",
             pathname: "/p/a",
             utm_source: "news",
             utm_medium: "email",
             utm_campaign: "bf",
             utm_content: "c",
             utm_term: "t"
           }, %{}},
          {"explicit properties win over the URL",
           %{
             "$current_url" => "https://a.example/x?utm_source=url",
             "$host" => "b.example",
             "$pathname" => "/y",
             "utm_source" => "prop"
           }, %{host: "b.example", pathname: "/y", utm_source: "prop"},
           %{"utm_source" => "prop"}},
          {"click ids go to properties, the first occurrence wins",
           %{
             "$current_url" =>
               "https://a.example/?gclid=g1&gclid=g2&fbclid=f&li_fat_id=l&utm_id=123"
           }, %{host: "a.example", pathname: "/"},
           %{"$gclid" => "g1", "$fbclid" => "f", "$li_fat_id" => "l", "$utm_id" => "123"}},
          {"percent-encoded and plus-encoded params are decoded",
           %{"$current_url" => "https://a.example/?utm_campaign=black%20friday&utm_term=a+b"},
           %{utm_campaign: "black friday", utm_term: "a b"}, %{}},
          {"referrer gives the referring domain",
           %{"$referrer" => "https://www.google.com/search?q=ket"},
           %{referrer: "https://www.google.com/search?q=ket", referring_domain: "www.google.com"},
           %{}},
          {"a malformed URL or query is kept as text, no columns from it",
           %{"$current_url" => "not a url %zz?utm_source=%zz", "$referrer" => "::"},
           %{url: "not a url %zz?utm_source=%zz", referrer: "::"}, %{}},
          {"non-string URL is ignored", %{"$current_url" => 5}, %{url: "5"}, %{}}
        ] do
      test name do
        {props, cols, _} = one(unquote(Macro.escape(props)))

        assert Map.take(cols, Map.keys(unquote(Macro.escape(cols)))) ==
                 unquote(Macro.escape(cols))

        assert props == unquote(Macro.escape(extra))
      end
    end
  end

  describe "promotion and registries" do
    test "context keys become columns and leave properties; numbers are text" do
      {props, cols, _} =
        one(%{
          "$lib" => "web",
          "$lib_version" => "1.4.2",
          "$app_build" => 42,
          "$locale" => "en-US",
          "$screen_name" => "Home",
          "$app_namespace" => "dev.ket",
          "plan" => "pro"
        })

      assert Map.take(cols, [
               :lib,
               :lib_version,
               :app_build,
               :app_namespace,
               :locale,
               :screen_name
             ]) ==
               %{
                 lib: "web",
                 lib_version: "1.4.2",
                 app_build: "42",
                 app_namespace: "dev.ket",
                 locale: "en-US",
                 screen_name: "Home"
               }

      assert props == %{"plan" => "pro"}
    end

    test "device ids: dev_ and UUID forms as is, other strings hashed stably" do
      dev = Ket.ID.generate("dev")
      {:ok, bin} = Ket.ID.decode(dev, "dev")
      assert {_, %{device_id: ^bin}, _} = one(%{"$device_id" => dev})
      {_, %{device_id: a}, _} = one(%{"$device_id" => "android-123"})
      {_, %{device_id: b}, _} = one(%{"$device_id" => "android-123"})
      assert a == b and byte_size(a) == 16
    end

    test "unknown device types are kept with a warning, invalid ones become other" do
      reg = cfg(device_types: MapSet.new(~w(desktop mobile tablet bot server other)))

      {[{_, a}, {_, b}, {_, c}], ws} =
        run(
          [
            ev(%{"$device_type" => "Mobile"}),
            ev(%{"$device_type" => "watch"}),
            ev(%{"$device_type" => "TV set!"})
          ],
          reg,
          meta()
        )

      assert {a.device_type, b.device_type, c.device_type} == {"mobile", "watch", "other"}
      assert Enum.map(ws, &elem(&1, 0)) == [:unknown_registry_value, :unknown_registry_value]
    end

    test "client: the key binding, else the $client slug of the project" do
      key_client = :crypto.strong_rand_bytes(16)
      slug_client = :crypto.strong_rand_bytes(16)
      c = [clients: %{"ios-app" => slug_client}]

      assert {%{}, %{client_id: ^slug_client}, _} = one(%{"$client" => "ios-app"}, cfg: c)
      assert {%{"$client" => "other"}, cols, _} = one(%{"$client" => "other"}, cfg: c)
      refute Map.has_key?(cols, :client_id)

      assert {_, %{client_id: ^key_client}, _} =
               one(%{"$client" => "ios-app"}, cfg: c ++ [key_clients: %{"key_x" => key_client}])
    end

    test "retention, received_at and the skew offset are columns; properties untouched stay byte-identical" do
      text = ~s({"plan":"pro","plan":"dup"})

      {[{ev, cols}], _} =
        run([ev(text)], cfg(retention_days: 30), meta(ts_offset_ms: 5_000_000_000))

      assert elem(ev, 8) == text
      assert cols.retention_days == 30
      assert cols.ts_offset_ms == 2_147_483_647
      assert cols.received_at == DateTime.from_unix!(@received, :millisecond)
    end
  end

  describe "properties (02 §6.5: pure and property-tested)" do
    defp value do
      one_of([
        string(:utf8),
        integer(),
        float(),
        boolean(),
        constant(:null),
        list_of(integer(), max_length: 3),
        map(string(:alphanumeric), &"https://#{&1}.example/p?utm_source=#{&1}&gclid=#{&1}")
      ])
    end

    defp props do
      map_of(
        one_of([member_of(@promoted ++ ~w($client $webdriver utm_source)), string(:utf8)]),
        value(),
        max_length: 12
      )
    end

    defp text do
      one_of([map(props(), &IO.iodata_to_binary(:json.encode(&1))), binary(), constant(nil)])
    end

    property "never raises, is deterministic, strips what it reads, and the rows encode" do
      check all(
              texts <- list_of(text(), max_length: 5),
              kind <- member_of([:pk, :sk]),
              store <- member_of([:none, :full, :truncated]),
              ip <-
                one_of([
                  constant(nil),
                  constant("203.0.113.9"),
                  constant("2001:db8::1"),
                  string(:utf8)
                ]),
              ua <- one_of([constant(nil), constant(@firefox), string(:utf8, max_length: 40)])
            ) do
        events = Enum.map(texts, &ev/1)
        m = meta(key_kind: kind, ip: ip, user_agent: ua)
        c = cfg(store_ip: store, device_types: MapSet.new(["desktop"]))

        {rows, _} = out = run(events, c, m)
        assert run(events, c, m) == out
        assert length(rows) == length(events)

        for {{ev, cols}, orig} <- Enum.zip(rows, events) do
          assert put_elem(ev, 8, nil) == put_elem(orig, 8, nil)

          case elem(ev, 8) do
            text when text == elem(orig, 8) -> :ok
            text -> assert Map.take(:json.decode(text), @promoted) == %{}
          end

          if store == :none, do: refute(Map.has_key?(cols, :ip))
        end

        for t <- Rows.tables(), do: Rows.encode(t, @env, rows)
      end
    end
  end
end
