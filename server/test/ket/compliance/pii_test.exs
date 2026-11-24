defmodule Ket.Compliance.PIITest do
  # the scanner, policies and read masking are pure: no DB
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Ket.Compliance.{PII, Privacy}
  alias Ket.Compliance.PII.{Findings, Policy}
  alias Ket.Crashes.Ingest, as: CrashIngest
  alias Ket.Ops.Crashes.Get, as: CrashesGet

  @fixtures Path.expand("../../fixtures/pii/redaction.json", __DIR__)
  @contexts %{
    "event_props" => :event_props,
    "crash" => :crash,
    "breadcrumbs" => :breadcrumbs,
    "feedback" => :feedback,
    "ai_outbound" => :ai_outbound
  }
  @env Ket.ID.generate("env")

  describe "redaction fixtures (test/fixtures/pii/redaction.json)" do
    for c <- @fixtures |> File.read!() |> Jason.decode!() do
      @case c
      test "#{c["name"]} (#{c["context"]})" do
        c = @case
        {out, findings} = PII.scrub(c["input"], @contexts[c["context"]], Policy.default())
        assert out == c["output"]

        assert findings |> Enum.map(&to_string(&1.detector)) |> Enum.uniq() |> Enum.sort() ==
                 Enum.sort(c["detectors"])
      end
    end
  end

  describe "scrub/4" do
    test "findings carry class, action and the root-first path; values never" do
      {_, findings} =
        PII.scrub(
          %{"a" => [%{"b" => "ada@example.com"}], "password" => "x"},
          :crash,
          Policy.default()
        )

      assert Enum.sort_by(findings, & &1.detector) == [
               %{class: :contact, detector: :email, path: ["a", "0", "b"], action: :redact},
               %{class: :secret, detector: :sensitive_param, path: ["password"], action: :redact}
             ]
    end

    test "skip keys are not scanned at any depth" do
      v = %{"version" => "1.2.3.4", "x" => %{"version" => "1.2.3.4"}, "ip" => "1.2.3.4"}
      assert {out, [_]} = PII.scrub(v, :crash, Policy.default(), skip: ["version"])
      assert out == %{v | "ip" => "[redacted:ip_address]"}
    end

    test "secret names match in any case and separator style; codes, signatures and Bearer tokens are caught" do
      url = "https://app/reset?code=482913&q=1&X-Amz-Signature=abc&access-token=t&OTP=9"
      r = "[redacted:sensitive_param]"

      assert {"https://app/reset?code=" <> rest, fs} = PII.scrub(url, :crash, Policy.default())
      assert rest == "#{r}&q=1&X-Amz-Signature=#{r}&access-token=#{r}&OTP=#{r}"
      assert length(fs) == 1

      v = %{
        "accessToken" => "opaque",
        "client-secret" => "s",
        "Private_Key" => "k",
        "code" => "ENOENT",
        "note" => "Authorization: Bearer abc123def456ghi",
        "prose" => "bearer authentication is used"
      }

      assert {out, _} = PII.scrub(v, :crash, Policy.default())

      assert out == %{
               v
               | "accessToken" => r,
                 "client-secret" => r,
                 "Private_Key" => r,
                 "note" => "Authorization: Bearer [redacted:auth_header]"
             }
    end

    test "crash structural skips stop at free-form app data; top-level skips apply at the top only" do
      opts = CrashIngest.scan_opts()
      mail = "ada@example.com"

      v = %{
        "release" => "1.2.3.4",
        "user" => %{"app_user_id" => mail},
        "extra" => %{"user" => %{"email" => mail}, "version" => "1.2.3.4"},
        "tags" => %{"name" => mail},
        "contexts" => %{"app" => %{"version" => "2.4.1.0"}, "user" => %{"e" => mail}}
      }

      assert {out, _} = PII.scrub(v, :crash, Policy.default(), opts)
      e = "[redacted:email]"

      assert out == %{
               v
               | "extra" => %{"user" => %{"email" => e}, "version" => "[redacted:ip_address]"},
                 "tags" => %{"name" => e},
                 "contexts" => %{"app" => %{"version" => "2.4.1.0"}, "user" => %{"e" => e}}
             }

      assert {[%{"data" => %{"id" => ^e}, "type" => "1.2.3.4"}], _} =
               PII.scrub(
                 [%{"data" => %{"id" => mail}, "type" => "1.2.3.4"}],
                 :breadcrumbs,
                 Policy.default(),
                 opts
               )

      # event props: `$`-fields are skipped at the top level only
      p = %{"$locale" => "1.2.3.4", "x" => %{"$locale" => "1.2.3.4"}}

      assert {%{"$locale" => "1.2.3.4", "x" => %{"$locale" => "[redacted:ip_address]"}}, _} =
               PII.scrub(p, :event_props, Policy.default(), top_skip: ["$locale"])
    end

    test "hash is a stable per-env pseudonym; drop_property removes the entry; drop_event is reported" do
      p = policy(%{"contact" => %{"event_props" => "hash", "crash" => "drop_property"}})
      {%{"n" => a}, _} = PII.scrub(%{"n" => "mail ada@example.com"}, :event_props, p)
      {%{"n" => b}, _} = PII.scrub(%{"n" => "mail ada@example.com"}, :event_props, p)
      assert a == b and a =~ ~r/\Amail h:[A-Z2-7]{16}\z/

      other =
        Policy.compile(
          %{"pii" => %{"actions" => %{"contact" => %{"event_props" => "hash"}}}},
          Ket.ID.generate("env"),
          :production
        )

      assert elem(PII.scrub("ada@example.com", :event_props, other), 0) !=
               String.replace(a, "mail ", "")

      assert {%{"keep" => 1, "l" => ["x"]}, [_, _]} =
               PII.scrub(
                 %{"keep" => 1, "drop" => "ada@example.com", "l" => ["x", "+44 20 7946 0958"]},
                 :crash,
                 p
               )

      d = policy(%{"secret" => %{"crash" => "drop_event"}})
      {out, findings} = PII.scrub("card 4111111111111111", :crash, d)
      assert out == "card [redacted:credit_card]" and PII.drop_event?(findings)
    end

    test "a UUID is not a card number, even when its digit groups pass Luhn" do
      for id <- ["19d62068-2318-4859-8947-39a283201571", "12345678-1234-1234-1234-123456789012"],
          do: assert({^id, []} = PII.scrub(id, :crash, Policy.default()))

      assert {"[redacted:credit_card]", [_]} =
               PII.scrub("4111-1111-1111-1111", :crash, Policy.default())
    end

    test "flag_only keeps the value and names the detector" do
      {out, findings} = PII.scrub("ada@example.com or 203.0.113.9", :feedback, Policy.default())
      assert out == "ada@example.com or 203.0.113.9"
      assert PII.flagged(findings) == ["email"]
    end

    test "custom detectors run with their class; a pathological pattern fails closed" do
      p =
        Policy.compile(
          %{
            "pii" => %{
              "custom" => [
                %{"name" => "order_ref", "class" => "contact", "pattern" => "ORD-\\d{6}"}
              ]
            }
          },
          @env,
          :staging
        )

      assert {"see [redacted:order_ref]", [%{detector: "order_ref", class: :contact}]} =
               PII.scrub("see ORD-123456", :crash, p)

      evil =
        Policy.compile(
          %{
            "pii" => %{
              "custom" => [%{"name" => "evil", "class" => "secret", "pattern" => "(a+)+$"}]
            }
          },
          @env,
          :staging
        )

      assert {"[redacted:evil]", [_]} =
               PII.scrub(String.duplicate("a", 5000) <> "!", :crash, evil)
    end

    test "disabled detectors do not run; production keeps secret detectors and strong secret actions" do
      rules = %{
        "disabled" => ["email", "credit_card"],
        "actions" => %{"secret" => %{"crash" => "keep"}}
      }

      staging = Policy.compile(%{"pii" => rules}, @env, :staging)
      prod = Policy.compile(%{"pii" => rules}, @env, :production)

      assert {"ada@example.com 4111111111111111", []} =
               PII.scrub("ada@example.com 4111111111111111", :crash, staging)

      assert {"ada@example.com [redacted:credit_card]", [%{action: :redact}]} =
               PII.scrub("ada@example.com 4111111111111111", :crash, prod)

      assert {:error, errors} = Policy.validate(rules, :production)
      assert Enum.map(errors, & &1.path) == ["/actions/secret/crash", "/disabled/1"]
      assert :ok = Policy.validate(rules, :staging)

      assert {:error, [%{path: "/custom/0/pattern"}, %{path: "/custom/1/name"}]} =
               Policy.validate(
                 %{
                   "custom" => [
                     %{"name" => "a", "class" => "secret", "pattern" => "("},
                     %{"name" => "email", "class" => "secret", "pattern" => "x"}
                   ]
                 },
                 :staging
               )
    end

    property "never raises and is deterministic on any JSON-like term" do
      check all(v <- json(), context <- member_of(Map.values(@contexts))) do
        assert PII.scrub(v, context, Policy.default()) == PII.scrub(v, context, Policy.default())
        assert PII.mask(v) == PII.mask(v)
      end
    end
  end

  describe "mask/2 (OD-26)" do
    test "contact values keep a hint, IPs become [ip], other findings [masked:...]; shapes stay" do
      assert PII.mask("mail john.doe@example.com") == "mail j***@e***.com"
      assert PII.mask("call +44 20 7946 0123") == "call +44 *** *** 123"
      assert PII.mask("call (555) 123-4567") == "call *** *** 567"
      assert PII.mask("from 203.0.113.9") == "from [ip]"
      assert PII.mask("card 4111111111111111") == "card [masked:credit_card]"
      assert PII.mask("[redacted:email]") == "[redacted:email]"

      assert PII.mask(%{"a" => ["ada@example.com", 1, nil], "b" => true}) ==
               %{"a" => ["a***@e***.com", 1, nil], "b" => true}
    end

    test "reads are masked even when ingest disabled the detector; crash structure is not rewritten" do
      p = %{Policy.default() | detectors: []}
      assert PII.mask("mail ada@example.com", p) == "mail a***@e***.com"

      v = %{"contexts" => %{"app" => %{"version" => "2.4.1.0"}}, "m" => "1.2.3.4"}

      assert PII.mask(v, p, CrashIngest.scan_opts()) ==
               %{"contexts" => %{"app" => %{"version" => "2.4.1.0"}}, "m" => "[ip]"}
    end

    test "finding paths never store a key that holds PII, and long keys are cut" do
      assert Findings.segment("ada@example.com") == "[redacted]"
      assert Findings.segment("a/b~c") == "a~1b~0c"
      assert Findings.segment(String.duplicate("k", 100)) == String.duplicate("k", 64) <> "..."
    end

    test "the crash Ops mask message and payload" do
      o = %{
        message: "x ada@example.com",
        payload: %{"pii_detected" => ["email"], "m" => "203.0.113.9"},
        id: "i"
      }

      assert CrashesGet.mask(o, Policy.default()) == %{
               o
               | message: "x a***@e***.com",
                 payload: %{"pii_detected" => ["email"], "m" => "[ip]"}
             }
    end
  end

  describe "Privacy" do
    test "defaults, the store_ip mapping and geo precision" do
      assert Privacy.view(nil) == %{
               "ip_mode" => "drop",
               "geo_precision" => "city",
               "ua_mode" => "parsed"
             }

      s = Privacy.put(%{"other" => 1}, %{"ip_mode" => "truncate", "geo_precision" => "country"})

      assert s == %{
               "other" => 1,
               "store_ip" => "truncated",
               "privacy" => %{"geo_precision" => "country"}
             }

      assert %{ip_mode: :truncate, geo_precision: :country, ua_mode: :parsed} =
               p = Privacy.from_settings(s)

      assert Privacy.store_ip(p) == :truncated
      cols = %{country_code: "GB", region: "England", city: "London"}
      assert Privacy.geo(cols, p) == %{country_code: "GB"}
      assert Privacy.geo(cols, :region) == %{country_code: "GB", region: "England"}
      assert Privacy.geo(cols, :none) == %{}
      # the older ingest.update_settings key reads the same
      assert Privacy.view(%{"store_ip" => "full"})["ip_mode"] == "full"
    end
  end

  defp policy(actions), do: Policy.compile(%{"pii" => %{"actions" => actions}}, @env, :production)

  defp json do
    leaf =
      one_of([
        string(:printable, max_length: 40),
        member_of([
          "ada@example.com",
          "4111 1111 1111 1111",
          "203.0.113.9",
          "2001:db8::1",
          "+44 20 7946 0958",
          "?token=x",
          "eyJhbGciOiJIUzI1NiJ9.e30.x"
        ]),
        integer(),
        boolean(),
        constant(nil)
      ])

    tree(leaf, fn child ->
      one_of([
        list_of(child, max_length: 4),
        map_of(string(:alphanumeric, max_length: 8), child, max_length: 4)
      ])
    end)
  end
end
