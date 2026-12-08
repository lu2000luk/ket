defmodule Ket.Messaging.ScriptProvidersTest do
  # Script email providers (roadmap #213, 05 §11.4.1, R-28): an Elixir provider (and a JS one on real workerd)
  # registered by `messaging.provider.send/callback` hooks shows in channels.providers, takes a `script:<slug>`
  # connection whose ket-secret field reaches the hook as a secrets.ref URL, sends against Ket.Test.FakeESP, maps
  # every result to its delivery status (throw/invalid = retry) and maps callback events to deliveries and
  # suppressions. The loader, Oban and the hook registry are node-global: not async.
  use Ket.RepoCase, async: false

  alias Ket.Ingest.RateLimit
  alias Ket.Messaging.{Callbacks, Connections, Delivery, ScriptProviders, Send, Suppressions}
  alias Ket.Ops
  alias Ket.Scripts.{Bridge, Dispatch, ElixirHooks, Manifest, Runtime}
  alias Ket.Scripts.Bridge.NetFetch
  alias Ket.Scripts.Bridge.Registry, as: BridgeRegistry
  alias Ket.Scripts.ElixirHooks.Loader
  alias Ket.Test.{ConnectorsFixture, FakeESP}

  @moduletag :tmp_dir

  @schema %{
    "type" => "object",
    "required" => ["apiKey", "base"],
    "properties" => %{
      "apiKey" => %{"type" => "string", "format" => "ket-secret"},
      "base" => %{"type" => "string", "format" => "uri"}
    }
  }

  @hook """
  defmodule Hooks do
    use Ket.Hooks

    @impl true
    def hooks,
      do: [
        {"messaging.provider.send:acme",
         provider: %{label: "Acme Mail", config_schema: #{inspect(@schema)}}},
        {"messaging.provider.callback:acme", []}
      ]

    @impl true
    def capabilities, do: []

    @impl true
    def handle("messaging.provider.send:acme", %{"message" => %{"subject" => "throw"}}, _api),
      do: raise("boom")

    def handle("messaging.provider.send:acme", %{"message" => %{"subject" => "reject"}}, _api),
      do: {:ok, %{"status" => "rejected", "reason" => "acme: no such mailbox", "suppress" => "hard_bounce"}, []}

    def handle("messaging.provider.send:acme", %{"message" => %{"subject" => "invalid"}}, _api),
      do: {:ok, %{"status" => "maybe"}, []}

    def handle("messaging.provider.send:acme", ctx, api) do
      cfg = ctx["connection"]["config"]
      m = ctx["message"]
      send(:ket_script_provider_test, {:send_ctx, ctx})
      body = Jason.encode!(%{to: m["to"]["email"], subject: m["subject"], html: m["html"]})

      args = %{
        "url_ref" => cfg["base"] <> "/emails",
        "method" => "POST",
        "headers" => %{"authorization" => "Bearer " <> cfg["apiKey"], "content-type" => "application/json"},
        "body_b64" => Base.encode64(body)
      }

      case API.call(api, "net.fetch", args) do
        {:ok, %{status: s}} when s == 429 or s >= 500 ->
          {:ok, %{"status" => "retry", "retryAfterMs" => 1000}, []}

        {:ok, %{status: 200, body_b64: b}} ->
          id = Jason.decode!(Base.decode64!(b))["id"]
          {:ok, %{"status" => "sent", "providerMessageId" => id, "costMicros" => 120}, []}

        {:ok, %{status: s}} ->
          {:ok, %{"status" => "rejected", "reason" => "acme \#{s}"}, []}

        {:error, e} ->
          {:error, e}
      end
    end

    def handle("messaging.provider.callback:acme", %{"request" => r}, _api) do
      cond do
        r["headers"]["x-acme-token"] == "boom" ->
          raise "bad callback"

        r["headers"]["x-acme-token"] != "ok" ->
          {:ok, %{"events" => [], "response" => %{"status" => 401, "body" => "bad token"}}, []}

        true ->
          events =
            for e <- Jason.decode!(r["body"]),
                do: %{"providerMessageId" => e["id"], "status" => e["type"], "bounce" => e["bounce"]}

          {:ok, %{"events" => events}, []}
      end
    end
  end
  """

  @js """
  messaging.provider("jsmail", {
    label: "JS Mail",
    configSchema: {
      type: "object",
      required: ["apiKey", "base"],
      properties: { apiKey: { type: "string", format: "ket-secret" }, base: { type: "string" } },
    },
  }).send = async (ctx) => {
    const r = await utils.fetch(`${ctx.connection.config.base}/emails`, {
      method: "POST",
      headers: { authorization: `Bearer ${ctx.connection.config.apiKey}`, "content-type": "application/json" },
      body: JSON.stringify({ to: ctx.message.to.email, subject: ctx.message.subject }),
    });
    if (r.status === 429 || r.status >= 500) return { status: "retry", retryAfterMs: 60000 };
    if (!r.ok) return { status: "rejected", reason: `jsmail ${r.status}` };
    return { status: "sent", providerMessageId: (await r.json()).id };
  };
  """

  @runtime_js Path.expand("../../../priv/runtime/script-runtime/2026-11.js", __DIR__)

  setup %{tmp_dir: dir} do
    Process.register(self(), :ket_script_provider_test)
    storage = Application.get_env(:ket, Ket.Storage)
    Application.put_env(:ket, Ket.Storage, root: Path.join(dir, "objects"))
    boot = Application.get_env(:ket, :boot, [])
    Application.put_env(:ket, :boot, Keyword.put(boot, :scripts_allow_http, true))
    Application.put_env(:ket, NetFetch, allow_hosts: ["127.0.0.1"])
    esp = FakeESP.start()

    on_exit(fn ->
      FakeESP.stop(esp)
      Application.put_env(:ket, :boot, boot)
      Application.delete_env(:ket, NetFetch)

      if storage,
        do: Application.put_env(:ket, Ket.Storage, storage),
        else: Application.delete_env(:ket, Ket.Storage)

      for e <- Loader.entries(), e.kind == :version, do: Loader.unload(e.key)
    end)

    opts = Ket.Jobs.options(false, Ket.Application.jobs())
    start_supervised!({Oban, Keyword.put(opts, :testing, :manual)})
    if :ets.whereis(:ket_bridge_calls) == :undefined, do: start_supervised!(BridgeRegistry)
    start_supervised!({Dispatch, workerd_procs: 1, scripts_max_inflight: 4})

    c = ConnectorsFixture.tenancy()
    target = %{org_id: c.org, project_id: c.project, env_id: c.env}

    {:ok, _} =
      Ket.Secrets.create(
        %{org_id: c.org, project_id: c.project},
        %{name: "acmeKey", values: %{c.env => "acme-live-key-123"}},
        "test"
      )

    {:ok, v} =
      ElixirHooks.create(
        %{target | env_id: nil},
        %{slug: "mailer", files: %{"hooks.ex" => @hook}},
        "mem_t"
      )

    {:ok, _} = ElixirHooks.load(c.project, v.id)

    {:ok, hooks} =
      ElixirHooks.handlers(v.id, %{deployment_id: "dpl_mailer"},
        script: "mailer",
        script_id: "scr_mailer"
      )

    install = fn extra ->
      :ok =
        Dispatch.install(c.env, %{
          version: System.unique_integer([:positive, :monotonic]),
          project_id: c.project,
          org_id: c.org,
          hooks: Map.merge(hooks, extra)
        })
    end

    install.(%{})

    Map.merge(c, %{
      esp: esp,
      target: target,
      install: install,
      user: Ket.ID.derive_user(c.env, :app_user, "u1")
    })
  end

  defp connect(c, provider, config, secrets \\ %{}) do
    Ops.run("channels.connect", c.admin, %{
      env_id: c.env,
      provider: provider,
      name: "#{provider} #{System.unique_integer([:positive])}",
      config: config,
      secrets: secrets
    })
  end

  defp config(c), do: %{"apiKey" => "acmeKey", "base" => "http://127.0.0.1:#{c.esp.port}"}

  defp deliver(c, subject, email \\ "ada@example.com") do
    {:ok, %{status: "queued", delivery_id: id}} =
      Send.deliver(%Send{
        env_id: c.env,
        user_id: c.user,
        channel: "email",
        category: "transactional",
        profile: %{props: %{"$email" => email}},
        message: %{"subject" => subject, "text" => "Hi", "html" => "<p>Hi</p>"}
      })

    id
  end

  defp drain, do: Oban.drain_queue(queue: :messaging, with_scheduled: true, with_recursion: true)

  defp suppressed(c),
    do: Suppressions.lookup(c.env, "email", Ket.Messaging.address_hash("ada@example.com"))

  describe "Elixir provider" do
    test "listed by channels.providers with its generated config schema", c do
      assert {:ok, %{providers: ps}} = Ops.run("channels.providers", c.admin, %{env_id: c.env})

      assert %{
               provider: "script:acme",
               channel: "email",
               label: "Acme Mail",
               source: "script",
               script: "mailer",
               callbacks: true,
               config_schema: %{"properties" => props, "required" => ["apiKey", "base"]}
             } = Enum.find(ps, &(&1.provider == "script:acme"))

      assert props["apiKey"]["format"] == "ket-secret" and props["rate_per_s"]["type"] == "number"
      assert Enum.count(ps, &(&1.source == "builtin")) == 9
    end

    test "connect validates the config against the provider's schema; no secrets", c do
      assert {:error, %Ket.Error{code: :invalid_input, details: %{field: "provider"}}} =
               connect(c, "script:nope", config(c))

      assert {:error, %Ket.Error{details: %{errors: errs}}} =
               connect(c, "script:acme", %{"apiKey" => "not a name!", "extra" => 1}, %{"k" => "v"})

      paths = Enum.map(errs, & &1.path)
      assert "secrets" in paths and "config.apiKey" in paths and "config.extra" in paths
      assert "config.base" in paths

      assert {:ok, out} = connect(c, "script:acme", config(c))

      assert %{channel: "email", secrets_set: [], is_default: true} = out
      assert out.callback_path == "/api/v1/messaging/callbacks/script/#{out.id}"
    end

    test "sends through the hook with the secret ref, sent with provider id and cost", c do
      {:ok, _} = connect(c, "script:acme", config(c))
      id = deliver(c, "Welcome")
      drain()

      assert_receive {:send_ctx, ctx}
      assert ctx["connection"]["config"]["apiKey"] == "https://ket-secret.invalid/acmeKey"

      assert %{
               "to" => %{"email" => "ada@example.com"},
               "deliveryId" => ^id,
               "category" => "transactional"
             } =
               ctx["message"]

      assert ctx["user"]["id"] == c.user

      assert [{"resend", req}] = FakeESP.log(c.esp)
      # Ket substituted the ref outside the hook (03 §5.5)
      assert req.headers["authorization"] == "Bearer acme-live-key-123"
      assert Jason.decode!(req.body)["subject"] == "Welcome"

      assert %{status: "sent", provider_message_id: "re-1", cost_micros: 120, message: nil} =
               Repo.get!(Delivery, id)
    end

    test "rejected with suppress fails at once and suppresses; throw and invalid results retry",
         c do
      {:ok, _} = connect(c, "script:acme", config(c))

      rejected = deliver(c, "reject")
      drain()

      assert %{status: "failed", reason: "provider_rejected"} = Repo.get!(Delivery, rejected)
      assert %{reason: "hard_bounce"} = suppressed(c)

      for subject <- ["throw", "invalid"] do
        id = deliver(c, subject, subject <> "@example.com")
        assert %{failure: 1} = Oban.drain_queue(queue: :messaging)
        assert %{status: "queued", attempts: 1} = Repo.get!(Delivery, id)
      end
    end

    test "a provider asking to retry on 5xx retries, then sends", c do
      {:ok, _} = connect(c, "script:acme", config(c))
      FakeESP.fail(c.esp, "resend", 503)
      id = deliver(c, "Later")

      assert %{failure: 1} = Oban.drain_queue(queue: :messaging)
      assert %{status: "queued"} = Repo.get!(Delivery, id)
      drain()
      assert %{status: "sent"} = Repo.get!(Delivery, id)
    end

    test "callbacks map events to deliveries and suppressions; the script picks the answer", c do
      {:ok, conn} = connect(c, "script:acme", config(c))
      id = deliver(c, "Welcome")
      drain()
      %{provider_message_id: pid} = Repo.get!(Delivery, id)

      body = Jason.encode!([%{"id" => pid, "type" => "bounced", "bounce" => "hard"}])

      assert {:ok, %{events: 1, applied: 1, response: nil}} =
               Callbacks.handle("script", conn.id, %{
                 method: "POST",
                 headers: %{"x-acme-token" => "ok"},
                 query: %{},
                 body: body
               })

      assert %{status: "bounced", reason: "hard"} = Repo.get!(Delivery, id)
      assert %{reason: "hard_bounce"} = suppressed(c)

      # through the HTTP endpoint: the script's own answer, and 500 when it throws
      bad =
        :post
        |> Plug.Test.conn("/api/v1/messaging/callbacks/script/#{conn.id}?x=1", "[]")
        |> Plug.Conn.put_req_header("x-acme-token", "nope")
        |> KetWeb.MessagingCallbacks.call("script", conn.id)

      assert {401, "bad token"} == {bad.status, bad.resp_body}

      boom =
        :post
        |> Plug.Test.conn("/api/v1/messaging/callbacks/script/#{conn.id}", "[]")
        |> Plug.Conn.put_req_header("x-acme-token", "boom")
        |> KetWeb.MessagingCallbacks.call("script", conn.id)

      assert boom.status == 500

      # forged callbacks cost a sandbox run each: a per-connection bucket answers 429 once drained
      # (empty bucket last refilled a minute ahead, so no refill happens during the test)
      :ets.insert(
        RateLimit.table(),
        {{:custom, Callbacks.script_rate_key(conn.id)}, 0,
         System.monotonic_time(:millisecond) + 60_000}
      )

      limited =
        :post
        |> Plug.Test.conn("/api/v1/messaging/callbacks/script/#{conn.id}", "[]")
        |> Plug.Conn.put_req_header("x-acme-token", "ok")
        |> KetWeb.MessagingCallbacks.call("script", conn.id)

      assert limited.status == 429
      assert [_] = Plug.Conn.get_resp_header(limited, "retry-after")

      # a built-in connection is not reachable as a script callback
      {:ok, pm} =
        connect(c, "postmark", %{"from" => "a@example.com"}, %{"api_key" => "k"})

      assert {:error, %Ket.Error{code: :not_found}} =
               Callbacks.handle("script", pm.id, %{headers: %{}, body: "[]"})
    end

    test "without a callback handler the endpoint is 404", c do
      {:ok, conn} = connect(c, "script:acme", config(c))
      {:ok, h} = Map.fetch(Dispatch.installed(c.env), :hooks)
      send_only = for %{hook: "messaging.provider.send:" <> _ = id, handlers: _} <- h, do: id
      assert send_only == ["messaging.provider.send:acme"]

      :ok =
        Dispatch.install(c.env, %{
          version: System.unique_integer([:positive, :monotonic]),
          project_id: c.project,
          org_id: c.org,
          hooks: %{"messaging.provider.send:acme" => Dispatch.handlers(c.env, hd(send_only))}
        })

      assert {:error, %Ket.Error{code: :not_found}} =
               Callbacks.handle("script", conn.id, %{headers: %{}, body: "[]"})

      assert [%{callbacks: false}] = ScriptProviders.list(c.env)
    end

    test "one script per slug: another script's deploy is a conflict", c do
      ids = ["messaging.provider.send:acme"]
      assert :ok = ScriptProviders.check_deploy(c.target, "scr_mailer", ids)

      assert {:error, %Ket.Error{code: :conflict, details: %{script: "mailer"}}} =
               ScriptProviders.check_deploy(c.target, "scr_other", ids)

      assert :ok = ScriptProviders.check_deploy(c.target, "scr_other", ["crash.report"])
    end

    test "an undeployed provider retries its deliveries", c do
      {:ok, _} = connect(c, "script:acme", config(c))

      Dispatch.install(c.env, %{
        version: System.unique_integer([:positive, :monotonic]),
        project_id: c.project,
        org_id: c.org,
        hooks: %{}
      })

      id = deliver(c, "Welcome")

      assert %{failure: 1} = Oban.drain_queue(queue: :messaging)
      assert %{status: "queued"} = Repo.get!(Delivery, id)
      assert Connections.get(c.target, Repo.get!(Delivery, id).connection_id) |> elem(0) == :ok
    end
  end

  describe "manifest (05 §11.4.1)" do
    test "the send hook needs a valid definition; provider is only for it" do
      definition = %{"label" => "Acme", "configSchema" => @schema}

      assert {:ok, m, _, []} =
               manifest([
                 %{
                   "id" => "messaging.provider.send:acme",
                   "options" => %{"provider" => definition}
                 },
                 %{"id" => "messaging.provider.callback:acme", "options" => %{}}
               ])

      assert [%{"options" => %{"provider" => ^definition}}, _] = m["hooks"]

      for {hooks, msg} <- [
            {[%{"id" => "messaging.provider.send:acme"}], "needs its definition"},
            {[%{"id" => "messaging.provider.send:a b", "options" => %{"provider" => definition}}],
             "provider slug"},
            {[%{"id" => "messaging.provider.send:acme", "options" => %{"provider" => %{}}}],
             "label"},
            {[
               %{
                 "id" => "messaging.provider.send:acme",
                 "options" => %{"provider" => %{"label" => "A", "channel" => "sms"}}
               }
             ], "channel"},
            {[%{"id" => "crash.report", "options" => %{"provider" => definition}}],
             "only for messaging.provider.send"},
            {[%{"id" => "messaging.provider.send.background:acme"}], "background"}
          ] do
        assert {:error, [%{"message" => m} | _]} = manifest(hooks)
        assert m =~ msg
      end

      assert {:ok, _, _, [%{"message" => w}]} =
               manifest([%{"id" => "messaging.provider.callback:x", "options" => %{}}])

      assert w =~ "no send handler"
    end
  end

  describe "JS provider" do
    @describetag :workerd

    test "a JS provider sends through net.fetch against FakeESP", c do
      dir = Path.join(System.tmp_dir!(), "ket-msgp-#{System.unique_integer([:positive])}")
      File.mkdir_p!(dir)
      File.chmod!(dir, 0o700)
      on_exit(fn -> File.rm_rf(dir) end)

      {:ok, boot} =
        Ket.Config.from_env(
          Map.merge(
            %{
              "KET_WORKERD_PROCS" => "1",
              "KET_SCRIPTS_SANDBOX_PROCS" => "0",
              "KET_WORKERD_MODE" => "nocgroup"
            },
            Map.take(System.get_env(), ["KET_WORKERD_BIN"])
          )
        )

      # the Runtime starts its own bridge registry
      stop_supervised(BridgeRegistry)
      start_supervised!({Runtime, Keyword.put(boot, :runtime_dir, dir)})
      key = "scv_jsmail:000000000001:00000001"

      Bridge.put_bundle(key, %{
        mainModule: "__ket_main.js",
        modules: %{
          "__ket_main.js" =>
            ~s|import E from "./__ket_runtime.js";\nimport "./script.js";\nexport default E;\n|,
          "__ket_runtime.js" => File.read!(@runtime_js),
          "script.js" => @js
        },
        compatibilityDate: "2026-11-01"
      })

      :ok = wait_ready()

      definition = %{
        "label" => "JS Mail",
        "configSchema" => %{
          "type" => "object",
          "required" => ["apiKey", "base"],
          "properties" => %{
            "apiKey" => %{"type" => "string", "format" => "ket-secret"},
            "base" => %{"type" => "string"}
          }
        }
      }

      c.install.(%{
        "messaging.provider.send:jsmail" => [
          %{
            script: "jsmail",
            script_id: "scr_jsmail",
            priority: 0,
            stable: %{
              deployment_id: "dpl_jsmail",
              version_key: key,
              scv_id: "scv_jsmail",
              capabilities: []
            },
            canary: nil,
            canary_bp: 0,
            provider: definition
          }
        ]
      })

      {:ok, _} = connect(c, "script:jsmail", config(c))
      FakeESP.fail(c.esp, "resend", 500)
      id = deliver(c, "From JS")

      assert %{failure: 1} = Oban.drain_queue(queue: :messaging)
      drain()

      assert %{status: "sent", provider_message_id: "re-2"} = Repo.get!(Delivery, id)
      assert [{"resend", _}, {"resend", req}] = FakeESP.log(c.esp)
      assert req.headers["authorization"] == "Bearer acme-live-key-123"
      assert Jason.decode!(req.body) == %{"to" => "ada@example.com", "subject" => "From JS"}
    end
  end

  defp manifest(hooks), do: Manifest.check(%{"hooks" => hooks})

  defp wait_ready(n \\ 100) do
    cond do
      Runtime.check() == :ok -> :ok
      n == 0 -> flunk("workerd not ready")
      true -> Process.sleep(100) && wait_ready(n - 1)
    end
  end
end
