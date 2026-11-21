defmodule Ket.Ingest.BotsTest do
  use ExUnit.Case, async: true

  alias Ket.Ingest.Bots

  @chrome "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0.0.0 Safari/537.36"
  @headless "Mozilla/5.0 (X11; Linux x86_64) AppleWebKit/537.36 (KHTML, like Gecko) HeadlessChrome/120.0.0.0 Safari/537.36"

  test "UA bot list and headless browsers" do
    googlebot = "Mozilla/5.0 (compatible; Googlebot/2.1; +http://www.google.com/bot.html)"
    bingbot = "Mozilla/5.0 (compatible; bingbot/2.0; +http://www.bing.com/bingbot.htm)"

    assert Bots.classify(googlebot, nil) == "known_bot"
    assert Bots.classify(bingbot, {1, 2, 3, 4}) == "known_bot"
    assert Bots.classify(@headless, nil) == "automation"
  end

  test "humans and missing inputs" do
    assert Bots.classify(@chrome, {81, 2, 69, 142}) == nil
    assert Bots.classify(nil, nil) == nil
    assert Bots.classify("", nil) == nil
    # no ASN database is loaded in tests, so there is no datacenter signal
    assert Bots.classify(nil, {54, 0, 0, 1}) == nil
  end

  test "datacenter ASNs and is_bot codes" do
    assert Bots.datacenter_asn?(16_509)
    refute Bots.datacenter_asn?(7018)
    refute Bots.datacenter_asn?(nil)

    assert Enum.map([nil, "known_bot", "automation", "datacenter", "behavioral"], &Bots.code/1) ==
             [0, 1, 2, 3, 4]
  end
end
