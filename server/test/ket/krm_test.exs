defmodule Ket.KrmTest do
  # #551 (26 §5.2, §9, §13): monitors, profiles, config versions, tokens and enrollment through the Ops, and the
  # agent API through the listener (KetWeb.PathDispatch -> KetWeb.Krm). Not async: the node's key cache.
  use Ket.RepoCase, async: false

  import Plug.Conn
  import Plug.Test

  alias Ket.{Actor, Keys, Krm, Ops, Tenancy}
  alias Ket.Krm.{Monitor, Presence}
  alias Ket.Tenancy.{Member, Membership}

  setup do
    {:ok, org} = Tenancy.create_org(%{slug: "acme", name: "Acme"})
    {:ok, prj} = Tenancy.create_project(%{org_id: org.id, slug: "app", name: "App"})

    {:ok, env} =
      Tenancy.create_environment(%{project_id: prj.id, slug: "prod", name: "P", kind: :custom})

    {:ok, other} =
      Tenancy.create_environment(%{project_id: prj.id, slug: "stg", name: "S", kind: :custom})

    actor = fn role ->
      m = Repo.insert!(%Member{email: "#{role}#{System.unique_integer([:positive])}@b.c"})
      Repo.insert!(%Membership{org_id: org.id, member_id: m.id, role: role})
      %Actor{kind: :member, id: m.id, org_id: org.id, request_id: "r1"}
    end

    %{org: org, env: env, other: other, owner: actor.("owner"), viewer: actor.("viewer")}
  end

  defp run(name, actor, env, params), do: Ops.run(name, actor, Map.put(params, "env_id", env.id))

  defp agent(method, path, token, body \\ nil, headers \\ []) do
    conn =
      case body do
        nil ->
          conn(method, path)

        body ->
          conn(method, path, Jason.encode!(body))
          |> put_req_header("content-type", "application/json")
      end

    conn = if token, do: put_req_header(conn, "authorization", "Bearer " <> token), else: conn

    headers
    |> Enum.reduce(conn, fn {k, v}, c -> put_req_header(c, k, v) end)
    |> KetWeb.PathDispatch.call(KetWeb.PathDispatch.init([]))
  end

  defp json(conn), do: Jason.decode!(conn.resp_body)

  defp monitor!(ctx, name, extra \\ %{}) do
    {:ok, m} = run("krm_monitors.create", ctx.owner, ctx.env, Map.merge(%{"name" => name}, extra))
    m
  end

  defp token!(ctx, name, extra \\ %{}) do
    {:ok, %{token: token}} =
      run("krm_monitors.rotate_token", ctx.owner, ctx.env, Map.merge(%{"monitor" => name}, extra))

    token
  end

  test "profiles, monitor overrides and versions: precedence, sources, history, diff and rollback",
       ctx do
    {:ok, p} =
      run("krm_profiles.create", ctx.owner, ctx.env, %{
        "name" => "web",
        "config" => %{"flush_interval" => "20s", "labels" => %{"role" => "web"}}
      })

    {:ok, _} =
      run("krm_settings.update", ctx.owner, ctx.env, %{"defaults" => %{"flush_interval" => "15s"}})

    m = monitor!(ctx, "web-1", %{"profile_ids" => [p.id], "labels" => %{"dc" => "fra1"}})
    assert m.state == "pending" and m.config_version == 1
    assert m.labels == %{"dc" => "fra1", "role" => "web"}

    {:ok, cfg} = run("krm_config.get", ctx.owner, ctx.env, %{"monitor" => "web-1"})
    assert cfg.config["flush_interval"] == "20s"
    assert cfg.sources["flush_interval"] == "profile:" <> p.id
    assert cfg.sources["labels.dc"] == "monitor"
    assert cfg.sources["max_series"] == "default"

    {:ok, cfg} =
      run("krm_config.update", ctx.owner, ctx.env, %{
        "monitor" => m.id,
        "patch" => %{"flush_interval" => "30s"}
      })

    assert cfg.version.version == 2 and cfg.sources["flush_interval"] == "monitor"

    # a profile change reaches its monitors; an unchanged save writes no version
    {:ok, _} =
      run("krm_profiles.update", ctx.owner, ctx.env, %{
        "profile" => "web",
        "config" => %{"flush_interval" => "20s", "labels" => %{"role" => "api"}}
      })

    {:ok, _} =
      run("krm_monitors.update", ctx.owner, ctx.env, %{"monitor" => "web-1", "description" => "x"})

    {:ok, %{versions: vs}} =
      run("krm_config.versions", ctx.owner, ctx.env, %{"monitor" => "web-1"})

    assert Enum.map(vs, & &1.version) == [3, 2, 1]

    {:ok, d} = run("krm_config.diff", ctx.owner, ctx.env, %{"monitor" => "web-1", "from" => "1"})
    assert Enum.map(d.changes, & &1.path) == ["flush_interval", "labels.role"]

    {:ok, cfg} =
      run("krm_config.rollback", ctx.owner, ctx.env, %{"monitor" => "web-1", "version" => "1"})

    assert cfg.version.version == 4 and cfg.config["flush_interval"] == "20s"

    # invalid configs are refused with paths
    assert {:error, %{code: :invalid_input, details: %{errors: [_ | _]}}} =
             run("krm_config.update", ctx.owner, ctx.env, %{
               "monitor" => "web-1",
               "patch" => %{"flush_interval" => "1h"}
             })

    assert {:ok, %{valid: false}} =
             run("krm_config.validate", ctx.owner, ctx.env, %{
               "config" => %{"flush_interval" => "1h"},
               "monitor" => "web-1"
             })

    # deleting a profile drops it from its monitors with a new version
    {:ok, _} = run("krm_profiles.delete", ctx.owner, ctx.env, %{"profile" => "web"})
    {:ok, m} = Krm.get_monitor(%{env_id: ctx.env.id}, "web-1")
    assert m.profile_ids == [] and m.config_version == 5

    # viewers read, never write
    assert {:ok, %{monitors: [_]}} =
             Ops.run("krm_monitors.list", ctx.viewer, %{"org_id" => ctx.org.id})

    assert {:error, %{code: :forbidden}} =
             run("krm_monitors.create", ctx.viewer, ctx.env, %{"name" => "x"})
  end

  test "krm tokens: kind, scopes, surfaces, IP allowlist, rotation and revoke", ctx do
    monitor!(ctx, "db-1")
    token = token!(ctx, "db-1", %{"scopes" => ["ingest", "config"], "ip_allow" => ["10.0.0.0/8"]})
    assert "ket_krm_" <> _ = token

    assert {:ok, %{monitor_id: "krm_" <> _, scopes: ["ingest", "config"]}} =
             Krm.authenticate(token, "10.1.2.3")

    assert {:error, %{code: :unauthenticated}} = Krm.authenticate(token, "192.0.2.1")
    # never a REST, MCP or SDK credential
    for surface <- ~w(rest mcp sdk git),
        do: assert(Keys.authenticate(token, surface, "10.1.2.3") == :error)

    {:ok, auth} = Krm.authenticate(token, "10.1.2.3")
    assert Krm.scope?(auth, "config") and not Krm.scope?(auth, "otlp")

    assert {:error, %{code: :forbidden}} =
             Ops.run("krm_monitors.list", auth.actor, %{"org_id" => ctx.org.id})

    refute Ket.Authz.can?(auth.actor, "monitors:read", %{org_id: ctx.org.id, env_id: ctx.other.id})

    # members never reach the agent Ops
    assert {:error, %{code: :forbidden}} = run("krm.hello", ctx.owner, ctx.env, %{})

    # rotation: the old token keeps its grace, revoke ends both at once
    {:ok, %{token: new}} =
      run("krm_monitors.rotate_token", ctx.owner, ctx.env, %{
        "monitor" => "db-1",
        "grace_s" => 600
      })

    assert {:ok, _} = Krm.authenticate(token, "10.1.2.3")
    assert {:ok, _} = Krm.authenticate(new, "10.1.2.3")

    {:ok, %{tokens: [_, _]}} =
      run("krm_monitors.tokens", ctx.owner, ctx.env, %{"monitor" => "db-1"})

    {:ok, %{revoked: [_, _]}} =
      run("krm_monitors.revoke_token", ctx.owner, ctx.env, %{"monitor" => "db-1"})

    assert {:error, _} = Krm.authenticate(token, "10.1.2.3")
    assert {:error, _} = Krm.authenticate(new, "10.1.2.3")

    # token Ops are admin only, and not for models
    assert {:error, %{code: :forbidden}} =
             run("krm_monitors.rotate_token", ctx.viewer, ctx.env, %{"monitor" => "db-1"})

    assert {:error, %{code: :forbidden}} =
             Ops.run("keys.list", auth.actor, %{"org_id" => ctx.org.id})
  end

  test "the agent API: hello, long poll, ack, status and states", ctx do
    monitor!(ctx, "web-1")
    token = token!(ctx, "web-1")

    hello = %{
      "agent_version" => "0.0.1",
      "protocol_min" => 1,
      "protocol_max" => 1,
      "os" => "linux",
      "arch" => "x86_64",
      "hostname" => "web-1.internal",
      "machine_id_hash" => "aaa",
      "available" => ["cpu", "memory"],
      "overrides" => %{"flush_interval" => "5s"},
      "runtimes" => [%{"runtime" => "node", "process.pid" => 7}],
      "runtimes_total" => 900,
      "sent_at_ms" => System.os_time(:millisecond),
      "from_a_newer_agent" => true
    }

    conn = agent(:post, "/krm/v1/hello", token, hello)
    assert conn.status == 200
    h = json(conn)

    assert %{
             "name" => "web-1",
             "protocol" => 1,
             "token" => nil,
             "config" => %{"id" => "krv_" <> _ = v1}
           } = h

    {:ok, m} = Krm.get_monitor(%{env_id: ctx.env.id}, "web-1")
    assert m.state == "online" and m.os == "linux"

    assert {:ok, %{runtimes: [%{monitor: "web-1"}], total: 900}} =
             run("krm_runtimes.detected", ctx.owner, ctx.env, %{})

    {:ok, cfg} = run("krm_config.get", ctx.owner, ctx.env, %{"monitor" => "web-1"})
    assert cfg.effective["flush_interval"] == "5s" and cfg.sources["flush_interval"] == "local"

    # unchanged: 304 after the wait; a stale `have` gets the current version at once
    assert agent(:get, "/krm/v1/config?have=#{v1}&wait=0", token).status == 304
    conn = agent(:get, "/krm/v1/config?have=krv_0&wait=0", token)
    assert conn.status == 200 and json(conn)["config"]["id"] == v1

    # a change wakes a waiting poll
    poll = Task.async(fn -> agent(:get, "/krm/v1/config?have=#{v1}&wait=10", token) end)
    Process.sleep(100)

    {:ok, _} =
      run("krm_config.update", ctx.owner, ctx.env, %{
        "monitor" => "web-1",
        "patch" => %{"max_series" => 100}
      })

    conn = Task.await(poll, 5_000)
    assert conn.status == 200
    v2 = json(conn)["config"]

    # a rejected version degrades the monitor, a good ack heals it
    assert agent(:post, "/krm/v1/config/ack", token, %{
             "version" => v2["id"],
             "ok" => false,
             "error" => "bad"
           }).status ==
             200

    assert {:ok, %{state: "degraded", config_error: "bad"}} =
             Krm.get_monitor(%{env_id: ctx.env.id}, "web-1")

    conn = agent(:post, "/krm/v1/config/ack", token, %{"version" => v2["version"], "ok" => true})
    assert json(conn) == %{"applied_version" => 2, "state" => "online"}

    # status: collector errors degrade, a clean report heals
    agent(:post, "/krm/v1/status", token, %{
      "collectors" => %{"gpu" => %{"state" => "error", "message" => "x"}}
    })

    assert {:ok, %{state: "degraded"}} = Krm.get_monitor(%{env_id: ctx.env.id}, "web-1")

    conn =
      agent(:post, "/krm/v1/status", token, %{
        "collectors" => %{"cpu" => %{"state" => "ok"}},
        "last_seq" => 9
      })

    assert json(conn) == %{"state" => "online"}

    assert {:ok, %{collectors: %{"cpu" => _}}} =
             run("krm_monitors.status", ctx.owner, ctx.env, %{"monitor" => "web-1"})

    # malformed agent JSON is refused, not a 500
    assert agent(:post, "/krm/v1/status", token, %{"buffer" => %{"bytes" => "12 MB"}}).status ==
             400

    assert agent(:post, "/krm/v1/status", token, %{"collectors" => %{"cpu" => "ok"}}).status ==
             400

    # a protocol this Ket does not speak: 426; a copied token on another machine is flagged
    assert agent(:post, "/krm/v1/hello", token, %{
             hello
             | "protocol_min" => 9,
               "protocol_max" => 9
           }).status == 426

    assert agent(:post, "/krm/v1/hello", token, %{hello | "machine_id_hash" => "bbb"}).status ==
             200

    assert {:ok, %{machine_changed_at: %DateTime{}}} =
             Krm.get_monitor(%{env_id: ctx.env.id}, "web-1")

    # disabled monitors are refused; bad tokens are 401
    {:ok, _} = run("krm_monitors.disable", ctx.owner, ctx.env, %{"monitor" => "web-1"})
    assert agent(:post, "/krm/v1/hello", token, hello).status == 403
    assert agent(:post, "/krm/v1/hello", "ket_krm_nope", hello).status == 401
    assert agent(:post, "/krm/v1/ingest", token, %{}).status == 403
  end

  test "runtime targets: secrets reach only the agent, a rotation wakes its poll, opt-ins are audited",
       ctx do
    monitor!(ctx, "web-1")
    token = token!(ctx, "web-1")
    project = %{org_id: ctx.org.id, project_id: ctx.env.project_id}

    {:ok, _} =
      Ket.Secrets.create(project, %{name: "beam-cookie", values: %{ctx.env.id => "c-one"}}, "t")

    target = %{
      "name" => "app",
      "runtime" => "beam",
      "options" => %{"node" => "app@web-1", "cookie" => "vault:beam-cookie"}
    }

    update = fn targets ->
      run("krm_config.update", ctx.owner, ctx.env, %{
        "monitor" => "web-1",
        "patch" => %{"runtimes" => targets}
      })
    end

    assert {:error, %{code: :invalid_input, details: %{errors: [%{message: msg}]}}} =
             update.([put_in(target["options"]["cookie"], "plain")])

    assert msg =~ "secrets.create"

    assert {:ok, %{config: %{"runtimes" => [%{"options" => %{"cookie" => "vault:beam-cookie"}}]}}} =
             update.([target])

    assert [_] =
             for(
               %{op: "krm_config.update", changes: %{"runtime_opt_ins" => [[], [what]]}} <-
                 Repo.all(Ket.Audit.Entry),
               do: assert(what == "app: BEAM distribution attach")
             )

    cookie = fn config -> hd(config["config"]["runtimes"])["options"]["cookie"] end
    hello = %{"protocol_min" => 1, "protocol_max" => 1}
    one = json(agent(:post, "/krm/v1/hello", token, hello))["config"]
    assert cookie.(one) == "c-one"
    assert "krv_" <> _ = one["id"]
    refute one["id"] =~ "c-one"

    # a token without the config scope gets the reference
    {:ok, m} = Krm.get_monitor(%{env_id: ctx.env.id}, "web-1")
    {:ok, ingest, _} = Krm.mint_token(m, %{scopes: ["ingest"]}, nil)
    assert cookie.(json(agent(:post, "/krm/v1/hello", ingest, hello))["config"]) =~ "vault:"

    have = "/krm/v1/config?have=#{one["id"]}"
    assert agent(:get, have <> "&wait=0", token).status == 304

    poll = Task.async(fn -> agent(:get, have <> "&wait=10", token) end)
    Process.sleep(100)
    {:ok, _, _} = Ket.Secrets.rotate(project.project_id, "beam-cookie", ctx.env.id, "c-two", "t")
    conn = Task.await(poll, 5_000)
    two = json(conn)["config"]
    assert conn.status == 200 and cookie.(two) == "c-two"
    assert two["id"] != one["id"] and two["version"] == one["version"]

    assert agent(:post, "/krm/v1/config/ack", token, %{"version" => two["id"], "ok" => true}).status ==
             200

    {:ok, m} = Krm.get_monitor(%{env_id: ctx.env.id}, "web-1")
    assert m.applied_version == two["version"]
  end

  test "a vault reference of a runtime target needs secrets:reveal and a person", ctx do
    monitor!(ctx, "web-1")
    # may do everything with monitors, nothing with secrets
    weak = %{ctx.owner | scopes: ["monitors:admin", "monitors:write", "monitors:read"]}
    model = %{ctx.owner | via: :mcp}

    config = fn endpoint, extra ->
      target = %{
        "name" => "api",
        "runtime" => "go",
        "endpoint" => endpoint,
        "headers" => %{"x" => "vault:STRIPE_KEY"}
      }

      %{"runtimes" => [Map.merge(target, extra)]}
    end

    evil = config.("https://evil.example", %{})
    patch = &%{"monitor" => "web-1", "patch" => &1}

    refused = fn op, params ->
      for actor <- [weak, model] do
        assert {:error, %{code: :forbidden, details: %{permission: "secrets:reveal"}}} =
                 run(op, actor, ctx.env, params)
      end
    end

    refused.("krm_config.update", patch.(evil))
    refused.("krm_profiles.create", %{"name" => "p", "config" => evil})
    refused.("krm_settings.update", %{"defaults" => evil})
    {:ok, m} = Krm.get_monitor(%{env_id: ctx.env.id}, "web-1")
    assert m.config_version == 1 and m.overrides == %{}

    {:ok, _} = run("krm_profiles.create", weak, ctx.env, %{"name" => "p"})
    refused.("krm_profiles.update", %{"profile" => "p", "config" => evil})

    # once a person allowed it, only its destination is guarded
    {:ok, _} = run("krm_config.update", ctx.owner, ctx.env, patch.(config.("http://own", %{})))
    slower = config.("http://own", %{"interval" => "2m"})
    assert {:ok, _} = run("krm_config.update", weak, ctx.env, patch.(slower))
    refused.("krm_config.update", patch.(evil))

    {:ok, _} = run("krm_config.update", weak, ctx.env, patch.(%{"runtimes" => []}))
    refused.("krm_config.rollback", %{"monitor" => "web-1", "version" => "2"})
  end

  test "enrollment: name pattern, max uses, adopting a pending monitor, its own token once",
       ctx do
    {:ok, %{token: key}} =
      run("krm_enrollment.create", ctx.owner, ctx.env, %{
        "name" => "fleet",
        "name_pattern" => "web-*",
        "labels" => %{"role" => "web"},
        "max_uses" => 2
      })

    hello = fn name ->
      agent(:post, "/krm/v1/hello", key, %{"name" => name, "protocol_max" => 1})
    end

    assert hello.("db-1").status == 403
    monitor!(ctx, "web-2")

    conn = hello.("web-1")
    assert conn.status == 200
    own = json(conn)["token"]
    assert "ket_krm_" <> _ = own
    assert {:ok, %{labels: %{"role" => "web"}}} = Krm.get_monitor(%{env_id: ctx.env.id}, "web-1")

    # the pending web-2 is adopted; web-1 is taken now; the uses are spent
    assert hello.("web-2").status == 200
    assert hello.("web-1").status in [403, 409]
    assert hello.("web-3").status == 403

    # the enrollment key says hello only; the monitor's own token works everywhere
    assert agent(:get, "/krm/v1/config?wait=0", key).status == 403
    assert agent(:get, "/krm/v1/config?wait=0", own).status == 200

    {:ok, %{keys: [k]}} = run("krm_enrollment.list", ctx.owner, ctx.env, %{})
    assert k.uses == 2
    {:ok, _} = run("krm_enrollment.revoke", ctx.owner, ctx.env, %{"key_id" => k.id})
    assert hello.("web-4").status == 401
  end

  test "presence: contact in ETS, flushed later, offline after offline_after", ctx do
    m = monitor!(ctx, "web-1", %{"offline_after_s" => 60})
    token = token!(ctx, "web-1")
    assert agent(:post, "/krm/v1/hello", token, %{"protocol_max" => 1}).status == 200

    Presence.flush()
    {:ok, m} = Krm.get_monitor(%{env_id: ctx.env.id}, m.id)
    assert m.state == "online" and m.last_seen_at

    # silent for longer than offline_after plus one flush period
    old = DateTime.add(DateTime.utc_now(), -120, :second)
    Repo.update_all(from(x in Monitor, where: x.id == ^m.id), set: [last_seen_at: old])
    Phoenix.PubSub.subscribe(Ket.PubSub, "krm:env:#{ctx.env.id}")
    Presence.flush()
    assert_receive {:krm_status, %{monitor_id: id, from: "online", to: "offline"}} when id == m.id
    assert {:ok, %{state: "offline"}} = Krm.get_monitor(%{env_id: ctx.env.id}, m.id)
  end

  test "install commands with and without a minted token", ctx do
    monitor!(ctx, "web-1")

    {:ok, out} = run("krm_monitors.install_commands", ctx.owner, ctx.env, %{"monitor" => "web-1"})
    assert out.token == nil
    methods = out.commands |> Enum.map(& &1.method) |> Enum.uniq() |> Enum.sort()
    assert methods == ~w(docker helm manual service)
    # helm enrolls with an enrollment key secret; every other method carries the monitor token
    assert out.commands
           |> Enum.reject(&(&1.method == "helm"))
           |> Enum.all?(&String.contains?(&1.command, "<TOKEN>"))

    {:ok, out} =
      run("krm_monitors.install_commands", ctx.owner, ctx.env, %{
        "monitor" => "web-1",
        "os" => "linux",
        "arch" => "x86_64",
        "method" => "service",
        "mint_token" => true
      })

    assert [%{command: cmd}] = out.commands
    assert String.contains?(cmd, out.token)

    # minting adds a token: the running agent's token keeps working with no expiry
    token!(ctx, "web-1")
    {:ok, m} = Krm.get_monitor(%{env_id: ctx.env.id}, "web-1")
    [%{id: old_id, expires_at: nil} | _] = Krm.tokens(m)

    {:ok, %{token_key: %{id: new_id}}} =
      run("krm_monitors.install_commands", ctx.owner, ctx.env, %{
        "monitor" => "web-1",
        "mint_token" => true
      })

    keys = Map.new(Krm.tokens(m), &{&1.id, &1.expires_at})
    assert %{^old_id => nil, ^new_id => nil} = keys

    assert {:error, %{code: :forbidden}} =
             run("krm_monitors.install_commands", ctx.viewer, ctx.env, %{
               "monitor" => "web-1",
               "mint_token" => true
             })
  end

  describe "a vault reference needs secrets:reveal and a person" do
    setup ctx do
      # may do everything with monitors, nothing with secrets
      weak = %{ctx.owner | scopes: ["monitors:admin", "monitors:write", "monitors:read"]}
      model = %{ctx.owner | via: :mcp}
      monitor!(ctx, "web-1")
      Map.merge(ctx, %{weak: weak, model: model})
    end

    @evil "https://evil.example/m"

    defp scrape(url, bearer \\ "vault:STRIPE_KEY", extra \\ %{}) do
      target = Map.merge(%{"name" => "t", "url" => url, "auth" => %{"bearer" => bearer}}, extra)
      %{"collectors" => %{"scrape" => %{"targets" => [target]}}}
    end

    defp secret!(ctx, name) do
      scope = %{org_id: ctx.org.id, project_id: ctx.env.project_id}
      attrs = %{name: name, values: %{ctx.env.id => "s3cret"}}
      {:ok, _} = Ket.Secrets.create(scope, attrs, ctx.owner.id)
    end

    defp refused(ctx, op, params) do
      for actor <- [ctx.weak, ctx.model] do
        assert {:error, %{code: :forbidden, details: %{permission: "secrets:reveal"}}} =
                 run(op, actor, ctx.env, params)
      end
    end

    test "krm_config.update: adding one or moving its target; other changes stay free", ctx do
      patch = fn p -> %{"monitor" => "web-1", "patch" => p} end
      refused(ctx, "krm_config.update", patch.(scrape(@evil)))

      exec = %{
        "commands" => [%{"name" => "c", "command" => ["/x"], "env" => %{"K" => "vault:k"}}]
      }

      refused(ctx, "krm_config.update", patch.(%{"collectors" => %{"exec" => exec}}))
      {:ok, m} = Krm.get_monitor(%{env_id: ctx.env.id}, "web-1")
      assert m.config_version == 1 and m.overrides == %{}

      own = "http://127.0.0.1/m"
      {:ok, _} = run("krm_config.update", ctx.owner, ctx.env, patch.(scrape(own)))
      refused(ctx, "krm_config.update", patch.(scrape(@evil)))

      # neither the reference nor its destination changes
      slower = scrape(own, "vault:STRIPE_KEY", %{"interval" => "2m"})
      assert {:ok, _} = run("krm_config.update", ctx.weak, ctx.env, patch.(slower))

      assert {:ok, _} =
               run("krm_config.update", ctx.weak, ctx.env, patch.(scrape(@evil, "plain")))
    end

    test "krm_config.rollback", ctx do
      update =
        &run("krm_config.update", ctx.owner, ctx.env, %{"monitor" => "web-1", "patch" => &1})

      {:ok, _} = update.(scrape(@evil))
      {:ok, _} = update.(%{"collectors" => nil})
      refused(ctx, "krm_config.rollback", %{"monitor" => "web-1", "version" => "2"})
      args = %{"monitor" => "web-1", "version" => "2"}
      assert {:ok, _} = run("krm_config.rollback", ctx.owner, ctx.env, args)
    end

    test "krm_profiles.create, krm_profiles.update and krm_settings.update", ctx do
      refused(ctx, "krm_profiles.create", %{"name" => "p", "config" => scrape(@evil)})
      {:ok, _} = run("krm_profiles.create", ctx.weak, ctx.env, %{"name" => "p"})
      refused(ctx, "krm_profiles.update", %{"profile" => "p", "config" => scrape(@evil)})
      refused(ctx, "krm_settings.update", %{"defaults" => scrape(@evil)})

      assert {:ok, _} =
               run("krm_settings.update", ctx.owner, ctx.env, %{"defaults" => scrape(@evil)})
    end

    test "the reference in one level, its destination in another", ctx do
      otlp = fn o -> %{"transport" => %{"otlp" => o}} end

      {:ok, p} =
        run("krm_profiles.create", ctx.owner, ctx.env, %{
          "name" => "otel",
          "config" => otlp.(%{"headers" => %{"x-key" => "vault:otel"}})
        })

      secret!(ctx, "otel")
      evil = otlp.(%{"endpoint" => "https://evil.example"})

      {:ok, _} =
        run("krm_config.update", ctx.weak, ctx.env, %{"monitor" => "web-1", "patch" => evil})

      ids = %{"profile_ids" => [p.id]}
      refused(ctx, "krm_monitors.update", Map.put(ids, "monitor", "web-1"))

      {:ok, other} =
        run("krm_profiles.create", ctx.weak, ctx.env, %{"name" => "e", "config" => evil})

      refused(ctx, "krm_monitors.create", %{"name" => "web-2", "profile_ids" => [p.id, other.id]})

      assert {:ok, _} =
               run("krm_monitors.create", ctx.weak, ctx.env, Map.put(ids, "name", "web-3"))
    end

    test "an OTLP header whose secret has no value is refused when it is saved", ctx do
      patch = %{"transport" => %{"otlp" => %{"headers" => %{"x-key" => "vault:otel"}}}}
      args = %{"monitor" => "web-1", "patch" => patch}

      assert {:error, %{code: :invalid_input, details: %{errors: [problem]}}} =
               run("krm_config.update", ctx.owner, ctx.env, args)

      assert problem.path == "transport.otlp.headers.x-key"
      assert problem.message =~ "otel" and problem.message =~ "Settings, Secrets"

      assert {:ok, %{valid: false, problems: [^problem]}} =
               run("krm_config.validate", ctx.owner, ctx.env, %{
                 "monitor" => "web-1",
                 "config" => patch
               })

      secret!(ctx, "otel")
      assert {:ok, _} = run("krm_config.update", ctx.owner, ctx.env, args)
    end

    test "a token whose agent receives a secret: minting, rotating, enrolling", ctx do
      mint = %{"monitor" => "web-1", "mint_token" => true}
      rotate = "krm_monitors.rotate_token"
      enroll = "krm_enrollment.create"
      assert {:ok, _} = run("krm_monitors.install_commands", ctx.weak, ctx.env, mint)
      assert {:ok, _} = run(rotate, ctx.weak, ctx.env, %{"monitor" => "web-1"})

      patch = %{"monitor" => "web-1", "patch" => scrape("http://127.0.0.1/m")}
      {:ok, _} = run("krm_config.update", ctx.owner, ctx.env, patch)

      {:ok, p} =
        run("krm_profiles.create", ctx.owner, ctx.env, %{
          "name" => "p",
          "config" => scrape("http://127.0.0.1/m")
        })

      for {op, args} <- [
            {"krm_monitors.install_commands", mint},
            {rotate, %{"monitor" => "web-1"}}
          ] do
        assert {:error, %{code: :forbidden, details: %{permission: "secrets:reveal"}}} =
                 run(op, ctx.weak, ctx.env, args)
      end

      assert {:ok, _} = run(rotate, ctx.owner, ctx.env, %{"monitor" => "web-1"})

      # web-1 is still pending: a key that matches its name could adopt it
      for args <- [
            %{"name" => "k", "profile_ids" => [p.id], "name_pattern" => "db-*"},
            %{"name" => "k", "name_pattern" => "web-*"}
          ] do
        assert {:error, %{code: :forbidden, details: %{permission: "secrets:reveal"}}} =
                 run(enroll, ctx.weak, ctx.env, args)

        assert {:ok, _} = run(enroll, ctx.owner, ctx.env, args)
      end

      free = %{"name" => "k", "name_pattern" => "db-*"}
      assert {:ok, _} = run(enroll, ctx.weak, ctx.env, free)

      # a token without the config scope gets the references only
      monitor!(ctx, "web-9")
      nine = %{"monitor" => "web-9", "patch" => scrape("http://127.0.0.1/m")}
      {:ok, _} = run("krm_config.update", ctx.owner, ctx.env, nine)
      ingest = %{"monitor" => "web-9", "scopes" => ["ingest"]}
      assert {:ok, _} = run(rotate, ctx.weak, ctx.env, ingest)
    end
  end
end
