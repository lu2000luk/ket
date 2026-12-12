defmodule Ket.Webhooks.SigningTest do
  # pure: Standard Webhooks signing (08 §3.3) against the spec's vector and Ket's own receiver-side verifier
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Ket.Webhooks
  alias Ket.Webhooks.{Endpoint, Verify}
  alias Mix.Tasks.Ket.Gen.Webhooks, as: GenWebhooks

  # the reference vector of the Standard Webhooks libraries
  @secret "whsec_MfKQ9r8GKYqrTwjUPD8ILPZIo2LaLaSw"
  @id "msg_p5jXN8AQM9LWM0D4loKWxJek"
  @ts 1_614_265_330
  @body ~s({"test": 2432232314})
  @expected "v1,g0hM9SsE+OTPJTGt/tmIKtSyZlE3uFJELVlNIOLJ1OE="

  defp receiver(secret, previous \\ nil, until \\ nil),
    do: %{
      scheme: :standard_webhooks,
      secret: secret,
      previous_secret: previous,
      previous_expires_at: until
    }

  defp headers(id, ts, sig),
    do: %{
      "webhook-id" => id,
      "webhook-timestamp" => Integer.to_string(ts),
      "webhook-signature" => sig
    }

  test "sign/4 matches the Standard Webhooks reference vector" do
    assert Webhooks.sign(@secret, @id, @ts, @body) == @expected

    assert {:ok, "id:" <> @id} =
             Verify.check(receiver(@secret), headers(@id, @ts, @expected), @body, @ts)
  end

  # one vector file with the docs site's webhook panel (plan 30 §8.7), so the panel and the server agree
  @vectors "../../fixtures/webhooks/standard_webhooks.json"
           |> Path.expand(__DIR__)
           |> File.read!()
           |> Jason.decode!()

  test "the shared vectors: signatures, the rotation header and every receiver verdict" do
    for v <- @vectors["sign"] do
      assert Webhooks.sign(v["secret"], v["id"], v["timestamp"], v["body"]) == v["signature"],
             v["name"]
    end

    %{"secrets" => [new, old], "id" => id, "timestamp" => ts, "body" => body, "header" => h} =
      @vectors["rotation"]

    e = %Endpoint{
      secret: new,
      previous_secret: old,
      previous_expires_at: DateTime.add(DateTime.utc_now(), 3600)
    }

    assert Webhooks.signatures(e, id, ts, body) == h

    for v <- @vectors["verify"] do
      got =
        case Verify.check(receiver(v["secret"]), v["headers"], v["body"], v["now"]) do
          {:ok, _} -> "ok"
          {:error, reason} -> Atom.to_string(reason)
        end

      assert got == v["result"], v["name"]
    end
  end

  test "a receiver rejects a changed body, id, timestamp or secret, and stale timestamps" do
    h = headers(@id, @ts, @expected)
    r = receiver(@secret)

    assert {:error, :bad_signature} = Verify.check(r, h, @body <> " ", @ts)
    assert {:error, :bad_signature} = Verify.check(r, %{h | "webhook-id" => "msg_x"}, @body, @ts)

    assert {:error, :bad_signature} =
             Verify.check(r, headers(@id, @ts + 1, @expected), @body, @ts + 1)

    assert {:error, :bad_signature} =
             Verify.check(receiver(Webhooks.generate_secret()), h, @body, @ts)

    assert {:error, :stale_timestamp} = Verify.check(r, h, @body, @ts + 301)
    assert {:error, :stale_timestamp} = Verify.check(r, h, @body, @ts - 301)
    assert {:ok, _} = Verify.check(r, h, @body, @ts + 300)

    assert {:error, :missing_signature} =
             Verify.check(r, Map.delete(h, "webhook-signature"), @body, @ts)
  end

  property "every signed request verifies; any other body or secret does not" do
    check all(
            key <- binary(min_length: 24, max_length: 64),
            other <- binary(min_length: 24, max_length: 64),
            body <- binary(),
            ts <- integer(1_600_000_000..2_000_000_000),
            suffix <- string(:alphanumeric, length: 26)
          ) do
      secret = "whsec_" <> Base.encode64(key)
      id = "wdl_" <> suffix
      h = headers(id, ts, Webhooks.sign(secret, id, ts, body))

      assert {:ok, _} = Verify.check(receiver(secret), h, body, ts)
      assert {:error, :bad_signature} = Verify.check(receiver(secret), h, body <> "x", ts)

      if other != key,
        do:
          assert(
            {:error, :bad_signature} =
              Verify.check(receiver("whsec_" <> Base.encode64(other)), h, body, ts)
          )
    end
  end

  test "after a rotation both secrets sign for 24 h, then only the new one" do
    old = Webhooks.generate_secret()
    new = Webhooks.generate_secret()
    now = DateTime.utc_now()

    e = %Endpoint{
      secret: new,
      previous_secret: old,
      previous_expires_at: DateTime.add(now, 86_400)
    }

    ts = DateTime.to_unix(now)

    sig = Webhooks.signatures(e, @id, ts, @body, now)
    assert [_, _] = String.split(sig, " ")
    assert sig == Webhooks.sign(new, @id, ts, @body) <> " " <> Webhooks.sign(old, @id, ts, @body)

    # a receiver still on the old secret and one already on the new both accept
    assert {:ok, _} = Verify.check(receiver(old), headers(@id, ts, sig), @body, ts)
    assert {:ok, _} = Verify.check(receiver(new), headers(@id, ts, sig), @body, ts)

    later = DateTime.add(now, 86_401)
    assert Webhooks.signatures(e, @id, ts, @body, later) == Webhooks.sign(new, @id, ts, @body)

    assert Webhooks.signatures(%Endpoint{secret: new}, @id, ts, @body) ==
             Webhooks.sign(new, @id, ts, @body)
  end

  test "the catalog: org events are for org-level endpoints only" do
    org = ~w(member.added member.removed member.role_changed project.created project.deleted
             environment.created environment.deleted sso.connection_changed)

    by_type = Map.new(Webhooks.event_type_catalog(), &{&1.type, &1})

    env_view =
      Map.new(Webhooks.event_type_catalog("env_01h455vb4pex5vsknk084sn02q"), &{&1.type, &1})

    for t <- org do
      assert %{scope: "org", subscribable: true, description: d, example: %{}} = by_type[t]
      assert d != ""
      assert %{subscribable: false} = env_view[t]
      assert t in Webhooks.event_types(nil)
      refute t in Webhooks.event_types("env_01h455vb4pex5vsknk084sn02q")
    end

    assert %{scope: "environment", subscribable: true} = env_view["computed.updated"]
    assert %{subscribable: false} = by_type["webhook.test"]
  end

  test "the committed docs/reference/webhook-events.md is current (mix ket.gen.webhooks)" do
    for {path, text} <- GenWebhooks.outputs(),
        do: assert(File.read!(path) == text, "stale #{path}: run mix ket.gen.webhooks")
  end
end
