defmodule Ket.Messaging.TransactionalTest do
  # Transactional sends (roadmap #212, 05 §11.3.1, R-28): the messages.send Op (queue one delivery, category check,
  # vars check, unknown user, no address, idempotency replay and conflict, the dry-run preview behind the agent/MCP
  # confirmation), the bridge op as the script actor and the messaging:send capability mapping. Oban and the app
  # env are node-global: not async.
  use Ket.RepoCase, async: false

  alias Ket.{Actor, Error}
  alias Ket.Messaging.{Delivery, Transactional}
  alias Ket.Ops
  alias Ket.Scripts.Bridge.{Grants, Handlers}
  alias Ket.Scripts.{Capabilities, ElixirHooks, HookCatalog}
  alias Ket.Test.{ConnectorsFixture, FakeESP}

  setup do
    c = ConnectorsFixture.tenancy()
    opts = Ket.Jobs.options(false, Ket.Application.jobs())
    start_supervised!({Oban, Keyword.put(opts, :testing, :manual)})
    esp = FakeESP.start()
    previous = Application.get_env(:ket, Ket.Messaging)
    Application.put_env(:ket, Ket.Messaging, allow_hosts: ["127.0.0.1"])

    known = Ket.ID.derive_user(c.env, :app_user, "u1")
    bare = Ket.ID.derive_user(c.env, :app_user, "no-email")

    # the analytics profile read (no ClickHouse here): u1 has an email, no-email none, anyone else is unknown
    Application.put_env(:ket, Transactional,
      read_profile: fn _env, user, _opts ->
        cond do
          user == known -> {:ok, %{properties: %{"$email" => "u1@example.com", "name" => "Ada"}}}
          user == bare -> {:ok, %{properties: %{}}}
          true -> {:error, Error.new(:not_found, "user not found")}
        end
      end
    )

    on_exit(fn ->
      FakeESP.stop(esp)
      Application.delete_env(:ket, Transactional)

      if previous,
        do: Application.put_env(:ket, Ket.Messaging, previous),
        else: Application.delete_env(:ket, Ket.Messaging)
    end)

    {:ok, _} =
      Ops.run("channels.connect", c.admin, %{
        env_id: c.env,
        provider: "postmark",
        name: "pm",
        config: %{"from" => "app@example.com", "base_url" => FakeESP.url(esp, "postmark")},
        secrets: %{"api_key" => "k"}
      })

    template!(c, "receipt", "transactional")
    template!(c, "promo", "marketing")

    Map.merge(c, %{esp: esp, user: known})
  end

  defp template!(c, key, category) do
    {:ok, _} =
      Ops.run("templates.create", c.admin, %{
        project_id: c.project,
        key: key,
        name: key,
        channel: "email",
        category: category,
        vars_schema: %{"properties" => %{"amount" => %{"type" => "integer"}}},
        content: %{
          "default_locale" => "en",
          "locales" => %{
            "en" => %{
              "subject" => "Receipt for {{ user.props.name }}",
              "html" =>
                "<p>Paid {{ vars.amount }}</p> {{ ket.unsubscribe_url }} {{ ket.postal_address }}"
            }
          }
        }
      })
  end

  defp send(c, actor, attrs),
    do: Ops.run("messages.send", actor, Map.merge(%{env_id: c.env, template: "receipt"}, attrs))

  test "queues one delivery through the pipeline and sends it", c do
    assert {:ok, %{status: "queued", delivery_id: id, replayed: false, preview: nil}} =
             send(c, c.admin, %{app_id: "u1", vars: %{"amount" => 42}})

    d = Repo.get!(Delivery, id)
    assert d.source == "api" and d.category == "transactional" and d.user_id == c.user
    assert d.message["subject"] == "Receipt for Ada"

    Oban.drain_queue(queue: :messaging, with_scheduled: true)
    assert [{"postmark", req}] = FakeESP.log(c.esp)
    body = Jason.decode!(req.body)
    assert body["To"] =~ "u1@example.com" and body["HtmlBody"] =~ "Paid 42"
  end

  test "marketing templates, bad vars and unknown users are refused; no address is suppressed",
       c do
    assert {:error, %{code: :invalid_input, details: %{reason: "category"}}} =
             send(c, c.admin, %{template: "promo", app_id: "u1"})

    assert {:error, %{code: :invalid_input, details: %{field: "vars"}}} =
             send(c, c.admin, %{app_id: "u1", vars: %{"amount" => "x"}})

    assert {:error, %{code: :not_found}} = send(c, c.admin, %{app_id: "nobody"})
    assert {:error, %{code: :invalid_input}} = send(c, c.admin, %{})
    assert {:error, %{code: :not_found}} = send(c, c.admin, %{template: "nope", app_id: "u1"})

    assert {:ok, %{status: "suppressed", reason: "no_address"}} =
             send(c, c.admin, %{app_id: "no-email"})

    assert Repo.aggregate(Delivery, :count) == 1
  end

  test "the same key replays, different arguments conflict, a refused call frees the key", c do
    args = %{app_id: "u1", vars: %{"amount" => 1}, idempotency_key: "order-1"}
    assert {:ok, %{delivery_id: id, replayed: false}} = send(c, c.admin, args)
    assert {:ok, %{delivery_id: ^id, replayed: true}} = send(c, c.admin, args)

    assert {:error, %{code: :conflict}} =
             send(c, c.admin, %{args | vars: %{"amount" => 2}})

    assert Repo.aggregate(Delivery, :count) == 1

    # refused (bad vars): not kept, so the corrected call runs
    bad = %{args | idempotency_key: "order-2", vars: %{"amount" => "x"}}
    assert {:error, %{code: :invalid_input}} = send(c, c.admin, bad)

    assert {:ok, %{replayed: false}} =
             send(c, c.admin, %{bad | vars: %{"amount" => 2}})
  end

  test "agents and MCP need a confirmation; the dry run shows the rendered message", c do
    agent = %Actor{kind: :agent, id: nil, org_id: c.org, on_behalf_of: c.member}
    mcp = %Actor{kind: :mcp, id: nil, org_id: c.org, on_behalf_of: c.member}
    args = %{app_id: "u1", vars: %{"amount" => 7}}

    for actor <- [agent, mcp],
        do: assert({:error, %{code: :confirmation_required}} = send(c, actor, args))

    assert {:ok, %{status: "dry_run", delivery_id: nil, preview: p}} =
             send(c, agent, Map.put(args, :dry_run, true))

    assert %{channel: "email", subject: "Receipt for Ada", version: 1} = p
    assert p.html =~ "Paid 7"
    assert Repo.aggregate(Delivery, :count) == 0

    # a secret key never needs one
    key = %Actor{kind: :api_key, id: "key_x", org_id: c.org, key_kind: :sk, env_ids: [c.env]}
    assert {:ok, %{status: "queued"}} = send(c, key, args)
  end

  test "bridge op messages.send runs as the script actor (source script)", c do
    call = %{
      inv: "inv_1",
      scv_id: "scv_1",
      org_id: c.org,
      project_id: c.project,
      env_id: c.env,
      capabilities: ["messaging:send"]
    }

    args = %{"template" => "receipt", "user" => %{"app_id" => "u1"}, "idem" => "inv_1:h:1"}
    assert {:ok, %{status: "queued", delivery_id: id}} = Handlers.messages_send(call, args)
    assert Repo.get!(Delivery, id).source == "script"
    assert {:ok, %{delivery_id: ^id, replayed: true}} = Handlers.messages_send(call, args)

    assert {:error, %{code: :forbidden}} =
             Handlers.messages_send(%{call | capabilities: ["messaging:write"]}, args)

    assert {:error, %{code: :invalid_input}} =
             Handlers.messages_send(call, %{"template" => "receipt", "user" => 5})
  end

  test "journeys and messaging capabilities map to messaging:send" do
    assert Capabilities.grants(%{"messaging" => true}) == ["messaging:send"]
    assert Capabilities.grants(%{"journeys" => true}) == ["messaging:send"]
    assert "messaging:send" in Capabilities.grants(%{"all" => true})
    assert {:ok, %{"messaging" => true}} = Capabilities.validate(%{"messaging" => true})

    assert ElixirHooks.caps_map(["messaging:send"]) ==
             {:ok, %{"journeys" => true, "messaging" => true}}

    assert Grants.check(%{grants: %{"messaging" => true}}, "messages.send", %{}) == :ok

    assert {:error, :forbidden_capability, _, %{capability: "messaging: true"}} =
             Grants.check(%{grants: %{"journeys" => true}}, "messages.send", %{})

    for id <- ["messaging.beforeSend", "messaging.beforeSend.background"] do
      {:ok, %{family: fam, variant: v}} = HookCatalog.parse_id(id)
      {:ok, f} = HookCatalog.family(fam)
      refute "messages.send" in f.ops_allowed[v]
    end

    {:ok, f} = HookCatalog.family("schedules.cron")
    assert "messages.send" in f.ops_allowed.sync
  end
end
