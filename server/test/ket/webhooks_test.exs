defmodule Ket.WebhooksTest do
  # Oban (named Oban), the app env allowlist and the computed cache are node-global: not async
  use Ket.RepoCase, async: false

  import ExUnit.CaptureLog

  alias Ket.{Actor, Computed, Egress, Error, Ops, Tenancy, Webhooks}
  alias Ket.Ops.Webhooks.{Create, Preview}
  alias Ket.Tenancy.{Member, Membership}
  alias Ket.Webhooks.{Deliver, Delivery, Dispatch, Endpoint}
  alias Ket.Webhooks.Maintenance
  alias Oban.Job

  defmodule Receiver do
    @moduledoc false
    @behaviour Plug

    @impl true
    def init(opts), do: opts

    # answers with the next status of the script (then 200), and reports every request to the test
    @impl true
    def call(conn, %{test: test, script: script}) do
      {:ok, body, conn} = Plug.Conn.read_body(conn)

      status =
        Agent.get_and_update(script, fn
          [s | rest] -> {s, rest}
          [] -> {200, []}
        end)

      send(test, {:hook, Map.new(conn.req_headers), body})

      case status do
        {:sleep, ms} ->
          Process.sleep(ms)
          Plug.Conn.send_resp(conn, 200, "late")

        status when status in 300..399 ->
          conn
          |> Plug.Conn.put_resp_header("location", "/hook")
          |> Plug.Conn.send_resp(status, "moved")

        status ->
          Plug.Conn.send_resp(conn, status, "status #{status}")
      end
    end
  end

  setup do
    {:ok, org} = Tenancy.create_org(%{slug: "acme", name: "Acme"})
    {:ok, prj} = Tenancy.create_project(%{org_id: org.id, slug: "app", name: "App"})

    {:ok, env} =
      Tenancy.create_environment(%{
        project_id: prj.id,
        slug: "prod",
        name: "P",
        kind: :production
      })

    {:ok, other} =
      Tenancy.create_environment(%{
        project_id: prj.id,
        slug: "dev",
        name: "D",
        kind: :development
      })

    mem = Repo.insert!(%Member{email: "a@b.c"})
    Repo.insert!(%Membership{org_id: org.id, member_id: mem.id, role: "admin"})
    admin = %Actor{kind: :member, id: mem.id, org_id: org.id}

    opts = Ket.Jobs.options(false, Ket.Application.jobs())
    start_supervised!({Oban, Keyword.put(opts, :testing, :manual)})

    script = start_supervised!({Agent, fn -> [] end})

    bandit =
      start_supervised!(
        {Bandit,
         plug: {Receiver, %{test: self(), script: script}},
         port: 0,
         ip: :loopback,
         startup_log: false}
      )

    {:ok, {_, port}} = ThousandIsland.listener_info(bandit)

    previous = Application.get_env(:ket, Webhooks)
    Application.put_env(:ket, Webhooks, allow_hosts: ["127.0.0.1"])
    on_exit(fn -> restore_env(previous) end)

    {:ok, _} = Computed.define(prj.id, %{key: "price", webhook: true})

    %{
      org: org,
      prj: prj,
      env: env.id,
      other: other.id,
      admin: admin,
      url: "http://127.0.0.1:#{port}/hook",
      port: port,
      script: script
    }
  end

  defp restore_env(nil), do: Application.delete_env(:ket, Webhooks)
  defp restore_env(value), do: Application.put_env(:ket, Webhooks, value)

  @writer %Actor{kind: :script, id: "scv_test"}

  defp create(c, params) do
    {:ok, e} =
      Ops.run(
        "webhooks.create",
        c.admin,
        Map.merge(
          %{org_id: c.org.id, env_id: c.env, url: c.url, events: ["computed.updated"]},
          params
        )
      )

    e
  end

  defp drain, do: Oban.drain_queue(queue: :webhooks, with_scheduled: true, with_recursion: true)

  defp jobs(worker),
    do: Repo.all(from j in Job, where: j.worker == ^inspect(worker), order_by: j.id)

  defp failed_delivery(e, at),
    do:
      Repo.insert!(%Delivery{
        endpoint_id: e.id,
        event_id: "evt_#{System.unique_integer([:positive])}",
        type: "computed.updated",
        body: "{}",
        status: :failed,
        attempts: 8,
        error: "http 500",
        last_attempt_at: at
      })

  defp deliveries, do: Repo.all(from d in Delivery, order_by: d.inserted_at)

  # Standard Webhooks verification, written from the spec (not with Ket.Webhooks.sign/4)
  defp verify!(headers, body, "whsec_" <> b64) do
    id = headers["webhook-id"]
    ts = headers["webhook-timestamp"]

    expected =
      Base.encode64(:crypto.mac(:hmac, :sha256, Base.decode64!(b64), "#{id}.#{ts}.#{body}"))

    signatures = for "v1," <> sig <- String.split(headers["webhook-signature"], " "), do: sig
    assert expected in signatures
    assert abs(String.to_integer(ts) - System.os_time(:second)) < 60
  end

  describe "computed.updated" do
    test "a webhook key's write is delivered, signed per Standard Webhooks", c do
      e = create(c, %{})
      assert "whsec_" <> _ = e.secret

      {:ok, %{version: 1}} = Computed.put(@writer, c.env, "price", %{"eur" => 9})
      assert %{success: 2} = drain()

      assert_receive {:hook, headers, body}
      verify!(headers, body, e.secret)
      assert headers["content-type"] == "application/json"
      assert headers["user-agent"] == "Ket-Webhooks/1"
      assert "wdl_" <> _ = headers["webhook-id"]

      assert %{
               "id" => id,
               "type" => "computed.updated",
               "api_version" => "v1",
               "org_id" => org_id,
               "project_id" => prj_id,
               "env_id" => env_id,
               "actor" => %{"kind" => "script", "id" => "scv_test"},
               "data" => %{
                 "object" => %{
                   "key" => "price",
                   "scope" => "global",
                   "user_id" => nil,
                   "version" => 1,
                   "etag" => ~s("1"),
                   "deleted" => false,
                   "value" => %{"eur" => 9}
                 }
               }
             } = Jason.decode!(body)

      assert {id, org_id, prj_id, env_id} == {headers["webhook-id"], c.org.id, c.prj.id, c.env}

      assert {:ok, %{deliveries: [%{status: :succeeded, attempts: 1, response_status: 200}]}} =
               Ops.run("webhooks.deliveries", c.admin, %{
                 org_id: c.org.id,
                 env_id: c.env,
                 id: e.id
               })
    end

    test "deletes are delivered without a value; large values are left out", c do
      create(c, %{})
      big = String.duplicate("x", 17 * 1024)
      {:ok, _} = Computed.put(@writer, c.env, "price", big)
      drain()
      assert_receive {:hook, _, body}
      object = Jason.decode!(body)["data"]["object"]
      refute Map.has_key?(object, "value")

      {:ok, true} = Computed.delete(@writer, c.env, "price")
      drain()
      assert_receive {:hook, _, body}
      assert %{"deleted" => true, "version" => 2} = object = Jason.decode!(body)["data"]["object"]
      refute Map.has_key?(object, "value")
    end

    test "the job commits with the write (durable without PubSub or a running queue)", c do
      create(c, %{})
      {:ok, _} = Computed.put(@writer, c.env, "price", 1)

      # nothing has run the queue, yet the job is in the app DB: a node restart cannot lose it
      assert [%Job{state: "scheduled", args: %{"type" => "computed.updated", "env_id" => env}}] =
               jobs(Dispatch)

      assert env == c.env

      # a write that rolls back leaves no job
      {:error, :rollback} =
        Repo.transact_write(fn ->
          {:ok, _} = Computed.put(@writer, c.env, "price", 2)
          {:error, :rollback}
        end)

      assert [%Job{args: %{"object" => %{"value" => 1}}}] = jobs(Dispatch)
    end

    test "writes within a second coalesce into one event with the latest version", c do
      create(c, %{})
      for v <- 1..3, do: {:ok, _} = Computed.put(@writer, c.env, "price", v)

      assert [%Job{args: %{"object" => %{"version" => 3, "value" => 3}}}] = jobs(Dispatch)
      drain()
      assert_receive {:hook, _, body}
      assert %{"version" => 3} = Jason.decode!(body)["data"]["object"]
      refute_receive {:hook, _, _}
    end

    test "no delivery for keys without webhook, other environments or unsubscribed endpoints",
         c do
      {:ok, _} = Computed.define(c.prj.id, %{key: "quiet"})
      create(c, %{})
      create(c, %{org_id: c.org.id, env_id: c.other})

      {:ok, _} = Computed.put(@writer, c.env, "quiet", 1)
      assert jobs(Dispatch) == []

      {:ok, _} = Computed.put(@writer, c.other, "price", 1)
      drain()
      assert_receive {:hook, _, body}
      assert Jason.decode!(body)["env_id"] == c.other
      refute_receive {:hook, _, _}

      assert {:error, %Error{code: :invalid_input}} =
               Ops.run("webhooks.create", c.admin, %{
                 org_id: c.org.id,
                 env_id: c.env,
                 url: c.url,
                 events: ["flag.created"]
               })
    end

    test "org-level endpoints receive computed.updated of every environment", c do
      {:ok, org_e} =
        Ops.run("webhooks.create", c.admin, %{
          org_id: c.org.id,
          url: c.url,
          events: ["computed.updated"]
        })

      assert org_e.env_id == nil
      {:ok, _} = Computed.put(@writer, c.other, "price", 1)
      drain()
      assert_receive {:hook, headers, body}
      verify!(headers, body, org_e.secret)

      assert {:ok, %{endpoints: [%{id: id}]}} =
               Ops.run("webhooks.list", c.admin, %{org_id: c.org.id})

      assert id == org_e.id

      assert {:ok, %{endpoints: []}} =
               Ops.run("webhooks.list", c.admin, %{org_id: c.org.id, env_id: c.env})
    end
  end

  describe "delivery" do
    test "retries on the 08 §3.3 schedule, then succeeds with the same webhook-id", c do
      e = create(c, %{})
      Agent.update(c.script, fn _ -> [500, 503] end)
      {:ok, _} = Computed.put(@writer, c.env, "price", 1)
      drain()

      assert_receive {:hook, %{"webhook-id" => id}, _}
      assert_receive {:hook, %{"webhook-id" => ^id}, _}
      assert_receive {:hook, %{"webhook-id" => ^id} = headers, body}
      verify!(headers, body, e.secret)

      assert [%Delivery{status: :succeeded, attempts: 3, response_status: 200, error: nil}] =
               deliveries()

      assert [%Job{state: "completed", attempt: 3, errors: [_, _]}] = jobs(Deliver)

      assert Deliver.schedule() == [5, 300, 1_800, 7_200, 18_000, 36_000, 36_000]

      assert for(n <- 1..7, do: Deliver.backoff(%Job{attempt: n})) == Deliver.schedule()
      assert Deliver.__opts__()[:max_attempts] == 8
    end

    test "a delivery failing every attempt ends failed", c do
      create(c, %{})
      Agent.update(c.script, fn _ -> List.duplicate(500, 20) end)
      {:ok, _} = Computed.put(@writer, c.env, "price", 1)
      drain()

      for _ <- 1..8, do: assert_receive({:hook, _, _})
      refute_receive {:hook, _, _}

      assert [%Delivery{status: :failed, attempts: 8, response_status: 500, error: "http 500"}] =
               deliveries()

      assert [%Job{state: "discarded"}] = jobs(Deliver)
    end

    test "an endpoint failing for 5 days is disabled and gets nothing more", c do
      e = create(c, %{})
      six_days_ago = DateTime.add(DateTime.utc_now(), -6, :day)

      Repo.update_all(from(x in Endpoint, where: x.id == ^e.id),
        set: [failing_since: six_days_ago]
      )

      # ... and still failing an hour ago
      failed_delivery(e, DateTime.add(DateTime.utc_now(), -1, :hour))

      Agent.update(c.script, fn _ -> [500] end)

      {:ok, _} = Computed.put(@writer, c.env, "price", 1)
      drain()
      assert_receive {:hook, _, _}
      refute_receive {:hook, _, _}

      assert {:ok, %{enabled: false, disabled_reason: "failing for 5 days"}} =
               Ops.run("webhooks.get", c.admin, %{org_id: c.org.id, env_id: c.env, id: e.id})

      assert [_earlier, %Delivery{status: :failed, attempts: 1}] = deliveries()
      assert [%Job{state: "cancelled"}] = jobs(Deliver)

      {:ok, _} = Computed.put(@writer, c.env, "price", 2)
      drain()
      refute_receive {:hook, _, _}

      # re-enabling clears the failure state
      assert {:ok, %{enabled: true, disabled_reason: nil}} =
               Ops.run("webhooks.update", c.admin, %{
                 org_id: c.org.id,
                 env_id: c.env,
                 id: e.id,
                 enabled: true
               })

      assert Repo.get!(Endpoint, e.id).failing_since == nil
    end

    test "a failure after a day without failures restarts the streak", c do
      e = create(c, %{})
      six_days_ago = DateTime.add(DateTime.utc_now(), -6, :day)

      Repo.update_all(from(x in Endpoint, where: x.id == ^e.id),
        set: [failing_since: six_days_ago]
      )

      # failed 6 days ago, idle since
      failed_delivery(e, six_days_ago)
      Agent.update(c.script, fn _ -> [500] end)
      {:ok, _} = Computed.put(@writer, c.env, "price", 1)
      [job] = jobs(Dispatch)
      Oban.Testing.perform_job(Dispatch, job.args, repo: Repo.impl())
      [deliver] = jobs(Deliver)
      assert {:error, "http 500"} = Deliver.perform(%{deliver | attempt: 1})

      assert %Endpoint{enabled: true, failing_since: since} = Repo.get!(Endpoint, e.id)
      assert DateTime.diff(DateTime.utc_now(), since, :minute) < 1
    end

    test "an attempt that outlives its bound is recorded, the last one as failed", c do
      previous = Application.get_env(:ket, Webhooks)
      Application.put_env(:ket, Webhooks, Keyword.put(previous, :attempt_timeout, 100))
      create(c, %{})
      Agent.update(c.script, fn _ -> [{:sleep, 2_000}] end)
      {:ok, _} = Computed.put(@writer, c.env, "price", 1)
      [job] = jobs(Dispatch)
      Oban.Testing.perform_job(Dispatch, job.args, repo: Repo.impl())
      [deliver] = jobs(Deliver)

      assert {:error, "timeout"} = Deliver.perform(%{deliver | attempt: 8, max_attempts: 8})
      assert [%Delivery{status: :failed, attempts: 8, error: "timeout"}] = deliveries()
    end

    test "a redirect is a failure and is not followed", c do
      create(c, %{})
      Agent.update(c.script, fn _ -> [302] end)
      {:ok, _} = Computed.put(@writer, c.env, "price", 1)
      [job] = jobs(Dispatch)
      Oban.Testing.perform_job(Dispatch, job.args, repo: Repo.impl())
      [deliver] = jobs(Deliver)

      assert {:error, "http 302"} = Deliver.perform(%{deliver | attempt: 1})
      assert_receive {:hook, _, _}
      refute_receive {:hook, _, _}
      assert [%Delivery{status: :pending, response_status: 302}] = deliveries()
    end

    test "a success resets the failure streak", c do
      e = create(c, %{})
      Agent.update(c.script, fn _ -> [500] end)
      {:ok, _} = Computed.put(@writer, c.env, "price", 1)
      [job] = jobs(Dispatch)
      Oban.Testing.perform_job(Dispatch, job.args, repo: Repo.impl())
      [deliver] = jobs(Deliver)
      assert {:error, "http 500"} = Deliver.perform(%{deliver | attempt: 1})
      assert %DateTime{} = Repo.get!(Endpoint, e.id).failing_since
      assert :ok = Deliver.perform(%{deliver | attempt: 2})
      assert Repo.get!(Endpoint, e.id).failing_since == nil
    end

    test "private, loopback and metadata targets are refused without a retry", c do
      for url <- [
            "http://10.1.2.3:9/hook",
            "http://169.254.169.254/latest/meta-data",
            "http://localhost:#{c.port}/hook"
          ] do
        create(c, %{url: url})
      end

      {:ok, _} = Computed.put(@writer, c.env, "price", 1)
      drain()
      refute_receive {:hook, _, _}

      errors = deliveries() |> Enum.map(&{&1.status, &1.error}) |> Enum.sort()

      assert errors == [
               {:failed, "egress blocked: link_local address"},
               {:failed, "egress blocked: loopback address"},
               {:failed, "egress blocked: private address"}
             ]

      assert Enum.all?(jobs(Deliver), &(&1.state == "cancelled" and &1.attempt == 1))
    end

    test "webhooks.test queues a signed webhook.test delivery", c do
      e = create(c, %{})

      assert {:ok, %{status: :pending, type: "webhook.test", id: id}} =
               Ops.run("webhooks.test", c.admin, %{org_id: c.org.id, env_id: c.env, id: e.id})

      drain()
      assert_receive {:hook, %{"webhook-id" => ^id} = headers, body}
      verify!(headers, body, e.secret)

      assert %{"type" => "webhook.test", "data" => %{"object" => %{"endpoint_id" => eid}}} =
               Jason.decode!(body)

      assert eid == e.id
    end
  end

  describe "endpoints" do
    test "the secret is shown once and never logged, audited or stored in jobs", c do
      # prod logs at :info (config/prod.exs: Ecto's :debug query log prints params, secrets included)
      previous = Logger.level()
      Logger.configure(level: :info)
      on_exit(fn -> Logger.configure(level: previous) end)

      log =
        capture_log([level: :info], fn ->
          e = create(c, %{})
          send(self(), {:secret, e.secret, e.id})
          Agent.update(c.script, fn _ -> [500] end)
          {:ok, _} = Computed.put(@writer, c.env, "price", 1)
          drain()
        end)

      assert_receive {:secret, secret, id}
      refute log =~ secret
      refute log =~ String.replace_prefix(secret, "whsec_", "")

      assert {:ok, got} =
               Ops.run("webhooks.get", c.admin, %{org_id: c.org.id, env_id: c.env, id: id})

      refute Map.has_key?(got, :secret)

      assert {:ok, %{endpoints: [listed]}} =
               Ops.run("webhooks.list", c.admin, %{org_id: c.org.id, env_id: c.env})

      refute Map.has_key?(listed, :secret)
      refute inspect(Repo.get!(Endpoint, id)) =~ secret

      stored = inspect({Repo.all(Ket.Audit.Entry), Repo.all(Job), deliveries()})
      refute stored =~ secret
    end

    test "a provided secret must be whsec_ base64; models cannot pass one", c do
      secret = "whsec_" <> Base.encode64(:crypto.strong_rand_bytes(32))
      assert create(c, %{secret: secret}).secret == secret

      assert {:error, %Error{details: %{reason: "invalid_secret"}}} =
               Ops.run("webhooks.create", c.admin, %{
                 org_id: c.org.id,
                 env_id: c.env,
                 url: c.url,
                 events: ["computed.updated"],
                 secret: "plain"
               })

      mcp = %Actor{kind: :mcp, id: "key_x", org_id: c.org.id, on_behalf_of: c.admin.id}

      # the plaintext secret never reaches a model: models may create endpoints, never pass or see a secret
      assert {:ok, %{exposure: [:rest, :mcp, :agent]}} = Ops.fetch("webhooks.create")

      assert {:ok, out, _} =
               Create.run(
                 mcp,
                 %Create.Input{
                   org_id: c.org.id,
                   env_id: c.env,
                   url: c.url,
                   events: ["computed.updated"]
                 },
                 target: %{org_id: c.org.id, env_id: c.env}
               )

      refute Map.has_key?(out, :secret)

      assert {:error, %Error{code: :input_required}} =
               Ops.run("webhooks.create", mcp, %{
                 org_id: c.org.id,
                 env_id: c.env,
                 url: c.url,
                 events: ["computed.updated"],
                 secret: secret
               })

      # egress: a model's create waits for a human approval (07 §4.7), it is no longer refused outright
      assert {:error, %Error{code: :confirmation_required}} =
               Ops.run("webhooks.create", mcp, %{
                 org_id: c.org.id,
                 env_id: c.other,
                 url: c.url,
                 events: ["computed.updated"]
               })
    end

    test "CRUD, scoping and permissions", c do
      e = create(c, %{description: "billing"})

      assert {:ok, %{url: "https://example.com/x"}} =
               Ops.run("webhooks.update", c.admin, %{
                 org_id: c.org.id,
                 env_id: c.env,
                 id: e.id,
                 url: "https://example.com/x"
               })

      assert {:error, %Error{code: :invalid_input}} =
               Ops.run("webhooks.update", c.admin, %{
                 org_id: c.org.id,
                 env_id: c.env,
                 id: e.id,
                 url: "ftp://x"
               })

      # an endpoint is only reachable through its own environment
      assert {:error, %Error{code: :not_found}} =
               Ops.run("webhooks.get", c.admin, %{org_id: c.org.id, env_id: c.other, id: e.id})

      assert {:error, %Error{code: :invalid_input}} = Ops.run("webhooks.list", c.admin, %{})

      # env_id must belong to org_id
      {:ok, org2} = Tenancy.create_org(%{slug: "other", name: "Other"})

      assert {:error, %Error{code: :not_found}} =
               Ops.run("webhooks.list", c.admin, %{org_id: org2.id, env_id: c.env})

      reader = %Actor{
        kind: :script,
        id: "scv_x",
        org_id: c.org.id,
        scopes: ["pipelines:read"],
        env_ids: [c.env]
      }

      assert {:ok, %{endpoints: [_]}} =
               Ops.run("webhooks.list", reader, %{org_id: c.org.id, env_id: c.env})

      assert {:error, %Error{code: :forbidden}} =
               Ops.run("webhooks.delete", reader, %{org_id: c.org.id, env_id: c.env, id: e.id})

      assert {:ok, _} =
               Ops.run("webhooks.delete", c.admin, %{org_id: c.org.id, env_id: c.env, id: e.id})

      assert {:ok, %{endpoints: []}} =
               Ops.run("webhooks.list", c.admin, %{org_id: c.org.id, env_id: c.env})

      assert ~w(webhooks.create webhooks.delete webhooks.update) ==
               Repo.all(from a in Ket.Audit.Entry, select: a.op, distinct: true, order_by: a.op)
    end
  end

  defp org_endpoint(c, events) do
    {:ok, e} =
      Ops.run("webhooks.create", c.admin, %{org_id: c.org.id, url: c.url, events: events})

    e
  end

  describe "org events (OD-84)" do
    test "environments.create sends environment.created to org-level endpoints only", c do
      org_e = org_endpoint(c, ["environment.created"])
      _env_e = create(c, %{})

      assert {:ok, env} =
               Ops.run("environments.create", c.admin, %{
                 project_id: c.prj.id,
                 slug: "qa",
                 name: "QA",
                 kind: "staging"
               })

      drain()
      assert_receive {:hook, headers, body}
      verify!(headers, body, org_e.secret)

      assert %{
               "type" => "environment.created",
               "org_id" => org_id,
               "project_id" => nil,
               "env_id" => nil,
               "actor" => %{"kind" => "member"},
               "data" => %{"object" => %{"id" => env_id, "slug" => "qa", "kind" => "staging"}}
             } = Jason.decode!(body)

      assert {org_id, env_id} == {c.org.id, env.id}
      # the environment endpoint (computed.updated) got nothing
      refute_receive {:hook, _, _}
    end

    test "an environment endpoint cannot subscribe to org events", c do
      assert {:error, %Error{code: :invalid_input}} =
               Ops.run("webhooks.create", c.admin, %{
                 org_id: c.org.id,
                 env_id: c.env,
                 url: c.url,
                 events: ["member.added"]
               })

      e = create(c, %{})

      assert {:error, %Error{code: :invalid_input}} =
               Ops.run("webhooks.update", c.admin, %{
                 org_id: c.org.id,
                 env_id: c.env,
                 id: e.id,
                 events: ["project.created"]
               })

      assert {:ok, %{event_types: types}} =
               Ops.run("webhooks.event_types", c.admin, %{org_id: c.org.id, env_id: c.env})

      assert %{scope: "org", subscribable: false} =
               Enum.find(types, &(&1.type == "member.added"))
    end

    test "enqueue_org carries data.changes; unsubscribed and other orgs' endpoints get nothing",
         c do
      org_e = org_endpoint(c, ["member.role_changed"])
      _other_type = org_endpoint(c, ["member.added"])
      {:ok, other_org} = Tenancy.create_org(%{slug: "other", name: "Other"})

      object = %{member_id: "mem_01h455vb4pex5vsknk084sn02q", role: "developer", project_id: nil}

      Repo.transact_write(fn ->
        :ok =
          Webhooks.enqueue_org("member.role_changed", c.org.id, c.admin, object,
            changes: %{role: ["viewer", "developer"]}
          )

        :ok = Webhooks.enqueue_org("member.role_changed", other_org.id, c.admin, object)
        {:ok, :ok}
      end)

      drain()
      assert_receive {:hook, headers, body}
      verify!(headers, body, org_e.secret)

      assert %{
               "type" => "member.role_changed",
               "env_id" => nil,
               "data" => %{
                 "object" => %{"role" => "developer"},
                 "changes" => %{"role" => ["viewer", "developer"]}
               }
             } = Jason.decode!(body)

      refute_receive {:hook, _, _}
    end

    test "webhooks.preview renders an org event for an org-level endpoint", c do
      org_e = org_endpoint(c, ["project.created"])

      assert {:ok, %{body: body, subscribed: true}} =
               Ops.run("webhooks.preview", c.admin, %{
                 org_id: c.org.id,
                 id: org_e.id,
                 type: "project.created"
               })

      assert %{"project_id" => nil, "data" => %{"object" => %{"slug" => "app"}}} =
               Jason.decode!(body)
    end
  end

  describe "secret rotation" do
    test "webhooks.rotate_secret: new secret once, both signatures for 24 h, nothing secret audited",
         c do
      e = create(c, %{})
      params = %{org_id: c.org.id, env_id: c.env, id: e.id}

      assert {:ok, %{secret: "whsec_" <> _ = new, previous_secret_valid_until: %DateTime{}} = out} =
               Ops.run("webhooks.rotate_secret", c.admin, params)

      assert new != e.secret

      assert {:ok, got} = Ops.run("webhooks.get", c.admin, params)
      refute Map.has_key?(got, :secret)
      assert got.previous_secret_valid_until == out.previous_secret_valid_until

      {:ok, _} = Computed.put(@writer, c.env, "price", 3)
      drain()
      assert_receive {:hook, headers, body}
      assert [_, _] = String.split(headers["webhook-signature"], " ")
      # receivers on the old and on the new secret both accept it
      verify!(headers, body, e.secret)
      verify!(headers, body, new)

      audit = Repo.all(from a in Ket.Audit.Entry, where: a.op == "webhooks.rotate_secret")
      assert [row] = audit
      refute inspect(row) =~ new
      refute inspect(row) =~ e.secret

      assert {:error, %Error{code: :invalid_input}} =
               Ops.run("webhooks.rotate_secret", c.admin, Map.put(params, :secret, "nope"))
    end

    test "after 24 h only the new secret signs", c do
      e = create(c, %{})
      {:ok, rotated} = Webhooks.rotate_secret(%{org_id: c.org.id, env_id: c.env}, e.id)

      rotated
      |> Ecto.Changeset.change(previous_expires_at: DateTime.add(DateTime.utc_now(), -1))
      |> Repo.update!()

      {:ok, _} = Computed.put(@writer, c.env, "price", 4)
      drain()
      assert_receive {:hook, headers, body}
      assert [_] = String.split(headers["webhook-signature"], " ")
      verify!(headers, body, rotated.secret)
    end

    test "a rotation racing another (stale read) gets a conflict and stores nothing", c do
      e = create(c, %{})
      target = %{org_id: c.org.id, env_id: c.env}
      {:ok, e} = Webhooks.get_endpoint(target, e.id)
      {:ok, won} = Webhooks.rotate_secret(target, e.id)

      # the loser read `e` before the winner wrote
      assert {:error, %Error{code: :conflict}} =
               Webhooks.swap_secret(e, Webhooks.generate_secret())

      assert {:ok, %{secret: secret, previous_secret: previous}} =
               Webhooks.get_endpoint(target, e.id)

      assert {secret, previous} == {won.secret, e.secret}
    end

    test "maintenance nulls a previous secret past its window", c do
      e = create(c, %{})
      {:ok, rotated} = Webhooks.rotate_secret(%{org_id: c.org.id, env_id: c.env}, e.id)
      now = DateTime.utc_now()

      assert %{retired: 0} = Maintenance.run(now)
      assert %{retired: 1} = Maintenance.run(DateTime.add(rotated.previous_expires_at, 1))

      assert %{previous_secret: nil, previous_expires_at: nil, secret: secret} =
               Repo.get!(Ket.Webhooks.Endpoint, e.id)

      assert secret == rotated.secret
    end
  end

  describe "egress guard" do
    test "address classes" do
      assert Egress.blocked({127, 0, 0, 1}, true) == :loopback
      assert Egress.blocked({0, 0, 0, 0}, true) == :loopback
      assert Egress.blocked({169, 254, 169, 254}, true) == :link_local
      assert Egress.blocked({224, 0, 0, 1}, true) == :reserved
      assert Egress.blocked({10, 0, 0, 1}, false) == :private
      assert Egress.blocked({172, 20, 0, 1}, false) == :private
      assert Egress.blocked({192, 168, 1, 1}, false) == :private
      assert Egress.blocked({100, 64, 0, 1}, false) == :private
      assert Egress.blocked({10, 0, 0, 1}, true) == nil
      assert Egress.blocked({8, 8, 8, 8}, false) == nil
      assert Egress.blocked({0, 0, 0, 0, 0, 0, 0, 1}, true) == :loopback
      assert Egress.blocked({0xFE80, 0, 0, 0, 0, 0, 0, 1}, true) == :link_local
      assert Egress.blocked({0xFD00, 0xEC2, 0, 0, 0, 0, 0, 0x254}, true) == :link_local
      assert Egress.blocked({0xFD12, 0, 0, 0, 0, 0, 0, 1}, false) == :private
      # IPv4-mapped IPv6 is judged as IPv4
      assert Egress.blocked({0, 0, 0, 0, 0, 0xFFFF, 0x7F00, 1}, true) == :loopback
      assert Egress.blocked({0x2606, 0x4700, 0, 0, 0, 0, 0, 0x1111}, false) == nil
      # IPv4 embedded in NAT64, 6to4 and IPv4-compatible addresses
      assert Egress.blocked({0x64, 0xFF9B, 0, 0, 0, 0, 0xA9FE, 0xA9FE}, true) == :link_local
      assert Egress.blocked({0x64, 0xFF9B, 0, 0, 0, 0, 0x0808, 0x0808}, false) == nil
      assert Egress.blocked({0x2002, 0x7F00, 1, 0, 0, 0, 0, 1}, true) == :loopback
      assert Egress.blocked({0x2002, 0x0A00, 1, 0, 0, 0, 0, 1}, false) == :private
      assert Egress.blocked({0, 0, 0, 0, 0, 0, 0xA9FE, 0xA9FE}, true) == :link_local
      assert Egress.blocked({0x64, 0xFF9B, 1, 0, 0, 0, 0, 1}, true) == :reserved
      assert Egress.blocked({0xFEC0, 0, 0, 0, 0, 0, 0, 1}, false) == :private
      # IANA special-purpose IPv4 and the Azure metadata address, private network allowed or not
      for ip <- [
            {192, 0, 0, 8},
            {192, 0, 2, 1},
            {198, 18, 0, 1},
            {198, 51, 100, 1},
            {203, 0, 113, 1}
          ] do
        assert Egress.blocked(ip, true) == :reserved, inspect(ip)
      end

      assert Egress.blocked({168, 63, 129, 16}, true) == :link_local
    end

    test "the response body read is bounded", c do
      Agent.update(c.script, fn _ -> [200] end)

      assert {:ok, %{status: 200, body: "stat"}} =
               Egress.request("POST", c.url, [], "{}", max_body: 4, allow_hosts: ["127.0.0.1"])

      assert {:error, {:blocked, :loopback}} = Egress.request("POST", c.url, [], "{}")
      # a hostname is judged by what it resolves to; an IPv6 literal URL is guarded too
      assert {:error, {:blocked, :loopback}} =
               Egress.request("POST", "http://localhost:#{c.port}/hook", [], "{}")

      assert {:error, {:blocked, :loopback}} =
               Egress.request("POST", "http://[::1]:#{c.port}/hook", [], "{}")

      assert {:error, :invalid_url} = Egress.request("POST", "file:///etc/passwd", [], "")
    end
  end

  describe "operations" do
    test "webhooks.redeliver sends a stored delivery again with the same webhook-id", c do
      e = create(c, %{})
      {:ok, _} = Computed.put(@writer, c.env, "price", 1)
      drain()
      assert_receive {:hook, %{"webhook-id" => id}, body}
      [%Delivery{status: :succeeded} = d] = deliveries()

      params = %{org_id: c.org.id, env_id: c.env, id: e.id, delivery_id: d.id}

      assert {:ok, %{status: :pending, attempts: 0, id: ^id}} =
               Ops.run("webhooks.redeliver", c.admin, params)

      drain()
      assert_receive {:hook, %{"webhook-id" => ^id} = headers, ^body}
      verify!(headers, body, e.secret)
      assert [%Delivery{status: :succeeded, attempts: 1}] = deliveries()

      assert {:error, %{code: :not_found}} =
               Ops.run("webhooks.redeliver", c.admin, %{
                 params
                 | delivery_id: Ket.ID.generate("wdl")
               })

      other = create(c, %{url: c.url <> "?o"})

      assert {:error, %{code: :not_found}} =
               Ops.run("webhooks.redeliver", c.admin, %{params | id: other.id})

      {:ok, _} =
        Ops.run("webhooks.update", c.admin, %{
          org_id: c.org.id,
          env_id: c.env,
          id: e.id,
          enabled: false
        })

      assert {:error, %{code: :conflict}} = Ops.run("webhooks.redeliver", c.admin, params)
    end

    test "webhooks.redeliver of a retrying delivery cancels its old job: one attempt series", c do
      e = create(c, %{})
      Agent.update(c.script, fn _ -> [500] end)
      {:ok, _} = Webhooks.send_test(%{org_id: c.org.id, env_id: c.env}, e.id, c.admin)
      Oban.drain_queue(queue: :webhooks)
      [%Delivery{status: :pending, attempts: 1} = d] = deliveries()
      assert [%Job{state: "retryable"}] = jobs(Deliver)

      params = %{org_id: c.org.id, env_id: c.env, id: e.id, delivery_id: d.id}
      assert {:ok, %{status: :pending}} = Ops.run("webhooks.redeliver", c.admin, params)
      assert [%Job{state: "cancelled"}, %Job{state: "available"}] = jobs(Deliver)
    end

    test "webhooks.get reports the endpoint's delivery health", c do
      e = create(c, %{})
      Agent.update(c.script, fn _ -> [200, 500] end)
      {:ok, _} = Computed.put(@writer, c.env, "price", 1)
      drain()
      failed_delivery(e, DateTime.utc_now())

      {:ok, got} = Ops.run("webhooks.get", c.admin, %{org_id: c.org.id, env_id: c.env, id: e.id})

      assert %{last_24h: %{succeeded: 1, failed: 1, pending: 0}, success_rate: 0.5} = got.health
      assert %DateTime{} = got.health.last_success_at
      assert %DateTime{} = got.health.last_failure_at

      fresh = create(c, %{url: c.url <> "?f"})

      {:ok, got} =
        Ops.run("webhooks.get", c.admin, %{org_id: c.org.id, env_id: c.env, id: fresh.id})

      assert got.health.success_rate == nil and got.health.last_success_at == nil
    end

    test "webhooks.event_types and webhooks.preview (signed, nothing sent)", c do
      assert {:ok, %{event_types: types}} =
               Ops.run("webhooks.event_types", c.admin, %{org_id: c.org.id})

      assert %{subscribable: true, example: %{key: "pricing"}} =
               Enum.find(types, &(&1.type == "computed.updated"))

      assert %{subscribable: false} = Enum.find(types, &(&1.type == "webhook.test"))

      e = create(c, %{})
      params = %{org_id: c.org.id, env_id: c.env, id: e.id, type: "computed.updated"}
      assert {:ok, p} = Ops.run("webhooks.preview", c.admin, params)
      assert p.url == c.url and p.subscribed and p.signed_with == "endpoint"
      refute Map.has_key?(p, :secret)
      verify!(p.headers, p.body, e.secret)

      assert %{
               "type" => "computed.updated",
               "id" => wid,
               "data" => %{"object" => %{"key" => "pricing"}}
             } =
               Jason.decode!(p.body)

      assert wid == p.headers["webhook-id"]

      assert {:ok, p} =
               Ops.run("webhooks.preview", c.admin, Map.put(params, :object, %{"key" => "k"}))

      assert %{"data" => %{"object" => %{"key" => "k"}}} = Jason.decode!(p.body)
      # a caller-chosen body is never signed with the endpoint's secret (no signing oracle)
      assert %{signed_with: "throwaway", secret: "whsec_" <> _ = throwaway} = p
      verify!(p.headers, p.body, throwaway)
      assert_raise ExUnit.AssertionError, fn -> verify!(p.headers, p.body, e.secret) end

      # nor is anything an agent or MCP caller previews
      mcp = %Actor{kind: :mcp, id: "key_x", org_id: c.org.id, on_behalf_of: c.admin.id}

      assert {:ok, %{signed_with: "throwaway", secret: throwaway} = p} =
               Preview.run(
                 mcp,
                 %Preview.Input{
                   org_id: c.org.id,
                   env_id: c.env,
                   id: e.id,
                   type: "computed.updated"
                 },
                 target: %{org_id: c.org.id, env_id: c.env}
               )

      verify!(p.headers, p.body, throwaway)
      assert_raise ExUnit.AssertionError, fn -> verify!(p.headers, p.body, e.secret) end

      assert {:error, %{code: :invalid_input}} =
               Ops.run("webhooks.preview", c.admin, %{params | type: "nope.nope"})

      # a fresh signature over a chosen body is as good as the secret: write permission, audited, approval for models
      assert Repo.aggregate(from(a in Ket.Audit.Entry, where: a.op == "webhooks.preview"), :count) ==
               2

      viewer = Repo.insert!(%Member{email: "v@b.c"})
      Repo.insert!(%Membership{org_id: c.org.id, member_id: viewer.id, role: "viewer"})

      assert {:error, %{code: :forbidden}} =
               Ops.run("webhooks.preview", %Actor{c.admin | id: viewer.id}, params)

      agent = %{c.admin | kind: :agent, id: "agt_x", on_behalf_of: c.admin.id}

      assert {:error, %{code: :confirmation_required}} =
               Ops.run("webhooks.preview", agent, %{params | env_id: c.other})

      drain()
      refute_receive {:hook, _, _}
      assert deliveries() == []
    end

    test "maintenance re-queues deliveries a dead node left pending, fails exhausted ones, prunes old logs",
         c do
      e = create(c, %{})
      now = DateTime.utc_now()
      long_ago = DateTime.add(now, -15 * 3_600)

      pending = fn attempts, at ->
        Repo.insert!(%Delivery{
          endpoint_id: e.id,
          event_id: "evt_#{System.unique_integer([:positive])}",
          type: "computed.updated",
          body: "{}",
          status: :pending,
          attempts: attempts,
          inserted_at: at,
          updated_at: at
        })
      end

      stuck = pending.(3, long_ago)

      # the real state after a node died during the last attempt: 7 attempts recorded, the job discarded
      lost = pending.(7, long_ago)
      recent = pending.(1, now)
      # a backlog: still has a queued job, so it is neither re-queued nor failed
      queued = pending.(7, long_ago)
      {:ok, _} = Oban.insert(Deliver.new(%{delivery_id: queued.id}, schedule_in: 3_600))

      old =
        failed_delivery(e, now)
        |> Ecto.Changeset.change(inserted_at: DateTime.add(now, -31 * 86_400))
        |> Repo.update!()

      assert %{requeued: 1, failed: 1, pruned: 1} = Maintenance.run(now)
      assert [_queued, %Job{args: %{"delivery_id" => sid}}] = jobs(Deliver)
      assert sid == stuck.id
      assert %Delivery{status: :pending} = Repo.get!(Delivery, queued.id)

      assert %Delivery{status: :failed, error: "delivery attempt lost"} =
               Repo.get!(Delivery, lost.id)

      assert %Delivery{status: :pending} = Repo.get!(Delivery, recent.id)
      assert Repo.get(Delivery, old.id) == nil

      # a later run queues no second job for the same delivery, however old its first job is
      Repo.update_all(from(d in Delivery, where: d.id == ^stuck.id), set: [updated_at: long_ago])

      Repo.update_all(from(j in Job, where: j.worker == ^inspect(Deliver)),
        set: [inserted_at: DateTime.add(now, -20 * 3_600)]
      )

      assert %{requeued: 0} = Maintenance.run(now)
      assert [_, _] = jobs(Deliver)

      # pruning loops until a batch comes back short, not one batch per run
      for _ <- 1..3 do
        failed_delivery(e, now)
        |> Ecto.Changeset.change(inserted_at: DateTime.add(now, -31 * 86_400))
        |> Repo.update!()
      end

      assert %{pruned: 3} = Maintenance.run(now, 2)

      assert {"17 * * * *", Maintenance} = Maintenance.cron()
      drain()
      assert_receive {:hook, %{"webhook-id" => ^sid}, _}
    end
  end
end
