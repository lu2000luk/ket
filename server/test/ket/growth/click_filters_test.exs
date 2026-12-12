defmodule Ket.Growth.ClickFiltersTest do
  # 05 §14.2: click filter validation and matching (UA substring and regex, CIDR v4/v6, allow over block, empty UA,
  # presets shared with ingest's bot list).
  use ExUnit.Case, async: true

  alias Ket.Error
  alias Ket.Growth.ClickFilters
  alias Ket.Ingest.Bots

  defp compiled(lists) do
    {:ok, f} = ClickFilters.normalize(lists)
    ClickFilters.compile(ClickFilters.get(%{"link_filters" => f}))
  end

  defp check(lists, ua, ip \\ "198.51.100.1"), do: ClickFilters.check(compiled(lists), ua, ip)

  test "nothing blocked compiles to :none and counts everything" do
    assert compiled(%{ua_allow: ["x"]}) == :none
    assert ClickFilters.check(:none, nil, nil) == {:count, nil}
  end

  test "UA substrings are case-insensitive; /regex/ entries are case-insensitive regexes" do
    lists = %{ua_block: ["curl/", "/^python-[a-z]+\\/\\d/"]}

    assert {:filtered, %{list: "block", type: "ua", value: "curl/", preset: nil}} =
             check(lists, "CURL/8.4.0")

    assert {:filtered, %{value: "/^python-[a-z]+\\/\\d/"}} = check(lists, "Python-Requests/2.31")
    assert check(lists, "Mozilla/5.0 (Macintosh)") == {:count, nil}
    assert check(lists, "my-python-requests/2") == {:count, nil}
  end

  test "IP entries: single addresses and CIDRs, v4 and v6, IPv4-mapped v6 visitors" do
    lists = %{ip_block: ["10.0.0.0/8", "2001:DB8::/32", "192.0.2.7"]}

    assert {:filtered, %{type: "ip", value: "10.0.0.0/8"}} = check(lists, "Mozilla", "10.200.3.4")
    assert {:filtered, %{value: "10.0.0.0/8"}} = check(lists, "Mozilla", "::ffff:10.1.1.1")
    assert {:filtered, %{value: "2001:db8::/32"}} = check(lists, "Mozilla", "2001:db8:ffff::1")
    assert {:filtered, %{value: "192.0.2.7"}} = check(lists, "Mozilla", "192.0.2.7")
    assert check(lists, "Mozilla", "192.0.2.8") == {:count, nil}
    assert check(lists, "Mozilla", "11.0.0.1") == {:count, nil}
    assert check(lists, "Mozilla", "2001:db9::1") == {:count, nil}
    assert check(lists, "Mozilla", nil) == {:count, nil}
    assert check(lists, "Mozilla", "garbage") == {:count, nil}
  end

  test "an allow entry wins over a block entry, across UA and IP" do
    lists = %{ua_block: ["bot"], ip_allow: ["203.0.113.0/24"], ua_allow: ["friendlybot"]}

    assert {:filtered, %{value: "bot"}} = check(lists, "evilbot/1")

    assert {:count, %{list: "allow", type: "ip", value: "203.0.113.0/24"}, %{value: "bot"}} =
             check(lists, "evilbot/1", "203.0.113.9")

    assert {:count, %{list: "allow", value: "friendlybot"}, _} = check(lists, "FriendlyBot/2")
  end

  test "presets: entries by reference, the empty UA, and the device-detector bot list" do
    assert {:filtered, %{type: "ua", value: "GPTBot", preset: "ai_crawlers"}} =
             check(
               %{presets_block: ["ai_crawlers"]},
               "Mozilla/5.0 AppleWebKit/537.36 (KHTML, like Gecko; compatible; GPTBot/1.2)"
             )

    nb = %{presets_block: ["non_browser"]}
    assert {:filtered, %{value: "", preset: "non_browser"}} = check(nb, nil)
    assert {:filtered, %{value: "", preset: "non_browser"}} = check(nb, "")
    assert {:filtered, %{value: "HeadlessChrome"}} = check(nb, "Mozilla/5.0 HeadlessChrome/120")

    assert {:filtered, %{preset: "social_previews"}} =
             check(%{presets_block: ["social_previews"]}, "facebookexternalhit/1.1")

    assert {:filtered, %{value: "", preset: "known_bots"}} =
             check(
               %{presets_block: ["known_bots"]},
               "Mozilla/5.0 (compatible; Googlebot/2.1; +http://www.google.com/bot.html)"
             )

    # a custom entry that is also in a preset reports the custom entry
    assert {:filtered, %{value: "curl/", preset: nil}} =
             check(%{presets_block: ["non_browser"], ua_block: ["curl/"]}, "curl/8")

    # presets on the allow side override a block
    assert {:count, %{preset: "search_engines"}, _} =
             check(%{ua_block: ["/./"], presets_allow: ["search_engines"]}, "Googlebot/2.1")

    browser =
      "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/124.0 Safari/537.36"

    for p <- Bots.presets() do
      assert check(%{presets_block: [p.id]}, browser) == {:count, nil}, p.id
    end
  end

  test "every preset is versioned, named and holds unique entries; headless names are shared with ingest" do
    presets = Bots.presets()
    assert length(presets) == length(Enum.uniq_by(presets, & &1.id))

    for p <- presets do
      assert is_integer(p.version) and p.version >= 1 and p.name != ""
      assert p.ua == Enum.uniq(p.ua)
      assert p.ua != [] or p.known_bots
    end

    nb = Enum.find(presets, &(&1.id == "non_browser"))
    assert "HeadlessChrome" in nb.ua and nb.empty_ua
    assert Bots.classify("Mozilla/5.0 HeadlessChrome/120", nil) == "automation"
  end

  test "normalize trims, dedupes, masks CIDRs and rejects bad input" do
    assert {:ok, %{"ua_block" => ["curl"], "ip_block" => ["10.0.0.0/8", "2001:db8::1"]}} =
             ClickFilters.normalize(%{
               "ua_block" => [" curl ", "curl"],
               "ip_block" => ["10.9.8.7/8", "2001:DB8::1"]
             })

    for bad <- [
          %{ua_block: ["/(unclosed/"]},
          %{ua_block: [""]},
          %{ua_block: [nil]},
          %{ua_block: [String.duplicate("a", 257)]},
          %{ua_block: Enum.map(1..201, &"bot#{&1}")},
          %{ip_block: ["10.0.0.0/33"]},
          %{ip_block: ["2001:db8::/129"]},
          %{ip_block: ["example.com"]},
          %{presets_block: ["nope"]},
          %{ua_block: "curl"},
          %{other: []},
          "x"
        ] do
      assert {:error, %Error{code: :invalid_input}} = ClickFilters.normalize(bad), inspect(bad)
    end
  end

  test "a catastrophic regex gives up instead of hanging on a long UA" do
    lists = %{ua_block: ["/(a+)+$/"]}
    assert check(lists, String.duplicate("a", 1000) <> "!") == {:count, nil}
  end
end
