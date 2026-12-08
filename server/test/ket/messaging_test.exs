defmodule Ket.MessagingTest do
  # Messaging core (roadmap #116, 05 §11.3-§11.4, §12): channel connection Ops, the send pipeline's decisions, the
  # six Swoosh adapters against Ket.Test.FakeESP / FakeSMTP, webhook and Slack/Discord delivery, and the delivery
  # job's retries. Oban (named Oban) and the app env allowlists are node-global: not async.
  use Ket.RepoCase, async: false

  alias Ket.Messaging.{Connection, Connections, Deliveries, Delivery, Send, Suppressions}
  alias Ket.Ops
  alias Ket.Tenancy
  alias Ket.Test.{ConnectorsFixture, FakeESP, FakeSMTP}

  setup do
    c = ConnectorsFixture.tenancy()
    opts = Ket.Jobs.options(false, Ket.Application.jobs())
    start_supervised!({Oban, Keyword.put(opts, :testing, :manual)})

    esp = FakeESP.start()

    previous =
      for k <- [Ket.Messaging, Ket.Webhooks, Ket.Alerts],
          into: %{},
          do: {k, Application.get_env(:ket, k)}

    for k <- Map.keys(previous), do: Application.put_env(:ket, k, allow_hosts: ["127.0.0.1"])

    on_exit(fn ->
      FakeESP.stop(esp)

      for {k, v} <- previous,
          do: if(v, do: Application.put_env(:ket, k, v), else: Application.delete_env(:ket, k))
    end)

    on_exit(&Ket.Shard.flush/0)

    Map.merge(c, %{esp: esp, user: Ket.ID.derive_user(c.env, :app_user, "u1")})
  end

  defp connect(c, provider, config, secrets \\ %{}, extra \\ %{}) do
    Ops.run(
      "channels.connect",
      c.admin,
      Map.merge(
        %{
          env_id: c.env,
          provider: provider,
          name: "#{provider} #{System.unique_integer([:positive])}"
        },
        Map.merge(%{config: config, secrets: secrets}, extra)
      )
    )
  end

  defp connect!(c, provider, config, secrets \\ %{}) do
    {:ok, out} = connect(c, provider, config, secrets)
    out
  end

  defp esp_config(c, provider),
    do: %{
      "from" => "news@example.com",
      "from_name" => "Example",
      "base_url" => FakeESP.url(c.esp, provider)
    }

  @profile %{props: %{"$email" => "u@example.com", "$marketing_opt_out" => false}}
  @message %{"subject" => "Hello", "text" => "Hello there", "html" => "<p>Hello there</p>"}

  defp deliver(c, attrs \\ %{}, opts \\ []) do
    base = %{
      env_id: c.env,
      user_id: c.user,
      channel: "email",
      category: "transactional",
      profile: @profile,
      message: @message
    }

    Send.deliver(struct!(Send, Map.merge(base, attrs)), opts)
  end

  defp drain, do: Oban.drain_queue(queue: :messaging, with_scheduled: true, with_recursion: true)

  defp delivery(id), do: Repo.get!(Delivery, id)

  defp settings(c, m) do
    env = Tenancy.lock_environment(Tenancy.get_environment(c.env))

    {:ok, _} =
      Tenancy.update_environment(env, %{settings: Map.put(env.settings || %{}, "messaging", m)})
  end

  describe "channel connections" do
    test "connect stores secrets sealed and write-only; list, update, providers, remove", c do
      out =
        connect!(c, "postmark", esp_config(c, "postmark"), %{
          "api_key" => "pm-token",
          "webhook_user" => "ket",
          "webhook_password" => "pw"
        })

      assert %{
               channel: "email",
               is_default: true,
               secrets_set: ["api_key", "webhook_password", "webhook_user"]
             } = out

      assert out.callback_path == "/api/v1/messaging/callbacks/postmark/#{out.id}"
      refute inspect(out) =~ "pm-token"

      row = Repo.get!(Connection, out.id)
      refute row.secret_ct =~ "pm-token"
      assert {:ok, %{"api_key" => "pm-token"}} = Connections.secrets(row)

      second = connect!(c, "resend", esp_config(c, "resend"), %{"api_key" => "re"})
      assert second.is_default == false

      assert {:ok, %{connections: [_, _], next: nil}} =
               Ops.run("channels.list", c.admin, %{env_id: c.env, channel: "email"})

      Repo.update!(Ecto.Changeset.change(row, verified_at: DateTime.utc_now()))

      assert {:ok, up} =
               Ops.run("channels.update", c.admin, %{
                 env_id: c.env,
                 id: out.id,
                 config: %{"message_stream" => "broadcast", "from_name" => nil},
                 secrets: %{"webhook_user" => nil}
               })

      assert up.config["message_stream"] == "broadcast" and
               not Map.has_key?(up.config, "from_name")

      assert up.secrets_set == ["api_key", "webhook_password"] and up.verified_at == nil

      assert {:ok, %{providers: ps}} = Ops.run("channels.providers", c.admin, %{env_id: c.env})

      assert Enum.map(ps, & &1.provider) ==
               ~w(discord mailgun postmark resend sendgrid ses slack smtp webhook)

      ses = Enum.find(ps, &(&1.provider == "ses"))
      assert ses.config_schema["properties"]["secret"]["writeOnly"] == true

      assert {:ok, %{is_default: false}} =
               Ops.run("channels.remove", c.admin, %{env_id: c.env, id: out.id})

      assert Repo.get!(Connection, second.id).is_default

      assert {:error, %{code: :not_found}} =
               Ops.run("channels.update", c.admin, %{env_id: c.env, id: out.id})
    end

    test "provider settings are validated", c do
      assert {:error, %{code: :invalid_input, details: %{errors: errs}}} =
               connect(c, "mailgun", %{"from" => "not-an-address", "colour" => "red"}, %{})

      paths = Enum.map(errs, & &1.path)
      assert "config.colour" in paths and "config.domain" in paths and "config.from" in paths
      assert "secrets.api_key" in paths

      assert {:error, %{details: %{errors: [%{path: "secrets.url"}]}}} =
               connect(c, "slack", %{}, %{})

      assert {:error, %{details: %{errors: [%{path: "config.relay"}]}}} =
               connect(c, "smtp", %{"relay" => "smtp://x y", "from" => "a@b.co"})

      assert {:error, %{details: %{field: "config.endpoint_id"}}} =
               connect(c, "webhook", %{"endpoint_id" => "whk_01h455vb4pex5vsknk084sn02q"})
    end
  end

  describe "email adapters" do
    for {provider, secrets} <- [
          {"postmark", %{"api_key" => "k"}},
          {"resend", %{"api_key" => "k"}},
          {"sendgrid", %{"api_key" => "k"}},
          {"mailgun", %{"api_key" => "k"}},
          {"ses", %{"access_key" => "AKID", "secret" => "s"}}
        ] do
      @provider provider
      @secrets secrets
      test "#{provider} sends through Swoosh to the fake ESP", c do
        config =
          case @provider do
            "ses" ->
              %{
                "from" => "news@example.com",
                "region" => "eu-west-1",
                "host" => FakeESP.url(c.esp, "ses")
              }

            "mailgun" ->
              Map.put(esp_config(c, "mailgun"), "domain", "mg.example.com")

            p ->
              esp_config(c, p)
          end

        connect!(c, @provider, config, @secrets)
        assert {:ok, %{status: "queued", delivery_id: id, replayed: false}} = deliver(c)
        drain()

        d = delivery(id)
        assert d.status == "sent" and d.message == nil and d.attempts == 1

        expected = %{
          "postmark" => "pm-",
          "resend" => "re-",
          "sendgrid" => "sg-",
          "mailgun" => "mg-",
          "ses" => "ses-"
        }

        assert String.starts_with?(d.provider_message_id, expected[@provider])
        refute String.contains?(d.provider_message_id, "<")

        assert [{@provider, req}] = FakeESP.log(c.esp)
        # SES carries the whole MIME message base64-encoded
        assert if(@provider == "ses",
                 do: req.body =~ "Action=SendRawEmail",
                 else: req.body =~ "u@example.com" or req.body =~ "u%40example.com"
               )
      end
    end

    test "smtp sends to the fake SMTP server with the delivery's Message-ID", c do
      {port, _} = FakeSMTP.start(self())

      connect!(
        c,
        "smtp",
        %{
          "relay" => "127.0.0.1",
          "port" => port,
          "tls" => "never",
          "auth" => "always",
          "username" => "ket",
          "from" => "news@example.com"
        },
        %{"password" => "pw"}
      )

      assert {:ok, %{delivery_id: id}} = deliver(c)
      drain()

      assert_receive {:fake_smtp, cmds, data}, 5_000
      assert Enum.any?(cmds, &String.starts_with?(&1, "AUTH"))
      assert Enum.any?(cmds, &(&1 =~ "u@example.com"))
      assert data =~ "Message-ID: <#{id}@ket>"
      assert %{status: "sent", provider_message_id: pid} = delivery(id)
      assert pid == "#{id}@ket"
    end

    test "smtp permanent failure is a rejection", c do
      {port, _} = FakeSMTP.start(self(), reject: 550)

      connect!(c, "smtp", %{
        "relay" => "127.0.0.1",
        "port" => port,
        "tls" => "never",
        "from" => "a@example.com"
      })

      assert {:ok, %{delivery_id: id}} = deliver(c)
      drain()
      assert %{status: "failed", reason: "provider_rejected"} = delivery(id)
    end

    test "5xx retries with backoff, 4xx is rejected, the last failed attempt is provider_error",
         c do
      connect!(c, "postmark", esp_config(c, "postmark"), %{"api_key" => "k"})

      FakeESP.fail(c.esp, "postmark", 503)
      assert {:ok, %{delivery_id: id}} = deliver(c)
      drain()
      assert %{status: "sent", attempts: 2} = delivery(id)

      FakeESP.fail(c.esp, "postmark", 422)
      assert {:ok, %{delivery_id: id}} = deliver(c)
      drain()
      assert %{status: "failed", reason: "provider_rejected"} = delivery(id)

      FakeESP.fail(c.esp, "postmark", 500, 5)
      assert {:ok, %{delivery_id: id}} = deliver(c)
      drain()
      d = delivery(id)
      assert d.status == "failed" and d.reason == "provider_error"
      assert Enum.map(d.history, & &1["status"]) == ["queued", "failed"]
    end

    test "channels.test sends a test email and marks the connection verified", c do
      out = connect!(c, "resend", esp_config(c, "resend"), %{"api_key" => "k"})

      assert {:error, %{details: %{field: "to"}}} =
               Ops.run("channels.test", c.admin, %{env_id: c.env, id: out.id})

      assert {:ok, %{ok: true, provider_message_id: "re-" <> _, verified_at: %DateTime{}}} =
               Ops.run("channels.test", c.admin, %{
                 env_id: c.env,
                 id: out.id,
                 to: "me@example.com"
               })

      FakeESP.fail(c.esp, "resend", 401)

      assert {:ok, %{ok: false, error: "http 401"}} =
               Ops.run("channels.test", c.admin, %{
                 env_id: c.env,
                 id: out.id,
                 to: "me@example.com"
               })
    end
  end

  describe "webhook, Slack and Discord" do
    test "webhook messages go through a Ket.Webhooks endpoint delivery", c do
      {:ok, e} =
        Ops.run("webhooks.create", c.admin, %{
          org_id: c.org,
          env_id: c.env,
          url: FakeESP.url(c.esp, "hook") <> "/hook",
          events: ["message.sent"]
        })

      connect!(c, "webhook", %{"endpoint_id" => e.id})

      assert {:ok, %{delivery_id: id}} =
               deliver(c, %{channel: "webhook", message: Map.put(@message, "data", %{"k" => 1})})

      drain()
      d = delivery(id)
      assert d.status == "sent" and String.starts_with?(d.provider_message_id, "wdl_")
      assert d.address_hash == nil

      Oban.drain_queue(queue: :webhooks, with_scheduled: true)
      assert [{"hook", req}] = FakeESP.log(c.esp)
      body = Jason.decode!(req.body)
      assert body["type"] == "message.sent" and body["data"]["delivery_id"] == id
      assert body["data"]["data"] == %{"k" => 1} and req.headers["webhook-signature"] =~ "v1,"
    end

    test "slack and discord post through Ket.Alerts.Channels", c do
      hook = FakeESP.url(c.esp, "hook") <> "/hook"
      connect!(c, "slack", %{}, %{"url" => hook})
      connect!(c, "discord", %{}, %{"url" => hook})

      assert {:ok, %{delivery_id: s}} = deliver(c, %{channel: "slack"})
      assert {:ok, %{delivery_id: d}} = deliver(c, %{channel: "discord"})
      drain()

      assert %{status: "sent"} = delivery(s)
      assert %{status: "sent"} = delivery(d)
      assert [{"hook", a}, {"hook", b}] = FakeESP.log(c.esp)
      assert a.body =~ "Hello" and b.body =~ "Hello"
    end
  end

  describe "send pipeline" do
    setup c do
      connect!(c, "postmark", esp_config(c, "postmark"), %{"api_key" => "k"})
      :ok
    end

    test "dedupe: an idempotency key replays its delivery", c do
      assert {:ok, %{delivery_id: id, replayed: false}} = deliver(c, %{idempotency_key: "k1"})
      assert {:ok, %{delivery_id: ^id, replayed: true}} = deliver(c, %{idempotency_key: "k1"})
      assert Repo.aggregate(Delivery, :count) == 1
    end

    test "address: email without one is suppressed:no_address; to wins", c do
      assert {:ok, %{status: "suppressed", reason: "no_address"}} =
               deliver(c, %{profile: %{props: %{}}})

      assert {:ok, %{status: "queued"}} =
               deliver(c, %{
                 profile: %{props: %{}},
                 message: Map.put(@message, "to", %{"email" => "x@example.com"})
               })
    end

    test "consent: $marketing_opt_out, then the region mode; transactional skips it", c do
      out = %{props: %{"$email" => "u@example.com", "$marketing_opt_out" => true}}

      assert {:ok, %{status: "suppressed", reason: "consent"}} =
               deliver(c, %{category: "marketing", profile: out})

      assert {:ok, %{status: "queued"}} = deliver(c, %{category: "transactional", profile: out})

      de = %{props: %{"$email" => "u@example.com"}, country: "DE"}
      us = %{props: %{"$email" => "u@example.com"}, country: "US"}

      assert {:ok, %{status: "suppressed", reason: "consent"}} =
               deliver(c, %{category: "marketing", profile: de})

      assert {:ok, %{status: "queued"}} = deliver(c, %{category: "marketing", profile: us})
    end

    test "topic: opted-out users are suppressed; opt-in regions read the default as opted_out",
         c do
      {:ok, _} =
        Ops.run("topics.create", c.admin, %{
          project_id: c.project,
          key: "news",
          name: "News",
          channels: ["email"]
        })

      # the region decides the default: an unknown or opt-in region needs an explicit opt-in (05 §12.3)
      us = %{props: %{"$email" => "u@example.com", "$marketing_opt_out" => false}, country: "US"}

      assert {:ok, %{status: "queued"}} =
               deliver(c, %{category: "marketing", topic: "news", profile: us})

      assert {:ok, %{status: "suppressed", reason: "topic"}} =
               deliver(c, %{category: "marketing", topic: "news"})

      assert {:ok, %{subscriptions: [%{topic: "news", status: "opted_out", source: "api"}]}} =
               Ops.run("subscriptions.set_user", c.admin, %{
                 env_id: c.env,
                 user_id: c.user,
                 choices: [%{topic: "news", status: "opted_out"}]
               })

      assert {:ok, %{status: "suppressed", reason: "topic"}} =
               deliver(c, %{category: "marketing", topic: "news", profile: us})

      assert {:ok, %{status: "queued"}} = deliver(c, %{category: "transactional", topic: "news"})

      other = Ket.ID.derive_user(c.env, :app_user, "u2")
      de = %{props: %{"$email" => "d@example.com", "$marketing_opt_out" => false}, country: "DE"}

      assert {:ok, %{status: "suppressed", reason: "topic"}} =
               deliver(c, %{user_id: other, category: "marketing", topic: "news", profile: de})

      assert {:error, %{code: :invalid_input}} =
               Ops.run("subscriptions.set_user", c.admin, %{
                 env_id: c.env,
                 user_id: c.user,
                 choices: [%{topic: "news", channel: "slack", status: "opted_in"}]
               })
    end

    test "an unknown topic suppresses a marketing send", c do
      us = %{props: %{"$email" => "u@example.com", "$marketing_opt_out" => false}, country: "US"}

      assert {:ok, %{status: "suppressed", reason: "topic"}} =
               deliver(c, %{category: "marketing", topic: "gone", profile: us})
    end

    test "a deferred send re-checks topic and suppression list when its job runs", c do
      settings(c, %{
        "quiet_hours" => %{
          "channels" => ["email"],
          "from" => "00:00",
          "to" => "23:59",
          "fallback_tz" => nil
        }
      })

      {:ok, _} =
        Ops.run("topics.create", c.admin, %{
          project_id: c.project,
          key: "news",
          name: "News",
          channels: ["email"]
        })

      us = %{props: %{"$email" => "u@example.com", "$marketing_opt_out" => false}, country: "US"}
      send = %{category: "marketing", topic: "news", profile: us}
      at = ~U[2026-03-01 12:00:00Z]

      assert {:ok, %{status: "deferred", delivery_id: opted_out}} =
               deliver(c, send, now: at, jitter: false)

      {:ok, _} =
        Ops.run("subscriptions.set_user", c.admin, %{
          env_id: c.env,
          user_id: c.user,
          choices: [%{topic: "news", status: "opted_out"}]
        })

      drain()
      assert %{status: "suppressed", reason: "topic", message: nil} = delivery(opted_out)

      {:ok, _} =
        Ops.run("subscriptions.set_user", c.admin, %{
          env_id: c.env,
          user_id: c.user,
          choices: [%{topic: "news", status: "opted_in"}]
        })

      assert {:ok, %{status: "deferred", delivery_id: listed}} =
               deliver(c, send, now: at, jitter: false)

      assert {:ok, %{status: "deferred", delivery_id: sent}} =
               deliver(c, send, now: at, jitter: false)

      :ok = Suppressions.add(c.env, "email", "u@example.com", "manual")
      # another address: not on the list, so the recheck passes and it is sent
      d = delivery(sent)

      Repo.update!(
        Ecto.Changeset.change(d, message: put_in(d.message, ["to", "email"], "v@example.com"))
      )

      drain()
      assert %{status: "suppressed", reason: "list"} = delivery(listed)
      assert %{status: "sent"} = delivery(sent)
    end

    test "suppression list by category", c do
      :ok = Suppressions.add(c.env, "email", " U@Example.com ", "manual")
      assert {:ok, %{status: "suppressed", reason: "list"}} = deliver(c, %{category: "marketing"})
      assert {:ok, %{status: "queued"}} = deliver(c, %{category: "transactional"})

      {:ok, _} =
        Ops.run("suppressions.remove", c.admin, %{env_id: c.env, address: "u@example.com"})

      {:ok, s} =
        Ops.run("suppressions.add", c.admin, %{
          env_id: c.env,
          address: "u@example.com",
          reason: "unsubscribe_all"
        })

      assert s.reason == "unsubscribe_all"

      assert {:ok, %{status: "suppressed", reason: "list"}} =
               deliver(c, %{category: "transactional"})

      assert {:ok, %{status: "queued"}} = deliver(c, %{category: "operational"})

      assert {:ok, %{suppressions: [%{reason: "unsubscribe_all"}], next: nil}} =
               Ops.run("suppressions.list", c.admin, %{env_id: c.env, address: "U@EXAMPLE.COM"})
    end

    test "frequency caps: drop or defer; a failed send releases the reservation", c do
      {:ok, _} =
        Ops.run("messaging_settings.update", c.admin, %{
          env_id: c.env,
          caps: [%{channel: "email", category: "marketing", max: 1, window: "day"}]
        })

      assert {:ok, %{status: "queued", delivery_id: first}} = deliver(c, %{category: "marketing"})
      assert {:ok, %{status: "suppressed", reason: "cap"}} = deliver(c, %{category: "marketing"})
      assert {:ok, %{status: "queued"}} = deliver(c, %{category: "transactional"})

      FakeESP.fail(c.esp, "postmark", 400)
      Oban.drain_queue(queue: :messaging)
      assert %{status: "failed"} = delivery(first)
      assert {:ok, %{status: "queued"}} = deliver(c, %{category: "marketing"})

      {:ok, %{on_cap: "defer"}} =
        Ops.run("messaging_settings.update", c.admin, %{env_id: c.env, on_cap: "defer"})

      assert {:ok, %{status: "deferred", reason: "cap", delivery_id: id}} =
               deliver(c, %{category: "marketing"})

      assert [%{scheduled_at: at}] = jobs_of(id)
      assert DateTime.compare(at, DateTime.utc_now()) == :gt
    end

    test "quiet hours defer marketing sends to the window's end", c do
      settings(c, %{
        "quiet_hours" => %{
          "channels" => ["email"],
          "from" => "21:00",
          "to" => "08:00",
          "fallback_tz" => nil
        }
      })

      now = ~U[2026-03-01 22:30:00Z]

      assert {:ok, %{status: "deferred", reason: "quiet_hours", delivery_id: id}} =
               deliver(c, %{category: "marketing"}, now: now, jitter: false)

      assert [%{scheduled_at: at}] = jobs_of(id)
      assert DateTime.compare(at, ~U[2026-03-02 08:00:00Z]) == :eq

      rome = put_in(@profile, [:props, "$timezone"], "Europe/Rome")

      assert {:ok, %{status: "queued"}} =
               deliver(c, %{category: "marketing", profile: rome},
                 now: ~U[2026-03-01 19:30:00Z],
                 jitter: false
               )

      assert {:ok, %{status: "queued"}} = deliver(c, %{category: "transactional"}, now: now)
    end

    test "invalid sends record nothing", c do
      assert {:error, %{details: %{field: "category"}}} = deliver(c, %{category: "promo"})
      assert {:error, %{details: %{field: "channel"}}} = deliver(c, %{channel: "in_app"})
      assert {:error, %{details: %{field: "channel"}}} = deliver(c, %{channel: "slack"})
      assert {:error, %{details: %{field: "user_id"}}} = deliver(c, %{user_id: "nope"})
      assert Repo.aggregate(Delivery, :count) == 0
    end

    test "deliveries.list / get show the decision and its history", c do
      {:ok, %{delivery_id: id}} = deliver(c, %{profile: %{props: %{}}})
      {:ok, %{delivery_id: q}} = deliver(c)

      assert {:ok, %{deliveries: [%{id: ^id, reason: "no_address"}], next: nil}} =
               Ops.run("deliveries.list", c.admin, %{env_id: c.env, status: "suppressed"})

      assert {:ok, %{deliveries: [_, _]}} =
               Ops.run("deliveries.list", c.admin, %{env_id: c.env, user_id: c.user})

      assert {:error, %{code: :invalid_input}} =
               Ops.run("deliveries.list", c.admin, %{env_id: c.env, user_id: "x"})

      # template and journey filters (the dashboard's delivery log)
      assert {:ok, %{deliveries: []}} =
               Ops.run("deliveries.list", c.admin, %{
                 env_id: c.env,
                 template_id: "tpl_01h455vb4pex5vsknk084sn02q"
               })

      assert {:ok, %{deliveries: []}} =
               Ops.run("deliveries.list", c.admin, %{
                 env_id: c.env,
                 journey_id: "jrn_01h455vb4pex5vsknk084sn02q"
               })

      assert {:error, %{code: :invalid_input, details: %{field: "journey_id"}}} =
               Ops.run("deliveries.list", c.admin, %{env_id: c.env, journey_id: "x"})

      assert {:ok, %{id: ^q, status: "queued", history: [%{"status" => "queued"}]}} =
               Ops.run("deliveries.get", c.admin, %{env_id: c.env, id: q})

      assert {:ok, %{caps: [], on_cap: "drop", opt_in_everywhere: false}} =
               Ops.run("messaging_settings.get", c.admin, %{env_id: c.env})

      assert {:error, %{code: :invalid_input}} =
               Ops.run("messaging_settings.update", c.admin, %{
                 env_id: c.env,
                 quiet_hours: %{fallback_tz: "Mars/Olympus"}
               })
    end

    test "every status change is a deliveries analytics row (telemetry)", c do
      ref = make_ref()
      test = self()

      :telemetry.attach(
        "msg-#{inspect(ref)}",
        [:ket, :messaging, :delivery],
        fn _, _, %{row: row}, _ -> send(test, {:row, row.status, row.source}) end,
        nil
      )

      on_exit(fn -> :telemetry.detach("msg-#{inspect(ref)}") end)

      {:ok, %{delivery_id: id}} = deliver(c, %{source: "journey"})
      drain()
      assert_received {:row, "queued", "journey"}
      assert_received {:row, "sent", "journey"}
      assert %{status: "sent"} = Deliveries.get(c.env, id) |> elem(1)
    end
  end

  defp jobs_of(id) do
    Repo.all(
      from j in Oban.Job,
        where: j.worker == "Ket.Messaging.Jobs.Deliver" and j.state in ["scheduled", "available"]
    )
    |> Enum.filter(&(&1.args["delivery_id"] == id))
  end
end
