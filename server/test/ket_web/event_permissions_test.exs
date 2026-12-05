defmodule KetWeb.EventPermissionsTest do
  # Event send permissions (owner feedback 2026-12-05, R-45) end to end: the event_permissions Ops, then the edge
  # (`Ket.Ingest.EventRules`) for every sender type (client and server keys, imports, scripts, the dashboard, KRM),
  # the allowlist, the property schema, the per-event rate limit, the 403 of a refused batch and the per-item
  # rejection of a mixed one, and the rejection counts in ingest_warnings. Shares the edge ETS tables, the in-memory
  # WAL and the warning table: not async.
  use Ket.RepoCase, async: false

  import Plug.Conn
  import Plug.Test

  alias Ket.{Actor, IngestWALMemory, Keys, Ops, Repo, Tenancy}
  alias Ket.Ingest.{EnvConfig, EventRules, RateLimit, Warnings}
  alias Ket.Tenancy.{Member, ProjectGrant}

  setup do
    {:ok, org} = Tenancy.create_org(%{slug: "acme", name: "Acme"})
    {:ok, prj} = Tenancy.create_project(%{org_id: org.id, slug: "app", name: "App"})

    {:ok, env} =
      Tenancy.create_environment(%{
        project_id: prj.id,
        slug: "prod",
        name: "P",
        kind: :production,
        settings: %{"consent" => %{"enforcement" => "trust_sdk"}}
      })

    {:ok, pk, pk_key} = Keys.issue(%{kind: :pk, org_id: org.id, env_id: env.id, name: "pk"})
    {:ok, pk2, _} = Keys.issue(%{kind: :pk, org_id: org.id, env_id: env.id, name: "pk2"})
    {:ok, sk, _} = Keys.issue(%{kind: :sk, org_id: org.id, env_id: env.id, name: "sk"})

    admin = Repo.insert!(%Member{email: "a#{System.unique_integer([:positive])}@b.c"})
    Repo.insert!(%ProjectGrant{project_id: prj.id, member_id: admin.id, role: "developer"})

    IngestWALMemory.reset()
    :ets.delete_all_objects(RateLimit.table())
    :ets.delete_all_objects(:ket_ingest_dedup)
    Warnings.take(true)
    EnvConfig.invalidate(env.id)

    %{
      env: env,
      prj: prj,
      pk: pk,
      pk2: pk2,
      pk_id: pk_key.id,
      sk: sk,
      admin: %Actor{kind: :member, id: admin.id, org_id: org.id}
    }
  end

  defp post(path, body, key) do
    conn(:post, path, Jason.encode!(body))
    |> put_req_header("content-type", "application/json")
    |> put_req_header("authorization", "Bearer " <> key)
    |> KetWeb.PathDispatch.call(KetWeb.PathDispatch.init([]))
  end

  defp send_events(key, events, path \\ "/i/v1/batch"), do: post(path, %{"events" => events}, key)

  defp body(conn), do: Jason.decode!(conn.resp_body)

  defp names,
    do:
      IngestWALMemory.appended() |> Enum.flat_map(&elem(&1, 1)) |> Enum.map(&elem(elem(&1, 0), 0))

  defp ev(name, props \\ %{}, id \\ "a"),
    do: %{"event" => name, "anonymous_id" => id, "properties" => props}

  defp allow!(c, pattern, attrs) do
    assert {:ok, %{permission: p}} =
             Ops.run(
               "event_permissions.set",
               c.admin,
               Map.merge(%{"project_id" => c.prj.id, "pattern" => pattern}, attrs)
             )

    # the edge reloads on the `cfg:` broadcast; drop the entry here so the next request sees the rule at once
    EnvConfig.invalidate(c.env.id)
    p
  end

  defp forbidden(conn) do
    assert conn.status == 403
    b = body(conn)
    assert b["code"] == "forbidden"
    b
  end

  test "the Ops set, list, page and delete rules and validate them", c do
    p =
      allow!(c, "billing.*", %{
        "senders" => ["server"],
        "rate_limit" => %{"limit" => 5, "window_s" => 60}
      })

    assert p.senders == ["server"] and p.allow == [] and p.rate_limit["limit"] == 5
    allow!(c, "signup", %{"schema" => %{"required" => ["plan"]}})

    # omitted fields are kept; null clears
    p = allow!(c, "billing.*", %{"allow" => ["key_x"]})
    assert p.senders == ["server"] and p.allow == ["key_x"]

    assert {:ok, %{permissions: [%{pattern: "billing.*"}], next: next}} =
             Ops.run("event_permissions.list", c.admin, %{"project_id" => c.prj.id, "limit" => 1})

    assert {:ok, %{permissions: [%{pattern: "signup"}], next: nil}} =
             Ops.run("event_permissions.list", c.admin, %{
               "project_id" => c.prj.id,
               "limit" => 1,
               "after" => next
             })

    for bad <- [
          %{"senders" => ["robots"]},
          %{"schema" => %{"properties" => %{"a" => "date"}}},
          %{"rate_limit" => %{"limit" => 0, "window_s" => 60}},
          %{"rate_limit" => %{"limit" => 1, "window_s" => 60, "by" => "ip"}}
        ] do
      assert {:error, _} =
               Ops.run(
                 "event_permissions.set",
                 c.admin,
                 Map.merge(%{"project_id" => c.prj.id, "pattern" => "x"}, bad)
               ),
             inspect(bad)
    end

    assert {:ok, %{permission: %{pattern: "signup"}}} =
             Ops.run("event_permissions.delete", c.admin, %{
               "project_id" => c.prj.id,
               "pattern" => "signup"
             })

    assert {:ok, %{permissions: [_]}} =
             Ops.run("event_permissions.list", c.admin, %{"project_id" => c.prj.id})
  end

  test "sender types: client and server keys, imports, scripts, the dashboard and KRM", c do
    allow!(c, "billing.*", %{"senders" => ["server"]})

    # a refused batch: 403, nothing appended, the denial in details
    b = forbidden(send_events(c.pk, [ev("billing.paid")]))

    assert [%{"code" => "event_forbidden", "event" => "billing.paid", "index" => 0}] =
             b["details"]["rejected"]

    assert b["title"] =~ "client senders may not send this event"
    assert names() == []

    # a mixed batch: the rest is accepted, the denied event is a rejected item
    conn = send_events(c.pk, [ev("billing.paid"), ev("page")])
    assert conn.status == 200

    assert %{"accepted" => 1, "rejected" => [%{"index" => 0, "code" => "event_forbidden"} = r]} =
             body(conn)

    assert r["event"] == "billing.paid" and is_binary(r["message"])
    assert names() == ["page"]

    assert send_events(c.sk, [ev("billing.paid")]).status == 200

    # a glob without `$` never covers built-ins
    allow!(c, "*", %{"senders" => ["server", "imports"]})
    assert send_events(c.pk, [ev("$pageview")]).status == 200
    forbidden(send_events(c.pk, [ev("anything")]))

    # imports: /i/v1/import and historical captures, not the batch endpoint
    allow!(c, "hist.*", %{"senders" => ["imports"]})
    forbidden(send_events(c.sk, [ev("hist.order")]))
    assert send_events(c.sk, [ev("hist.order")], "/i/v1/import").status == 200

    capture = fn name, extra ->
      Ops.run(
        "events.capture",
        c.admin,
        Map.merge(
          %{"env_id" => c.env.id, "events" => [%{"event" => name, "app_user_id" => "u1"}]},
          extra
        )
      )
    end

    assert {:ok, %{accepted: 1}} = capture.("hist.order", %{"historical" => true})
    assert {:error, %{code: :forbidden}} = capture.("hist.order", %{})

    # the dashboard (a member through events.capture)
    allow!(c, "admin.*", %{"senders" => ["dashboard"]})
    assert {:ok, %{accepted: 1}} = capture.("admin.reset", %{})
    forbidden(send_events(c.sk, [ev("admin.reset")]))

    # scripts (the bridge's events.trigger goes through append_server with its sender)
    allow!(c, "job.*", %{"senders" => ["scripts"]})
    script = %{type: "scripts", ids: ["nightly", "scr_x"]}

    assert {:ok, %{accepted: 1}} =
             Ket.Ingest.append_server(c.env.id, [ev("job.done")], sender: script)

    assert {:error, %{code: :forbidden}} = Ket.Ingest.append_server(c.env.id, [ev("job.done")])
    forbidden(send_events(c.sk, [ev("job.done")]))

    # KRM is reserved: rules may name it before monitors send
    rules =
      EventRules.compile([
        %{pattern: "host.*", senders: ["krm"], allow: [], schema: nil, rate_limit: nil}
      ])

    assert :ok = EventRules.check(rules, c.env.id, %{type: "krm", ids: []}, tuple("host.cpu"))

    assert {:deny, %{code: :event_forbidden}} =
             EventRules.check(rules, c.env.id, %{type: "server", ids: []}, tuple("host.cpu"))
  end

  test "the allowlist names keys, scripts and members", c do
    allow!(c, "order.*", %{"allow" => [c.pk_id, "nightly"]})

    assert send_events(c.pk, [ev("order.placed")]).status == 200
    b = forbidden(send_events(c.pk2, [ev("order.placed")]))
    assert b["title"] =~ "allowlist"
    forbidden(send_events(c.sk, [ev("order.placed")]))

    assert {:ok, %{accepted: 1}} =
             Ket.Ingest.append_server(c.env.id, [ev("order.placed")],
               sender: %{type: "scripts", ids: ["nightly"]}
             )

    assert {:error, %{code: :forbidden}} =
             Ket.Ingest.append_server(c.env.id, [ev("order.placed")],
               sender: %{type: "scripts", ids: ["other"]}
             )

    allow!(c, "order.*", %{"allow" => [c.admin.id]})

    assert {:ok, %{accepted: 1}} =
             Ops.run("events.capture", c.admin, %{
               "env_id" => c.env.id,
               "events" => [%{"event" => "order.placed", "app_user_id" => "u1"}]
             })
  end

  test "the property schema: required, types, additional keys", c do
    allow!(c, "signup", %{
      "schema" => %{
        "required" => ["plan"],
        "properties" => %{"plan" => "string", "seats" => "integer"},
        "additional" => false
      }
    })

    cases = [
      {%{}, "missing required property plan"},
      {%{"plan" => 1}, "property plan must be string"},
      {%{"plan" => "pro", "seats" => 1.5}, "property seats must be integer"},
      {%{"plan" => "pro", "coupon" => "x"}, "property coupon is not allowed"}
    ]

    for {props, msg} <- cases do
      b = forbidden(send_events(c.sk, [ev("signup", props)]))
      assert [%{"code" => "event_schema_violation"}] = b["details"]["rejected"]
      assert b["title"] == msg
    end

    assert send_events(c.sk, [ev("signup", %{"plan" => "pro", "seats" => 3, "$lib" => "web"})]).status ==
             200

    assert names() == ["signup"]
  end

  test "the rate limit per sender or distinct id; rejections are counted under the event", c do
    allow!(c, "ping", %{"rate_limit" => %{"limit" => 2, "window_s" => 3600}})
    assert send_events(c.sk, [ev("ping")]).status == 200
    assert send_events(c.sk, [ev("ping")]).status == 200
    b = forbidden(send_events(c.sk, [ev("ping")]))
    assert [%{"code" => "event_rate_limited"}] = b["details"]["rejected"]
    # another key has its own allowance
    assert send_events(c.pk, [ev("ping")]).status == 200

    allow!(c, "pong", %{
      "rate_limit" => %{"limit" => 1, "window_s" => 3600, "by" => "distinct_id"}
    })

    assert send_events(c.sk, [ev("pong", %{}, "u1")]).status == 200
    forbidden(send_events(c.pk, [ev("pong", %{}, "u1")]))
    assert send_events(c.sk, [ev("pong", %{}, "u2")]).status == 200

    env_bin = elem(Ket.ID.decode(c.env.id, "env"), 1)

    counts =
      for [^env_bin, _, code, event, n, _sample, _lib] <- Warnings.take(true),
          reduce: %{},
          do: (acc -> Map.update(acc, {code, event}, n, &(&1 + n)))

    assert counts[{"event_rate_limited", "ping"}] == 1
    assert counts[{"event_rate_limited", "pong"}] == 1
  end

  defp tuple(name),
    do: {name, 0, "a", nil, nil, nil, 0, <<0::128>>, "{}", "{}", "{}", [], nil}
end
