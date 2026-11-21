defmodule Ket.Ingest.UATest do
  # writes the shared UA cache table (owned by the edge role's Ket.Ingest.UA), hence async: false
  use ExUnit.Case, async: false

  alias Ket.Ingest.UA

  @table :ket_ua_cache
  @chrome "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0.0.0 Safari/537.36"
  @empty %{browser: nil, browser_version: nil, os: nil, os_version: nil, device_type: nil}

  @fixtures [
    {@chrome,
     %{
       browser: "Chrome",
       browser_version: "120.0.0.0",
       os: "Windows",
       os_version: "10",
       device_type: "desktop"
     }},
    {"Mozilla/5.0 (iPhone; CPU iPhone OS 17_1 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.1 Mobile/15E148 Safari/604.1",
     %{
       browser: "Mobile Safari",
       browser_version: "17.1",
       os: "iOS",
       os_version: "17.1",
       device_type: "mobile"
     }},
    {"Mozilla/5.0 (iPad; CPU OS 16_6 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/16.6 Mobile/15E148 Safari/604.1",
     %{
       browser: "Mobile Safari",
       browser_version: "16.6",
       os: "iPadOS",
       os_version: "16.6",
       device_type: "tablet"
     }},
    {"Mozilla/5.0 (compatible; Googlebot/2.1; +http://www.google.com/bot.html)",
     %{@empty | device_type: "bot"}},
    # not a registry default: enrichment keeps it with an unknown_registry_value warning
    {"Mozilla/5.0 (SMART-TV; Linux; Tizen 6.0) AppleWebKit/537.36 (KHTML, like Gecko) SamsungBrowser/4.0 Chrome/76.0.3809.146 TV Safari/537.36",
     %{
       browser: "Samsung Browser",
       browser_version: "4.0",
       os: "Tizen",
       os_version: "6.0",
       device_type: "tv"
     }},
    {"curl/8.4.0", %{@empty | browser: "curl", browser_version: "8.4.0"}}
  ]

  test "fixtures" do
    for {ua, expected} <- @fixtures, do: assert(UA.parse(ua) == expected, ua)
  end

  test "empty and non-string input" do
    assert UA.parse("") == @empty
    assert UA.parse(nil) == @empty
  end

  test "hostile input: huge, regex-unfriendly and invalid UTF-8" do
    assert %{} = UA.parse(String.duplicate("Mozilla/5.0 (", 100_000) <> @chrome)
    assert %{} = UA.parse(String.duplicate("a", 1_000_000))
    assert %{} = UA.parse(String.duplicate("((((((((((", 10_000))

    for ua <- [
          <<@chrome::binary, 0xFF, 0xFE>>,
          <<"Mozilla/5.0 (Windows NT 10.0) Chrome/120.", 0xC3>>,
          String.duplicate("a", 511) <> "é"
        ] do
      result = UA.parse(ua)
      assert Enum.all?(Map.values(result), &(is_nil(&1) or String.valid?(&1))), inspect(ua)
    end
  end

  test "a cached entry is only used for the same full string and within its TTL" do
    key = :erlang.phash2(@chrome)
    now = System.monotonic_time(:millisecond)
    bogus = %{@empty | browser: "cached"}

    :ets.insert(@table, {key, @chrome, bogus, now})
    assert UA.parse(@chrome) == bogus

    # a colliding key with another string is a miss
    :ets.insert(@table, {key, "another ua", bogus, now})
    assert UA.parse(@chrome).browser == "Chrome"

    :ets.insert(@table, {key, @chrome, bogus, now - 3_600_001})
    assert UA.parse(@chrome).browser == "Chrome"
  end

  test "the cache never exceeds its bound" do
    :ets.insert(@table, for(i <- 1..UA.max_entries(), do: {{:filler, i}, "", @empty, 0}))
    assert :ets.info(@table, :size) >= UA.max_entries()

    UA.parse(@chrome <> " bound")
    assert :ets.info(@table, :size) == 1
  end
end
