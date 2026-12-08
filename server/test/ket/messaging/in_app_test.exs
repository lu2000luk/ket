defmodule Ket.Messaging.InAppTest do
  # In-app messages (roadmap #214, 05 §11.6): the in_app.* Ops and spec validation, eligibility through
  # `/f/v1/evaluate` (`include: ["messages", "inbox"]`) with caps from `$iam.` counters, the identity rule, the
  # survey kind, the inbox, the `$message_*` events and the client stream's `message` events. Key cache, shard
  # owners and the node's StreamHub are node-global: not async.
  use Ket.RepoCase, async: false

  import Plug.Conn
  import Plug.Test

  alias Ket.{Actor, Error, Keys, Ops, Tenancy, UserKV}
  alias Ket.Fixtures.UserToken
  alias Ket.Ingest.RateLimit
  alias Ket.Messaging.InApp
  alias Ket.Tenancy.{Member, Membership, ProjectGrant}

  setup do
    {:ok, org} = Tenancy.create_org(%{slug: "acme", name: "Acme"})
    {:ok, prj} = Tenancy.create_project(%{org_id: org.id, slug: "app", name: "App"})

    {:ok, env} =
      Tenancy.create_environment(%{
        project_id: prj.id,
        slug: "prod",
        name: "prod",
        kind: :production
      })

    {:ok, pk, _} = Keys.issue(%{kind: :pk, org_id: org.id, env_id: env.id, name: "pk"})
    mem = Repo.insert!(%Member{email: "a@b.c"})
    Repo.insert!(%Membership{org_id: org.id, member_id: mem.id, role: "admin"})
    opts = Ket.Jobs.options(false, Ket.Application.jobs())
    start_supervised!({Oban, Keyword.put(opts, :testing, :manual)})
    :ets.delete_all_objects(RateLimit.table())
    on_exit(&Ket.Shard.flush/0)
    admin = %Actor{kind: :member, id: mem.id, org_id: org.id, request_id: "r1"}

    # test requests carry no geo region (auto: opt_in); marketing messages need an opt_out mode to be served
    {:ok, _} =
      Ops.run("consent_configs.update", admin, %{"env_id" => env.id, "mode" => "opt_out"})

    %{
      org: org,
      prj: prj,
      env: env,
      pk: pk,
      admin: admin
    }
  end

  defp op(c, name, input), do: Ops.run(name, c.admin, Map.put(input, "env_id", c.env.id))

  defp spec(over \\ %{}) do
    Map.merge(
      %{
        "trigger" => %{"event" => "$pageview", "where" => "ctx.path.startsWith('/billing')"},
        "audience" => "user.props.plan == 'free'",
        "content" => %{
          "title" => "Upgrade",
          "body" => "Unlimited projects.",
          "buttons" => [%{"label" => "Go", "action" => %{"type" => "url", "url" => "/upgrade"}}]
        }
      },
      over
    )
  end

  defp live!(c, key, spec, kind \\ "modal") do
    {:ok, _} = op(c, "in_app.create", %{"key" => key, "kind" => kind, "spec" => spec})
    {:ok, m} = op(c, "in_app.publish", %{"key" => key})
    m
  end

  defp evaluate(c, ctx, include \\ ["messages"], token_sub \\ nil) do
    conn =
      conn(:post, "/f/v1/evaluate", Jason.encode!(%{context: ctx, include: include}))
      |> put_req_header("authorization", "Bearer " <> c.pk)
      |> then(fn conn ->
        if token_sub,
          do: put_req_header(conn, "ket-user-token", UserToken.mint(c.env, token_sub)),
          else: conn
      end)
      |> KetWeb.PathDispatch.call(KetWeb.PathDispatch.init([]))

    assert conn.status == 200, conn.resp_body
    Jason.decode!(conn.resp_body)
  end

  defp user(app, props), do: %{"user" => %{"appId" => app, "props" => props}}
  defp anon(id, props \\ %{}), do: %{"user" => %{"anonymousId" => id, "props" => props}}

  # a normalized ingest event (`Ket.Ingest.event/0`) of `name` about anonymous id `anon`
  defp event(name, anon, props, ts \\ System.os_time(:millisecond)),
    do:
      {name, ts, anon, nil, nil, nil, 0, Ecto.UUID.bingenerate(), Jason.encode!(props), nil, nil,
       [], [], false}

  defp observe(c, events),
    do: InApp.observe(%{env_id: c.env.id, key_kind: :pk, import?: false}, events)

  defp keys(r, k \\ "messages"), do: Enum.map(r[k], & &1["key"])

  describe "definitions" do
    test "spec validation, statuses and versions", c do
      bad = fn kind, spec ->
        assert {:error, %Error{code: :invalid_input}} =
                 op(c, "in_app.create", %{"key" => "x", "kind" => kind, "spec" => spec})
      end

      bad.("modal", Map.delete(spec(), "trigger"))
      bad.("modal", spec(%{"trigger" => %{"event" => "a", "screen" => "b"}}))
      # the SDK cannot evaluate server data in where
      bad.("modal", spec(%{"trigger" => %{"event" => "a", "where" => "user.props.plan == 'x'"}}))
      bad.("modal", spec(%{"audience" => "user.props.plan =="}))

      bad.(
        "modal",
        spec(%{
          "content" => %{
            "title" => "t",
            "buttons" => [
              %{"label" => "x", "action" => %{"type" => "url", "url" => "javascript:alert(1)"}}
            ]
          }
        })
      )

      bad.(
        "modal",
        spec(%{"content" => %{"title" => "t", "image" => "data:image/png;base64,AA"}})
      )

      bad.("tooltip", spec())
      bad.("survey", %{"trigger" => %{"manual" => true}})
      bad.("modal", spec(%{"frequency" => %{"max_impressions" => 0}}))
      bad.("modal", spec(%{"nope" => 1}))

      assert {:ok, m} =
               op(c, "in_app.create", %{"key" => "up", "kind" => "modal", "spec" => spec()})

      assert m.status == "draft" and m.version == 1

      assert {:error, %Error{code: :conflict}} =
               op(c, "in_app.create", %{"key" => "up", "kind" => "modal", "spec" => spec()})

      assert {:ok, %{version: 2, ends_at: %DateTime{}}} =
               op(c, "in_app.update", %{"key" => "up", "ends_at" => "2099-01-01T00:00:00Z"})

      assert {:error, %Error{details: %{reason: "status"}}} =
               op(c, "in_app.pause", %{"key" => "up"})

      assert {:ok, %{status: "live"}} = op(c, "in_app.publish", %{"key" => "up"})
      assert {:ok, %{status: "live", version: 3}} = op(c, "in_app.publish", %{"key" => "up"})
      assert {:ok, %{status: "paused"}} = op(c, "in_app.pause", %{"key" => "up"})
      assert {:ok, %{status: "archived"}} = op(c, "in_app.archive", %{"key" => "up"})

      assert {:error, %Error{details: %{reason: "status"}}} =
               op(c, "in_app.publish", %{"key" => "up"})

      assert {:error, %Error{}} = op(c, "in_app.update", %{"key" => "up", "spec" => spec()})

      {:ok, _} =
        op(c, "in_app.create", %{
          "key" => "b",
          "kind" => "custom",
          "spec" => %{"trigger" => %{"manual" => true}, "content" => %{"any" => [1]}}
        })

      assert {:ok, %{messages: [%{key: "b"}], next: next}} = op(c, "in_app.list", %{"limit" => 1})

      assert {:ok, %{messages: [%{key: "up"}], next: nil}} =
               op(c, "in_app.list", %{"limit" => 1, "after" => next})

      assert {:ok, %{messages: [%{key: "up"}]}} = op(c, "in_app.list", %{"status" => "archived"})
      assert {:ok, %{key: "b"}} = op(c, "in_app.get", %{"key" => "b"})
    end
  end

  describe "eligibility" do
    test "audience, the trigger KIR, the identity rule and the window", c do
      live!(c, "up", spec())
      {:ok, _} = op(c, "in_app.create", %{"key" => "draft", "kind" => "modal", "spec" => spec()})

      refute Map.has_key?(evaluate(c, user("alice", %{"plan" => "free"}), []), "messages")

      # a claimed appId without a token gets nothing; with alice's token she gets the message
      assert %{"messages" => []} = evaluate(c, user("alice", %{"plan" => "free"}))

      assert %{"messages" => [w]} =
               evaluate(c, user("alice", %{"plan" => "free"}), ["messages"], "alice")

      assert %{"messages" => []} =
               evaluate(c, user("bob", %{"plan" => "pro"}), ["messages"], "bob")

      assert %{"key" => "up", "kind" => "modal", "version" => 2, "priority" => 50} = w
      assert w["trigger"]["event"] == "$pageview"
      assert is_list(w["trigger"]["where"]) and w["trigger"]["regex"] == %{}
      assert w["content"]["title"] == "Upgrade"

      # anonymous-only callers are served for their own id
      assert ["up"] = keys(evaluate(c, anon("dev-1", %{"plan" => "free"})))

      {:ok, _} =
        op(c, "in_app.update", %{
          "key" => "up",
          "ends_at" => "2020-01-01T00:00:00Z",
          "starts_at" => "2019-01-01T00:00:00Z"
        })

      assert [] = keys(evaluate(c, anon("dev-1", %{"plan" => "free"})))

      # the dry run Op is trusted
      {:ok, _} = op(c, "in_app.update", %{"key" => "up", "ends_at" => nil, "starts_at" => nil})

      assert {:ok, %{messages: [%{"key" => "up"}], inbox: []}} =
               op(c, "in_app.evaluate", %{"context" => user("carol", %{"plan" => "free"})})
    end

    test "frequency caps from $message_shown, dismiss_forever, priority and the env's in_app caps",
         c do
      live!(
        c,
        "a",
        spec(%{
          "audience" => nil,
          "priority" => 10,
          "frequency" => %{"max_impressions" => 2, "per_ms" => 86_400_000}
        })
      )

      live!(
        c,
        "b",
        spec(%{"audience" => nil, "priority" => 90, "frequency" => %{"dismiss_forever" => true}})
      )

      ctx = anon("dev-2")
      usr = Ket.ID.derive_user(c.env.id, :anonymous, "dev-2")

      assert ["b", "a"] = keys(evaluate(c, ctx))

      ev = event("$message_shown", "dev-2", %{"$message_key" => "a", "$message_id" => "x"})
      # the same event twice counts once
      :ok = observe(c, [ev, ev])
      assert {:ok, %{value: %{"n" => 1, "recent" => [_]}}} = UserKV.get(c.env.id, usr, "$iam.a")
      assert ["b", "a"] = keys(evaluate(c, ctx))

      :ok = observe(c, [event("$message_shown", "dev-2", %{"$message_key" => "a"})])
      assert ["b"] = keys(evaluate(c, ctx))

      :ok = observe(c, [event("$message_dismissed", "dev-2", %{"$message_key" => "b"})])
      assert [] = keys(evaluate(c, ctx))

      # imports and unknown keys change nothing
      :ok =
        InApp.observe(%{env_id: c.env.id, import?: true}, [
          event("$message_dismissed", "dev-3", %{"$message_key" => "b"})
        ])

      :ok = observe(c, [event("$message_shown", "dev-3", %{"$message_key" => "nope"})])
      assert ["b", "a"] = keys(evaluate(c, anon("dev-3")))

      # one in_app marketing impression a day: after one shown, nothing else is eligible
      {:ok, _} =
        Ops.run("messaging_settings.update", c.admin, %{
          "env_id" => c.env.id,
          "caps" => [
            %{
              "channel" => "in_app",
              "category" => "marketing",
              "max" => 1,
              "per_ms" => 86_400_000
            }
          ]
        })

      :ok = observe(c, [event("$message_shown", "dev-3", %{"$message_key" => "b"})])
      assert [] = keys(evaluate(c, anon("dev-3")))
      # transactional messages skip the caps
      {:ok, _} =
        op(c, "in_app.update", %{
          "key" => "a",
          "spec" => spec(%{"audience" => nil, "category" => "transactional"})
        })

      assert ["a"] = keys(evaluate(c, anon("dev-3")))
    end

    test "marketing follows the region's consent mode when $marketing_opt_out is unset", c do
      live!(c, "promo", spec(%{"audience" => nil}))
      live!(c, "tx", spec(%{"audience" => nil, "category" => "transactional"}))

      assert ["promo", "tx"] = Enum.sort(keys(evaluate(c, anon("d1"))))
      assert ["tx"] = keys(evaluate(c, anon("d1", %{"$marketing_opt_out" => true})))

      # auto with no region (or an opt_in one): only a recorded grant serves marketing
      {:ok, _} =
        Ops.run("consent_configs.update", c.admin, %{"env_id" => c.env.id, "mode" => "auto"})

      assert ["tx"] = keys(evaluate(c, anon("d1")))

      assert ["promo", "tx"] =
               Enum.sort(keys(evaluate(c, anon("d1", %{"$marketing_opt_out" => false}))))
    end

    test "changing a live message needs messaging:send", c do
      dev = Repo.insert!(%Member{email: "dev@b.c"})
      Repo.insert!(%Membership{org_id: c.org.id, member_id: dev.id, role: "member"})
      Repo.insert!(%ProjectGrant{project_id: c.prj.id, member_id: dev.id, role: "developer"})
      dev = %Actor{kind: :member, id: dev.id, org_id: c.org.id, request_id: "r2"}
      run = fn input -> Ops.run("in_app.update", dev, Map.put(input, "env_id", c.env.id)) end

      {:ok, _} = op(c, "in_app.create", %{"key" => "d", "kind" => "modal", "spec" => spec()})
      assert {:ok, %{version: 2}} = run.(%{"key" => "d", "ends_at" => "2099-01-01T00:00:00Z"})

      live!(c, "l", spec())
      assert {:error, %Error{status: 403}} = run.(%{"key" => "l", "ends_at" => nil})
      assert {:ok, %{version: 3}} = op(c, "in_app.update", %{"key" => "l", "ends_at" => nil})
    end

    test "the survey kind places a survey while its own rules allow", c do
      {:ok, s} =
        Ops.run("surveys.create", c.admin, %{
          "project_id" => c.prj.id,
          "key" => "nps",
          "name" => "NPS",
          "questions" => [%{"id" => "nps", "type" => "nps", "prompt" => "Recommend us?"}]
        })

      {:ok, _} =
        Ops.run("surveys.set_state", c.admin, %{
          "env_id" => c.env.id,
          "survey_id" => s.id,
          "status" => "active"
        })

      live!(c, "ask", %{"trigger" => %{"screen" => "Home"}, "survey" => "nps"}, "survey")
      assert {:ok, %{spec: %{"survey" => sid}}} = op(c, "in_app.get", %{"key" => "ask"})
      assert sid == s.id

      assert %{"messages" => [w]} = evaluate(c, anon("dev-4"))
      assert w["survey"] == s.id and w["surveyDef"]["key"] == "nps"

      # showing it starts the survey's cooldown
      :ok = observe(c, [event("$message_shown", "dev-4", %{"$message_key" => "ask"})])
      assert [] = keys(evaluate(c, anon("dev-4")))
    end
  end

  describe "inbox" do
    test "inbox_add, include inbox, read and dismissed entries, archived messages", c do
      live!(c, "news", spec(%{"audience" => nil, "trigger" => %{"manual" => true}}))

      assert {:ok, %{key: "news", user_id: "usr_" <> _ = usr}} =
               op(c, "in_app.inbox_add", %{"key" => "news", "app_user_id" => "u1"})

      assert {:error, %Error{code: :not_found}} =
               op(c, "in_app.inbox_add", %{"key" => "nope", "app_user_id" => "u1"})

      assert %{"inbox" => [%{"key" => "news", "inbox" => %{"read" => false}}]} =
               evaluate(c, user("u1", %{}), ["inbox"], "u1")

      shown =
        put_elem(
          event("$message_shown", nil, %{"$message_key" => "news", "$inbox" => true}),
          3,
          "u1"
        )

      # an unverified claimed identity changes nothing
      :ok = observe(c, [shown])

      assert {:ok, %{inbox: [%{"inbox" => %{"read" => false}}]}} =
               op(c, "in_app.inbox_get", %{"user_id" => usr})

      :ok = InApp.observe(%{env_id: c.env.id, key_kind: :sk}, [shown])

      assert {:ok, %{inbox: [%{"inbox" => %{"read" => true}}]}} =
               op(c, "in_app.inbox_get", %{"user_id" => usr})

      {:ok, _} = op(c, "in_app.inbox_add", %{"key" => "news", "user_id" => usr})
      {:ok, _} = op(c, "in_app.archive", %{"key" => "news"})
      assert {:ok, %{inbox: []}} = op(c, "in_app.inbox_get", %{"user_id" => usr})
    end
  end

  test "under_caps? windows" do
    now = 1_000_000_000
    f = %{"max_impressions" => 2, "per_ms" => 1000, "min_gap_ms" => 100}

    assert InApp.under_caps?(
             f,
             %{"recent" => [now - 2000, now - 1500], "last" => now - 1500},
             now
           )

    refute InApp.under_caps?(f, %{"recent" => [now - 500, now - 600], "last" => now - 500}, now)
    refute InApp.under_caps?(f, %{"recent" => [now - 50], "last" => now - 50}, now)
    refute InApp.under_caps?(%{"max_impressions" => 1}, %{"n" => 1}, now)
    assert InApp.under_caps?(nil, %{"n" => 9}, now)
  end
end
