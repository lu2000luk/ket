defmodule Ket.Ingest.EnrichPIITest do
  # 06 §5.4.1-§5.4.2 in Ket.Ingest.Enrich: the PII scan of properties / set / set_once and the privacy settings.
  # Pure apart from the GeoIP fixture loader (and best-effort finding samples, which need no DB here)
  use ExUnit.Case, async: true
  @moduletag :capture_log

  alias Ket.Compliance.PII.Policy
  alias Ket.Compliance.Privacy
  alias Ket.Ingest.{Enrich, EnvConfig}

  @received 1_795_168_805_250
  @env Ket.ID.generate("env")
  @geo :enrich_pii_test_city

  setup_all do
    db = Path.expand("../../fixtures/geoip/GeoIP2-City-Test.mmdb", __DIR__)
    :ok = :locus.start_loader(@geo, db)
    {:ok, _} = :locus.await_loader(@geo, 10_000)
    on_exit(fn -> :locus.stop_loader(@geo) end)
  end

  defp ev(props, set \\ nil, name \\ "e") do
    {name, @received, "anon-1", nil, nil, nil, 0, :crypto.strong_rand_bytes(16),
     Jason.encode!(props), set && Jason.encode!(set), nil, [], [], false}
  end

  defp meta,
    do: %{env_id: @env, key_kind: :pk, key_id: "k", ip: "81.2.69.142", received_at: @received}

  defp cfg(opts \\ []) do
    settings = Map.new(Keyword.get(opts, :settings, %{}))
    privacy = Privacy.from_settings(settings)

    Map.merge(EnvConfig.default(), %{
      pii_policy: Policy.compile(settings, @env, Keyword.get(opts, :kind, :production)),
      privacy: privacy,
      store_ip: Privacy.store_ip(privacy)
    })
  end

  defp run(events, cfg), do: Enrich.run(events, cfg, meta(), geo_db: @geo)

  test "string values are scrubbed before the URL columns read them; traits and technical keys stay" do
    props = %{
      "note" => "mail ada@example.com",
      "$current_url" => "https://shop.example/p?token=abc&utm_source=news",
      "$app_version" => "1.2.3.4",
      "n" => 7
    }

    set = %{"$email" => "ada@example.com", "phone_number" => "+44 20 7946 0958"}
    {[{ev, cols}], ws} = run([ev(props, set)], cfg())

    stored = Jason.decode!(elem(ev, 8))
    assert stored["note"] == "mail [redacted:email]"
    assert stored["n"] == 7
    assert cols.url == "https://shop.example/p?token=[redacted:sensitive_param]&utm_source=news"
    assert cols.utm_source == "news"
    assert cols.app_version == "1.2.3.4"

    assert Jason.decode!(elem(ev, 9)) == %{
             "$email" => "ada@example.com",
             "phone_number" => "[redacted:phone]"
           }

    assert for({c, _} <- ws, do: c) == [:pii_redacted]
  end

  test "an event without findings keeps its properties text byte for byte" do
    text = ~s({"plan":"pro","plan":"dup"})
    e = put_elem(ev(%{}), 8, text)
    {[{ev, _}], []} = run([e], cfg())
    assert elem(ev, 8) == text
  end

  test "flag_only adds $pii_detected; drop_event drops the event with pii_dropped" do
    flag =
      cfg(settings: %{"pii" => %{"actions" => %{"contact" => %{"event_props" => "flag_only"}}}})

    {[{ev, _}], []} = run([ev(%{"note" => "ada@example.com"})], flag)

    assert Jason.decode!(elem(ev, 8)) == %{
             "note" => "ada@example.com",
             "$pii_detected" => ["email"]
           }

    drop =
      cfg(settings: %{"pii" => %{"actions" => %{"secret" => %{"event_props" => "drop_event"}}}})

    {[], [{:pii_dropped, dropped}]} = run([ev(%{"card" => "4111 1111 1111 1111"})], drop)
    refute elem(dropped, 8) =~ "4111"
  end

  test "$flag and $variant skip the scan by default; skip_flag_props false scans them like any property" do
    props = %{"$flag" => "4111 1111 1111 1111", "$variant" => "4111111111111111", "note" => "x"}

    {[{ev, _}], []} = run([ev(props, nil, "$flag_exposure")], cfg())
    assert Jason.decode!(elem(ev, 8)) == props

    scan = cfg(settings: %{"pii" => %{"skip_flag_props" => false}})
    {[{ev, _}], ws} = run([ev(props, nil, "$flag_exposure")], scan)
    stored = Jason.decode!(elem(ev, 8))
    assert stored["$flag"] == "[redacted:credit_card]"
    assert stored["$variant"] == "[redacted:credit_card]"
    assert for({c, _} <- ws, do: c) == [:pii_redacted]
  end

  test "PII-tagged keys keep their tag's action and skip the scan" do
    c = %{cfg() | pii: %{"contact" => :drop}}
    {[{ev, _}], ws} = run([ev(%{"contact" => "ada@example.com", "x" => "1"})], c)
    assert Jason.decode!(elem(ev, 8)) == %{"x" => "1"}
    assert for({c, _} <- ws, do: c) == [:pii_hashed]
  end

  test "geo_precision cuts the GeoIP columns; ua_mode full keeps the raw user agent" do
    ua = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10.15; rv:140.0) Gecko/20100101 Firefox/140.0"
    e = ev(%{"$user_agent" => ua})

    {[{_, city}], _} = run([e], cfg())
    assert {city.country_code, city.region, city.city} == {"GB", "England", "London"}

    {[{ev, country}], _} =
      run(
        [e],
        cfg(settings: %{"privacy" => %{"geo_precision" => "country", "ua_mode" => "full"}})
      )

    assert country.country_code == "GB"
    refute Map.has_key?(country, :region) or Map.has_key?(country, :city)
    assert Jason.decode!(elem(ev, 8))["$user_agent"] == ua

    {[{ev, none}], _} = run([e], cfg(settings: %{"privacy" => %{"geo_precision" => "none"}}))
    refute Map.has_key?(none, :country_code)
    refute Map.has_key?(Jason.decode!(elem(ev, 8)), "$user_agent")
  end

  test "ip_mode truncate stores /24" do
    {[{_, cols}], _} = run([ev(%{})], cfg(settings: %{"store_ip" => "truncated"}))
    assert cols.ip == {0, 0, 0, 0, 0, 0xFFFF, 81 * 256 + 2, 69 * 256}
  end
end
