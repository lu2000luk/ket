defmodule Ket.Ingest.EnrichTest do
  # the lookup stand-ins read application env: not async
  use ExUnit.Case, async: false
  use ExUnitProperties

  alias Ket.Ingest.{Enrich, EnvConfig, Rows}

  @received 1_795_168_805_250
  @env Ket.ID.generate("env")
  @promoted ~w($os $os_version $browser $browser_version $device_type $device_model $device_manufacturer
               $app_version $app_build $lib $lib_version $locale $timezone $current_url $host $pathname
               $referrer $screen_name $device_id $ip $user_agent $geoip_disable)

  setup do
    for k <- [:stub_geo, :stub_ua, :stub_bots], do: Application.delete_env(:ket, k)

    on_exit(fn ->
      for k <- [:stub_geo, :stub_ua, :stub_bots], do: Application.delete_env(:ket, k)
    end)
  end

  defp ev(props, name \\ "e") do
    {name, @received, "anon-1", nil, nil, nil, 0, :crypto.strong_rand_bytes(16),
     if(is_binary(props), do: props, else: Jason.encode!(props)), nil, nil, [], [], false}
  end

  defp meta(opts \\ []) do
    Map.merge(
      %{env_id: @env, key_kind: :pk, key_id: "key_x", ip: "203.0.113.9", received_at: @received},
      Map.new(opts)
    )
  end

  defp cfg(opts \\ []), do: Map.merge(EnvConfig.default(), Map.new(opts))

  defp one(props, opts \\ []) do
    {[{ev, cols}], ws} = Enrich.run([ev(props)], cfg(opts[:cfg] || []), meta(opts[:meta] || []))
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
      Application.put_env(:ket, :stub_geo, %{
        {203, 0, 113, 9} => %{country_code: "DE", region: "Berlin", city: "Berlin"},
        {198, 51, 100, 7} => %{country_code: "US", region: "California", city: "San Jose"}
      })

      {props, cols, _} = one(%{"$ip" => "198.51.100.7"})
      assert cols.country_code == "DE"
      refute Map.has_key?(props, "$ip")

      {props, cols, _} = one(%{"$ip" => "198.51.100.7"}, meta: [key_kind: :sk])
      assert {cols.country_code, cols.region, cols.city} == {"US", "California", "San Jose"}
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

      assert {_, %{ip: {0, 0, 0, 0, 0, 0xFFFF, 0xCB00, 0x7109}}, _} =
               one(%{}, cfg: [store_ip: :full])
    end

    test "$geoip_disable skips the lookup and is not stored" do
      Application.put_env(:ket, :stub_geo, %{{203, 0, 113, 9} => %{country_code: "DE"}})
      {props, cols, _} = one(%{"$geoip_disable" => true})
      refute Map.has_key?(cols, :country_code)
      assert props == %{}
    end
  end

  describe "UA and bots (02 §3.5)" do
    @ua "Mozilla/5.0 (Macintosh) Firefox/140.0"

    setup do
      Application.put_env(:ket, :stub_ua, %{
        @ua => %{
          browser: "Firefox",
          browser_version: "140.0",
          os: "macOS",
          os_version: "15",
          device_type: "Desktop"
        }
      })
    end

    test "the request UA of a publishable key is parsed when $os is absent" do
      {_, cols, ws} = one(%{}, meta: [user_agent: @ua])

      assert Map.take(cols, [:browser, :browser_version, :os, :os_version, :device_type]) == %{
               browser: "Firefox",
               browser_version: "140.0",
               os: "macOS",
               os_version: "15",
               device_type: "desktop"
             }

      assert ws == %{}
    end

    test "$os present: no UA parse; a server key's request UA is its SDK's; $user_agent is dropped" do
      {_, cols, _} = one(%{"$os" => "iOS"}, meta: [user_agent: @ua])
      assert {cols.os, cols[:browser]} == {"iOS", nil}

      {_, cols, _} = one(%{}, meta: [user_agent: @ua, key_kind: :sk])
      refute Map.has_key?(cols, :browser)

      {props, cols, _} = one(%{"$user_agent" => @ua}, meta: [key_kind: :sk])
      assert cols.browser == "Firefox"
      refute Map.has_key?(props, "$user_agent")
    end

    test "is_bot: 1 known bot UA, 2 automation flags, 3 datacenter IP, 0 otherwise" do
      Application.put_env(:ket, :stub_bots, %{
        "Googlebot/2.1" => "Googlebot",
        {203, 0, 113, 9} => "datacenter"
      })

      assert {_, %{is_bot: 1}, _} = one(%{"$user_agent" => "Googlebot/2.1"})
      assert {_, %{is_bot: 2}, _} = one(%{"$webdriver" => true}, meta: [ip: "192.0.2.1"])
      assert {_, %{is_bot: 3}, _} = one(%{})
      assert {_, %{is_bot: 0}, _} = one(%{}, meta: [ip: "192.0.2.1"])
      # a server key's socket peer is the customer backend: never a datacenter bot
      assert {_, %{is_bot: 0}, _} = one(%{}, meta: [key_kind: :sk])
    end

    test "bot_policy drop removes bots with a warning" do
      Application.put_env(:ket, :stub_bots, %{"Googlebot/2.1" => "Googlebot"})

      {rows, ws} =
        Enrich.run(
          [ev(%{"$user_agent" => "Googlebot/2.1"}), ev(%{})],
          cfg(bot_policy: :drop),
          meta()
        )

      assert length(rows) == 1
      assert ws == %{bot_dropped: 1}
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
           %{"$current_url" => "https://a.example/?gclid=g1&gclid=g2&fbclid=f&li_fat_id=l"},
           %{host: "a.example", pathname: "/"},
           %{"$gclid" => "g1", "$fbclid" => "f", "$li_fat_id" => "l"}},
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

      assert Map.take(cols, [:lib, :lib_version, :app_build, :locale, :screen_name]) == %{
               lib: "web",
               lib_version: "1.4.2",
               app_build: "42",
               locale: "en-US",
               screen_name: "Home"
             }

      assert props == %{"$app_namespace" => "dev.ket", "plan" => "pro"}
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
        Enrich.run(
          [
            ev(%{"$device_type" => "Mobile"}),
            ev(%{"$device_type" => "watch"}),
            ev(%{"$device_type" => "TV set!"})
          ],
          reg,
          meta()
        )

      assert {a.device_type, b.device_type, c.device_type} == {"mobile", "watch", "other"}
      assert ws == %{unknown_registry_value: 2}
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
        Enrich.run([ev(text)], cfg(retention_days: 30), meta(ts_offset_ms: 5_000_000_000))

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
        value(), max_length: 12)
    end

    defp text do
      one_of([map(props(), &IO.iodata_to_binary(:json.encode(&1))), binary(), constant(nil)])
    end

    property "never raises, is deterministic, strips what it reads, and the rows encode" do
      Application.put_env(:ket, :stub_ua, %{})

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
              ua <- one_of([constant(nil), string(:utf8)])
            ) do
        events = Enum.map(texts, &ev/1)
        m = meta(key_kind: kind, ip: ip, user_agent: ua)
        c = cfg(store_ip: store, device_types: MapSet.new(["desktop"]))

        {rows, _} = out = Enrich.run(events, c, m)
        assert Enrich.run(events, c, m) == out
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
