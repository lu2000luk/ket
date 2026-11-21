defmodule Ket.Ingest.GovernanceTest do
  # 02 §6.5 step 8, §13, §3.8: governance, built-in checks and id validation in `Ket.Ingest.Enrich` (pure, so async)
  use ExUnit.Case, async: true

  alias Ket.Ingest.{Enrich, EnvConfig}

  @received 1_795_168_805_250
  @env Ket.ID.generate("env")

  defp ev(name, props, opts \\ []) do
    {name, opts[:ts] || @received, "anon-1", nil, opts[:session], nil, 0,
     :crypto.strong_rand_bytes(16), Jason.encode!(props), opts[:set] && Jason.encode!(opts[:set]),
     opts[:set_once] && Jason.encode!(opts[:set_once]), [], [], false}
  end

  defp meta(opts \\ []),
    do:
      Map.merge(
        %{env_id: @env, key_kind: :pk, key_id: "key_x", ip: nil, received_at: @received},
        Map.new(opts)
      )

  defp cfg(opts), do: Map.merge(EnvConfig.default(), Map.new(opts))

  defp run(events, cfg, meta \\ meta()), do: Enrich.run(events, cfg, meta)
  defp props({ev, _cols}), do: Jason.decode!(elem(ev, 8))
  defp codes(ws), do: ws |> Enum.map(&elem(&1, 0)) |> Enum.sort()

  describe "events" do
    test "blocked events are dropped with blocked_event; the allowlist drops every other name" do
      c = cfg(blocked_events: MapSet.new(["spam"]))
      {rows, ws} = run([ev("spam", %{}), ev("ok", %{})], c)
      assert Enum.map(rows, &elem(elem(&1, 0), 0)) == ["ok"]
      assert [{:blocked_event, dropped}] = ws
      assert elem(dropped, 0) == "spam"

      # built-ins pass the allowlist (identity, exposures); blocked_events still drops them
      c = cfg(event_allowlist: MapSet.new(["checkout"]))

      {rows, ws} =
        run([ev("checkout", %{}), ev("other", %{}), ev("$identify", %{"$set" => %{}})], c)

      assert Enum.map(rows, &elem(elem(&1, 0), 0)) == ["checkout", "$identify"]
      assert codes(ws) == [:blocked_event]

      c =
        cfg(event_allowlist: MapSet.new(["checkout"]), blocked_events: MapSet.new(["$identify"]))

      assert {[], [{:blocked_event, _}]} = run([ev("$identify", %{})], c)
    end

    test "the PII policy reaches promoted columns; a governed URL derives nothing" do
      url = "https://a.b/reset?email=x%40y.z&utm_source=mail&gclid=g1"

      props = %{
        "$current_url" => url,
        "$referrer" => "https://r.example/q?email=x",
        "$screen_name" => "Reset",
        "utm_campaign" => "c1"
      }

      c =
        cfg(
          pii_key: "k",
          pii: %{"$current_url" => :drop, "$referrer" => :hash, "utm_campaign" => :hash}
        )

      {[{ev, cols}], _} = run([ev("$pageview", props)], c)
      refute Map.has_key?(cols, :url)
      refute Map.has_key?(cols, :host)
      refute Map.has_key?(cols, :pathname)
      refute Map.has_key?(cols, :utm_source)
      refute Map.has_key?(cols, :referring_domain)
      assert cols.referrer =~ ~r/\A[0-9a-f]{64}\z/
      assert cols.utm_campaign =~ ~r/\A[0-9a-f]{64}\z/
      assert cols.screen_name == "Reset"
      refute Map.has_key?(props({ev, cols}), "$gclid")
      refute inspect(cols) =~ "x%40y.z"

      # no policy: the columns are derived as before
      {[{_, cols}], _} = run([ev("$pageview", props)], cfg([]))
      assert %{url: ^url, host: "a.b", pathname: "/reset", utm_source: "mail"} = cols
    end

    test "strict_schema flags names that are neither verified nor built-in" do
      c = cfg(strict_schema: true, known_events: MapSet.new(["checkout"]))

      {[a, b, d], _} =
        run(
          [
            ev("checkout", %{}),
            ev("new_thing", %{"x" => 1}),
            ev("$screen", %{"$screen_name" => "Home"})
          ],
          c
        )

      assert props(a) == %{}
      assert props(b) == %{"x" => 1, "$unverified" => true}
      assert props(d) == %{}
      # off: nothing is flagged
      {[r], _} = run([ev("new_thing", %{})], cfg([]))
      assert props(r) == %{}
    end

    test "unknown $ names and built-ins without their required property warn; others do not" do
      {rows, ws} =
        run(
          [
            ev("$bogus", %{}),
            ev("$pageview", %{}),
            ev("$pageview", %{"$current_url" => "https://a.b/c"}),
            ev("$session_start", %{}),
            ev("plain", %{})
          ],
          cfg([])
        )

      assert length(rows) == 5
      assert codes(ws) == [:missing_builtin_property, :unknown_builtin, :unknown_builtin]
    end
  end

  describe "properties" do
    test "the property allowlist keeps listed and $ keys" do
      c = cfg(property_allowlist: MapSet.new(["plan"]))
      {[r], _} = run([ev("e", %{"plan" => "pro", "secret" => 1, "$custom" => true})], c)
      assert props(r) == %{"plan" => "pro", "$custom" => true}
    end

    test "PII keys are hashed or dropped in properties, set and set_once, once warned per event" do
      key = :crypto.strong_rand_bytes(32)
      c = cfg(pii: %{"email" => :hash, "ssn" => :drop, "age" => :hash}, pii_key: key)

      {[{e, _}], ws} =
        run(
          [
            ev("signup", %{"email" => "a@b.c", "ssn" => "123", "age" => 42, "plan" => "pro"},
              set: %{"email" => "a@b.c", "name" => "A"},
              set_once: %{"ssn" => "123"}
            )
          ],
          c
        )

      hash = fn v -> :crypto.mac(:hmac, :sha256, key, v) |> Base.encode16(case: :lower) end

      assert Jason.decode!(elem(e, 8)) == %{
               "email" => hash.("a@b.c"),
               "age" => hash.("42"),
               "plan" => "pro"
             }

      assert Jason.decode!(elem(e, 9)) == %{"email" => hash.("a@b.c"), "name" => "A"}
      assert Jason.decode!(elem(e, 10)) == %{}
      assert codes(ws) == [:pii_hashed]
      # the same value hashes the same way every time (joins still work), and per env key
      {[{e2, _}], _} = run([ev("x", %{"email" => "a@b.c"})], c)
      assert Jason.decode!(elem(e2, 8))["email"] == hash.("a@b.c")
      # no PII key present: untouched, no warning
      {[{e3, _}], ws} = run([ev("x", %{"plan" => "pro"}, set: %{"plan" => "pro"})], c)
      assert {Jason.decode!(elem(e3, 9)), ws} == {%{"plan" => "pro"}, []}
    end

    test "a dropped event's warning sample is redacted too" do
      c = cfg(blocked_events: MapSet.new(["spam"]), pii: %{"email" => :drop}, pii_key: "k")

      {[], [{:blocked_event, e}]} =
        run([ev("spam", %{"email" => "a@b.c", "$ip" => "1.2.3.4", "x" => 1})], c)

      assert Jason.decode!(elem(e, 8)) == %{"x" => 1}
    end

    test "EnvConfig.pii_key is per env and stable" do
      a = Ket.ID.generate("env")
      assert EnvConfig.pii_key(a) == EnvConfig.pii_key(a)
      refute EnvConfig.pii_key(a) == EnvConfig.pii_key(Ket.ID.generate("env"))
    end
  end

  describe "ids" do
    test "a device id that is not a short non-empty string is dropped with invalid_device_id" do
      {[{_, ok}, {_, bad}, {_, long}], ws} =
        run(
          [
            ev("e", %{"$device_id" => "abc"}),
            ev("e", %{"$device_id" => 12}),
            ev("e", %{"$device_id" => String.duplicate("x", 201)})
          ],
          cfg([])
        )

      assert <<_::128>> = ok.device_id
      refute Map.has_key?(bad, :device_id)
      refute Map.has_key?(long, :device_id)
      assert codes(ws) == [:invalid_device_id, :invalid_device_id]
    end

    test "a session id must be a UUIDv7 that started at most 25 h before the event and not after it" do
      v7 = fn ms -> <<ms::48, 7::4, 0::12, 2::2, 0::62>> end
      v4 = <<0::48, 4::4, 0::12, 2::2, 0::62>>
      t = @received

      {_, ws} =
        run(
          [
            ev("e", %{}, session: v7.(t - 60_000)),
            ev("e", %{}, session: v7.(t - 26 * 3_600_000)),
            ev("e", %{}, session: v7.(t + 2 * 3_600_000)),
            ev("e", %{}, session: v4)
          ],
          cfg([])
        )

      assert codes(ws) == [:invalid_session_id, :invalid_session_id, :invalid_session_id]
    end
  end

  describe "geo header" do
    test "a trusted proxy's country is the publishable key's country; never for server keys" do
      {[{_, cols}], _} = run([ev("e", %{})], cfg([]), meta(region: "DE-BE"))
      assert cols.country_code == "DE"
      {[{_, cols}], _} = run([ev("e", %{})], cfg([]), meta(region: "XX"))
      refute Map.has_key?(cols, :country_code)
      {[{_, cols}], _} = run([ev("e", %{})], cfg([]), meta(region: "DE", key_kind: :sk))
      refute Map.has_key?(cols, :country_code)
    end
  end
end
