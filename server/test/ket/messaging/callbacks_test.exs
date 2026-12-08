defmodule Ket.Messaging.CallbacksTest do
  # Signed provider callbacks (roadmap #116, 05 §11.4): each provider's signature check with the connection's own
  # secret, event mapping to delivery statuses, suppressions from hard bounces and complaints, and the HTTP route.
  use Ket.RepoCase, async: false

  import Plug.Conn
  import Plug.Test

  alias Ket.Messaging.{Callbacks, Connections, Delivery, Suppressions}
  alias Ket.Test.ConnectorsFixture

  @cert_url "https://sns.eu-west-1.amazonaws.com/SimpleNotificationService-test.pem"

  setup do
    c = ConnectorsFixture.tenancy()
    Map.put(c, :target, %{org_id: c.org, env_id: c.env})
  end

  defp conn!(c, provider, config, secrets) do
    {:ok, conn} =
      Connections.connect(c.target, %{
        provider: provider,
        name: provider,
        config: config,
        secrets: secrets
      })

    conn
  end

  defp delivery!(c, conn, pid) do
    id = Ket.ID.generate("dlv")

    Repo.insert!(%Delivery{
      id: id,
      env_id: c.env,
      user_id: Ket.ID.derive_user(c.env, :app_user, "u1"),
      channel: "email",
      connection_id: conn.id,
      provider: conn.provider,
      category: "marketing",
      source: "journey",
      status: "sent",
      idempotency_key: id,
      provider_message_id: pid,
      address_hash: Ket.Messaging.address_hash("u@example.com"),
      history: []
    })
  end

  defp status(d), do: Repo.get!(Delivery, d.id) |> Map.take([:status, :reason])

  defp suppressed(c),
    do: Suppressions.lookup(c.env, "email", Ket.Messaging.address_hash("u@example.com"))

  test "postmark: basic auth; delivery, hard bounce → suppression", c do
    conn =
      conn!(c, "postmark", %{"from" => "a@example.com"}, %{
        "api_key" => "k",
        "webhook_user" => "ket",
        "webhook_password" => "pw"
      })

    d = delivery!(c, conn, "pm-1")
    auth = %{"authorization" => "Basic " <> Base.encode64("ket:pw")}

    body =
      Jason.encode!(%{
        "RecordType" => "Delivery",
        "MessageID" => "pm-1",
        "Recipient" => "u@example.com"
      })

    assert {:ok, %{events: 1, applied: 1}} =
             Callbacks.handle("postmark", conn.id, %{headers: auth, body: body})

    assert status(d) == %{status: "delivered", reason: nil}

    # a repeat of the current status is not applied twice
    assert {:ok, %{applied: 0}} =
             Callbacks.handle("postmark", conn.id, %{headers: auth, body: body})

    bounce =
      Jason.encode!(%{
        "RecordType" => "Bounce",
        "Type" => "HardBounce",
        "MessageID" => "pm-1",
        "Email" => "u@example.com"
      })

    assert {:ok, %{applied: 1}} =
             Callbacks.handle("postmark", conn.id, %{headers: auth, body: bounce})

    assert status(d) == %{status: "bounced", reason: "hard"}
    assert %{reason: "hard_bounce"} = suppressed(c)

    bad = %{"authorization" => "Basic " <> Base.encode64("ket:nope")}

    assert {:error, %{code: :unauthenticated}} =
             Callbacks.handle("postmark", conn.id, %{headers: bad, body: body})

    assert {:error, %{code: :not_found}} =
             Callbacks.handle("resend", conn.id, %{headers: auth, body: body})
  end

  test "ses without a topic_arn refuses callbacks", c do
    conn =
      conn!(c, "ses", %{"from" => "a@example.com", "region" => "eu-west-1"}, %{
        "access_key" => "AKID",
        "secret" => "s"
      })

    assert {:error, %{code: :unauthenticated}} =
             Callbacks.handle("ses", conn.id, %{headers: %{}, body: "{}"})
  end

  test "postmark without webhook credentials refuses callbacks", c do
    conn = conn!(c, "postmark", %{"from" => "a@example.com"}, %{"api_key" => "k"})

    assert {:error, %{code: :unauthenticated}} =
             Callbacks.handle("postmark", conn.id, %{headers: %{}, body: "{}"})
  end

  test "resend: Svix signature; complaint → suppression", c do
    key = :crypto.strong_rand_bytes(24)

    conn =
      conn!(c, "resend", %{"from" => "a@example.com"}, %{
        "api_key" => "k",
        "webhook_secret" => "whsec_" <> Base.encode64(key)
      })

    d = delivery!(c, conn, "re-1")

    body =
      Jason.encode!(%{
        "type" => "email.complained",
        "data" => %{"email_id" => "re-1", "to" => ["u@example.com"]}
      })

    ts = Integer.to_string(System.os_time(:second))
    sig = Base.encode64(:crypto.mac(:hmac, :sha256, key, "msg_1.#{ts}.#{body}"))
    h = %{"svix-id" => "msg_1", "svix-timestamp" => ts, "svix-signature" => "v1,#{sig}"}

    assert {:ok, %{applied: 1}} = Callbacks.handle("resend", conn.id, %{headers: h, body: body})
    assert status(d).status == "complained"
    assert %{reason: "complaint"} = suppressed(c)

    assert {:error, %{code: :unauthenticated}} =
             Callbacks.handle("resend", conn.id, %{
               headers: %{h | "svix-signature" => "v1,AAAA"},
               body: body
             })
  end

  test "sendgrid: ECDSA signature over timestamp + body; batched events", c do
    key = :public_key.generate_key({:namedCurve, :secp256r1})

    spki =
      :public_key.pem_entry_encode(
        :SubjectPublicKeyInfo,
        {{:ECPoint, elem(key, 4)}, elem(key, 3)}
      )

    pem = :public_key.pem_encode([spki])

    b64 =
      pem
      |> String.split("\n")
      |> Enum.reject(&(&1 == "" or String.starts_with?(&1, "-----")))
      |> Enum.join()

    conn =
      conn!(c, "sendgrid", %{"from" => "a@example.com"}, %{
        "api_key" => "k",
        "webhook_public_key" => b64
      })

    d = delivery!(c, conn, "sg-1")

    body =
      Jason.encode!([
        %{
          "event" => "delivered",
          "sg_message_id" => "sg-1.filter0001.1-0",
          "email" => "u@example.com"
        },
        %{"event" => "open", "sg_message_id" => "sg-1.filter0001.1-0", "email" => "u@example.com"}
      ])

    ts = Integer.to_string(System.os_time(:second))
    sig = Base.encode64(:public_key.sign(ts <> body, :sha256, key))

    h = %{
      "x-twilio-email-event-webhook-signature" => sig,
      "x-twilio-email-event-webhook-timestamp" => ts
    }

    assert {:ok, %{events: 2, applied: 2}} =
             Callbacks.handle("sendgrid", conn.id, %{headers: h, body: body})

    assert status(d).status == "opened"
    assert Enum.map(Repo.get!(Delivery, d.id).history, & &1["status"]) == ["delivered", "opened"]

    assert {:error, %{code: :unauthenticated}} =
             Callbacks.handle("sendgrid", conn.id, %{headers: h, body: body <> " "})
  end

  test "mailgun: HMAC of timestamp + token, freshness; message-id without brackets", c do
    conn =
      conn!(c, "mailgun", %{"from" => "a@example.com", "domain" => "mg.example.com"}, %{
        "api_key" => "k",
        "webhook_signing_key" => "mgkey"
      })

    d = delivery!(c, conn, "mg-1@mg.example.com")

    payload = fn ts ->
      sig = :crypto.mac(:hmac, :sha256, "mgkey", "#{ts}tok") |> Base.encode16(case: :lower)

      Jason.encode!(%{
        "signature" => %{"timestamp" => "#{ts}", "token" => "tok", "signature" => sig},
        "event-data" => %{
          "event" => "failed",
          "severity" => "temporary",
          "recipient" => "u@example.com",
          "message" => %{"headers" => %{"message-id" => "mg-1@mg.example.com"}}
        }
      })
    end

    assert {:ok, %{applied: 1}} =
             Callbacks.handle("mailgun", conn.id, %{
               headers: %{},
               body: payload.(System.os_time(:second))
             })

    assert status(d) == %{status: "bounced", reason: "soft"}
    assert suppressed(c) == nil

    assert {:error, %{code: :unauthenticated}} =
             Callbacks.handle("mailgun", conn.id, %{
               headers: %{},
               body: payload.(System.os_time(:second) - 3600)
             })
  end

  describe "ses (SNS)" do
    setup c do
      %{cert: der, key: key} =
        :public_key.pkix_test_root_cert(~c"SNS test", key: {:rsa, 2048, 65_537})

      Callbacks.put_sns_cert(
        @cert_url,
        :public_key.pem_encode([{:Certificate, der, :not_encrypted}])
      )

      conn =
        conn!(
          c,
          "ses",
          %{
            "from" => "a@example.com",
            "region" => "eu-west-1",
            "topic_arn" => "arn:aws:sns:eu-west-1:1:ses"
          },
          %{
            "access_key" => "AKID",
            "secret" => "s"
          }
        )

      %{key: key, conn: conn}
    end

    defp sns(key, fields, version \\ "2") do
      keys =
        if fields["Type"] == "Notification",
          do: ~w(Message MessageId Subject Timestamp TopicArn Type),
          else: ~w(Message MessageId SubscribeURL Timestamp Token TopicArn Type)

      string = for k <- keys, Map.has_key?(fields, k), into: "", do: "#{k}\n#{fields[k]}\n"
      digest = if version == "1", do: :sha, else: :sha256

      fields
      |> Map.merge(%{
        "SignatureVersion" => version,
        "Signature" => Base.encode64(:public_key.sign(string, digest, key)),
        "SigningCertURL" => @cert_url
      })
      |> Jason.encode!()
    end

    defp notification(event),
      do: %{
        "Type" => "Notification",
        "MessageId" => "sns-1",
        "TopicArn" => "arn:aws:sns:eu-west-1:1:ses",
        "Timestamp" => "2026-03-01T10:00:00.000Z",
        "Message" => Jason.encode!(event)
      }

    test "a signed bounce notification (SignatureVersion 1 and 2)", c do
      d = delivery!(c, c.conn, "ses-1")

      bounce = %{
        "eventType" => "Bounce",
        "mail" => %{"messageId" => "ses-1", "destination" => ["u@example.com"]},
        "bounce" => %{
          "bounceType" => "Permanent",
          "bouncedRecipients" => [%{"emailAddress" => "u@example.com"}]
        }
      }

      assert {:ok, %{applied: 1}} =
               Callbacks.handle("ses", c.conn.id, %{
                 headers: %{},
                 body: sns(c.key, notification(bounce), "1")
               })

      assert status(d) == %{status: "bounced", reason: "hard"}
      assert %{reason: "hard_bounce"} = suppressed(c)

      open = %{
        "eventType" => "Open",
        "mail" => %{"messageId" => "ses-1", "destination" => ["u@example.com"]}
      }

      assert {:ok, %{applied: 1}} =
               Callbacks.handle("ses", c.conn.id, %{
                 headers: %{},
                 body: sns(c.key, notification(open))
               })

      assert status(d).status == "opened"
    end

    test "a forged message, a foreign cert URL or another topic is refused", c do
      body =
        sns(c.key, notification(%{"eventType" => "Delivery", "mail" => %{"messageId" => "x"}}))

      forged = body |> Jason.decode!() |> Map.put("Message", "{}") |> Jason.encode!()

      assert {:error, %{code: :unauthenticated}} =
               Callbacks.handle("ses", c.conn.id, %{headers: %{}, body: forged})

      foreign =
        body
        |> Jason.decode!()
        |> Map.put("SigningCertURL", "https://evil.example.com/x.pem")
        |> Jason.encode!()

      assert {:error, %{code: :unauthenticated}} =
               Callbacks.handle("ses", c.conn.id, %{headers: %{}, body: foreign})

      other = sns(c.key, Map.put(notification(%{}), "TopicArn", "arn:aws:sns:eu-west-1:1:other"))

      assert {:error, %{code: :forbidden}} =
               Callbacks.handle("ses", c.conn.id, %{headers: %{}, body: other})
    end

    test "a subscription confirmation only fetches an SNS URL", c do
      confirm = %{
        "Type" => "SubscriptionConfirmation",
        "MessageId" => "sns-2",
        "Token" => "tok",
        "TopicArn" => "arn:aws:sns:eu-west-1:1:ses",
        "Message" => "confirm",
        "SubscribeURL" => "https://evil.example.com/confirm",
        "Timestamp" => "2026-03-01T10:00:00.000Z"
      }

      assert {:error, %{code: :unavailable}} =
               Callbacks.handle("ses", c.conn.id, %{headers: %{}, body: sns(c.key, confirm)})
    end
  end

  test "the HTTP route: raw body, no session, 401 on a bad signature", c do
    conn =
      conn!(c, "postmark", %{"from" => "a@example.com"}, %{
        "api_key" => "k",
        "webhook_user" => "ket",
        "webhook_password" => "pw"
      })

    d = delivery!(c, conn, "pm-9")

    body =
      Jason.encode!(%{
        "RecordType" => "Open",
        "MessageID" => "pm-9",
        "Recipient" => "u@example.com"
      })

    path = "/api/v1/messaging/callbacks/postmark/#{conn.id}"

    post = fn auth ->
      conn(:post, path, body)
      |> put_req_header("content-type", "application/json")
      |> put_req_header("authorization", "Basic " <> Base.encode64(auth))
      |> KetWeb.PathDispatch.call(KetWeb.PathDispatch.init([]))
    end

    res = post.("ket:pw")
    assert res.status == 200 and Jason.decode!(res.resp_body) == %{"events" => 1, "applied" => 1}
    assert status(d).status == "opened"

    assert post.("ket:bad").status == 401
    assert Connections.remove(c.target, conn.id) |> elem(0) == :ok
    assert post.("ket:pw").status == 404
  end
end
