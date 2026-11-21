defmodule Ket.Ingest.GeoTest do
  # MaxMind's published test databases (test/fixtures/geoip, see NOTICE) under loader ids of their own
  use ExUnit.Case, async: true

  alias Ket.Ingest.{Geo, Region}

  @fixtures Path.expand("../../fixtures/geoip", __DIR__)
  @empty %{country_code: nil, region: nil, city: nil}

  setup_all do
    :ok = :locus.start_loader(:geo_test_city, Path.join(@fixtures, "GeoIP2-City-Test.mmdb"))
    :ok = :locus.start_loader(:geo_test_asn, Path.join(@fixtures, "GeoLite2-ASN-Test.mmdb"))
    {:ok, _} = :locus.await_loaders([:geo_test_city, :geo_test_asn], 10_000)

    on_exit(fn ->
      :locus.stop_loader(:geo_test_city)
      :locus.stop_loader(:geo_test_asn)
    end)
  end

  defp lookup(ip), do: Geo.lookup(ip, :geo_test_city)

  test "fixture addresses resolve to country, region and city" do
    assert lookup({81, 2, 69, 142}) == %{country_code: "GB", region: "England", city: "London"}
    assert lookup({2, 125, 160, 216}) == %{country_code: "GB", region: "England", city: "Boxford"}

    assert lookup({89, 160, 20, 112}) ==
             %{country_code: "SE", region: "Östergötland County", city: "Linköping"}

    assert lookup({216, 160, 83, 56}) == %{
             country_code: "US",
             region: "Washington",
             city: "Milton"
           }

    # a country-only network
    assert lookup({149, 101, 100, 1}) == %{country_code: "US", region: nil, city: nil}
  end

  test "an IPv4-mapped IPv6 address is looked up as IPv4" do
    assert lookup({0, 0, 0, 0, 0, 0xFFFF, 0x5102, 0x458E}).city == "London"
  end

  test "private, unknown and malformed addresses give nils" do
    private = [{10, 0, 0, 1}, {192, 168, 1, 1}, {127, 0, 0, 1}, {0xFD00, 0, 0, 0, 0, 0, 0, 1}]
    unknown = [{0x2001, 0x480, 0, 0, 0, 0, 0, 1}, {0, 0, 0, 0, 0, 0xFFFF, 0x0A00, 1}]
    malformed = [nil, "81.2.69.142", {1, 2, 3}, {999, 0, 0, 0}, {-1, 0, 0, 0}, :x]

    for ip <- private ++ unknown ++ malformed, do: assert(lookup(ip) == @empty, inspect(ip))
  end

  test "no database loaded gives nils" do
    # the edge role's loader points at the default path, which has no file in tests
    assert Geo.lookup({81, 2, 69, 142}) == @empty
    assert Geo.lookup({81, 2, 69, 142}, :geo_never_started) == @empty
    assert Geo.asn({89, 160, 20, 112}) == nil
  end

  test "consent_region: the consent region code of an IP string, from the City database" do
    region = &Geo.consent_region(&1, :geo_test_city)
    assert region.("81.2.69.142") == "GB-ENG"
    assert region.("216.160.83.56") == "US-WA"
    assert region.("::ffff:81.2.69.142") == "GB-ENG"
    # a country-only network
    assert region.("149.101.100.1") == "US"
    for ip <- ["10.0.0.1", "not an ip", "", nil, {81, 2, 69, 142}], do: assert(region.(ip) == nil)
    assert Geo.consent_region("81.2.69.142", :geo_never_started) == nil

    # Ket.Ingest.Region falls back to it: no header, no region_lookup, no default database in tests
    assert Region.resolve({10, 0, 0, 1}, [], "81.2.69.142") == nil
  end

  test "asn" do
    assert Geo.asn({89, 160, 20, 112}, :geo_test_asn) == 29_518
    assert Geo.asn({12, 81, 92, 1}, :geo_test_asn) == 7018
    assert Geo.asn({10, 0, 0, 1}, :geo_test_asn) == nil
    assert Geo.asn(nil, :geo_test_asn) == nil
  end
end
