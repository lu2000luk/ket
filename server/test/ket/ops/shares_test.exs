defmodule Ket.Ops.SharesTest do
  # 08 §2.14 (OD-15): public links and embeds. The view runs stored insights with a stubbed ClickHouse executor;
  # the router test goes through `KetWeb.PathDispatch` like production. Shares the rate-limit table: not async.
  use Ket.RepoCase, async: false

  alias Ket.{Actor, Error, Keys, Ops, Tenancy}
  alias Ket.Ingest.RateLimit
  alias Ket.Insights.{Dashboards, Shares}
  alias Ket.Query.Result
  alias Ket.Tenancy.{Member, ProjectGrant}

  setup do
    {:ok, org} = Tenancy.create_org(%{slug: "acme", name: "Acme"})
    {:ok, p} = Tenancy.create_project(%{org_id: org.id, slug: "app", name: "App"})

    {:ok, env} =
      Tenancy.create_environment(%{project_id: p.id, slug: "prod", name: "P", kind: :production})

    mem = Repo.insert!(%Member{email: "a#{System.unique_integer([:positive])}@b.c"})
    Repo.insert!(%ProjectGrant{project_id: p.id, member_id: mem.id, role: "project_admin"})
    actor = %Actor{kind: :member, id: mem.id, org_id: org.id, request_id: "req-1"}

    {:ok, trend} =
      Ops.run("insights.create", actor, %{
        "project_id" => p.id,
        "name" => "Signups",
        "query" => %{
          "kind" => "trends",
          "date_range" => %{"from" => "-30d"},
          "series" => [%{"event" => "signup", "math" => "total"}],
          "filters" => [%{"scope" => "event", "prop" => "plan", "op" => "eq", "value" => "pro"}]
        }
      })

    {:ok, sql} =
      Ops.run("insights.create", actor, %{
        "project_id" => p.id,
        "name" => "Orders",
        "query" => %{"kind" => "sql", "query" => "SELECT count() AS orders FROM events"}
      })

    {:ok, d} =
      Ops.run("dashboards.create", actor, %{
        "project_id" => p.id,
        "name" => "Growth",
        "tiles" => [
          %{"id" => "chart", "type" => "insight", "insight_id" => trend.id},
          %{"id" => "num", "type" => "stat", "insight_id" => trend.id},
          %{"id" => "orders", "type" => "insight", "insight_id" => sql.id},
          %{"id" => "notes", "type" => "text", "text" => "## Notes"}
        ],
        "variables" => %{"range" => "30d"}
      })

    %{org: org, p: p, env: env, actor: actor, trend: trend.id, sql: sql.id, dash: d.id}
  end

  defp create(c, params),
    do: Ops.run("shares.create", c.actor, Map.put(params, "env_id", c.env.id))

  defp share_actor(s),
    do: %Actor{
      kind: :share,
      id: s.id,
      org_id: s.org_id,
      env_ids: [s.env_id],
      scopes: ["insights:read"],
      request_id: "r"
    }

  defp view(c, token, extra \\ %{}, opts \\ []) do
    {:ok, s} = Shares.authenticate(token)
    params = Map.merge(%{"token" => token, "env_id" => c.env.id}, extra)
    Ops.run("shares.view", share_actor(s), params, opts)
  end

  defp exec(test) do
    fn compiled, _opts ->
      send(test, {:sql, compiled})
      {:ok, %Result{rows: [], meta: %{}}}
    end
  end

  # one trends row per email: [series, breakdown, ts, bucket, value]
  defp emails(test) do
    ts = DateTime.utc_now() |> DateTime.to_date() |> DateTime.new!(~T[00:00:00])
    bucket = Calendar.strftime(ts, "%Y-%m-%dT%H:%M:%S+0000")

    fn compiled, _opts ->
      send(test, {:sql, compiled})

      rows =
        for {e, n} <- [{"a@x.io", 2}, {"b@x.io", 1}], do: [0, e, DateTime.to_unix(ts), bucket, n]

      {:ok, %Result{rows: rows, meta: %{}}}
    end
  end

  # every statement the stubbed executor got, as text
  defp sent(acc \\ "") do
    receive do
      {:sql, c} -> sent(acc <> inspect(c))
    after
      0 -> acc
    end
  end

  test "create a link, list it, view the layout, revoke it", c do
    assert {:ok, %{token: "ket_shr_" <> rest = token, url: url, embed_secret: nil, share: share}} =
             create(c, %{"target_type" => "dashboard", "target_id" => c.dash})

    assert byte_size(rest) == 43
    assert String.ends_with?(url, "/s/" <> token)
    assert %{mode: "link", status: "active", target_name: "Growth", signed: false} = share
    assert share.token_hint == String.slice(token, -4, 4)

    assert {:ok, %{shares: [%{id: id}], next: nil}} =
             Ops.run("shares.list", c.actor, %{"org_id" => c.org.id, "env_id" => c.env.id})

    assert {:ok, %{target: target, range: "30d", ranges: ["1h", "24h", "7d", "30d", "90d"]}} =
             view(c, token)

    assert %{type: "dashboard", name: "Growth", tiles: tiles} = target
    assert [%{id: "chart", available: true}, %{id: "num", available: true}, orders, notes] = tiles
    assert %{id: "orders", available: false} = orders
    assert %{id: "notes", available: true, text: "## Notes"} = notes
    # query definitions never leave the server
    refute Map.has_key?(hd(tiles).insight, :query)

    assert {:ok, %{status: "revoked"}} =
             Ops.run("shares.revoke", c.actor, %{"env_id" => c.env.id, "id" => id})

    assert :error = Shares.authenticate(token)

    assert {:ok, %{shares: []}} =
             Ops.run("shares.list", c.actor, %{"org_id" => c.org.id, "env_id" => c.env.id})

    assert {:ok, %{shares: [%{status: "revoked"}]}} =
             Ops.run("shares.list", c.actor, %{
               "org_id" => c.org.id,
               "project_id" => c.p.id,
               "include_revoked" => true
             })
  end

  test "a tile runs its stored insight with the locked filters; SQL tiles do not run", c do
    {:ok, %{token: token}} =
      create(c, %{
        "target_type" => "dashboard",
        "target_id" => c.dash,
        "locked_filters" => [
          %{"scope" => "event", "prop" => "tenant", "op" => "eq", "value" => "t-42"}
        ]
      })

    assert {:ok, %{result: %{kind: "trends"}}} =
             view(c, token, %{"tile_id" => "chart"}, executor: exec(self()))

    assert sent() =~ "t-42"

    assert {:error, %Error{code: :invalid_input}} = view(c, token, %{"tile_id" => "orders"})
    assert {:error, %Error{code: :not_found}} = view(c, token, %{"tile_id" => "nope"})
  end

  test "query_for merges ranges, intervals, filters and the stat comparison" do
    q = %{"kind" => "trends", "filters" => [%{"prop" => "a"}], "viz" => %{"type" => "bar"}}
    f = [%{"prop" => "tenant", "op" => "eq", "value" => "x"}]

    assert %{
             "date_range" => %{"from" => "-24h"},
             "interval" => "hour",
             "filters" => [%{"prop" => "a"}, %{"prop" => "tenant"}],
             "compare" => "previous_period"
           } = out = Shares.query_for(q, %{range: "24h", filters: f, compare: true})

    refute Map.has_key?(out, "viz")
    assert %{"interval" => "week"} = Shares.query_for(q, %{range: "90d", interval: "week"})
    refute Map.has_key?(Shares.query_for(%{"kind" => "paths"}, %{range: "7d"}), "interval")
  end

  test "ranges stay within max_range_days", c do
    {:ok, %{token: token}} =
      create(c, %{"target_type" => "insight", "target_id" => c.trend, "max_range_days" => 7})

    # the dashboard default is not there for an insight share: 7d
    assert {:ok,
            %{range: "7d", ranges: ["1h", "24h", "7d"], target: %{type: "insight", tiles: [_]}}} =
             view(c, token)

    assert {:error, %Error{code: :invalid_input}} = view(c, token, %{"range" => "30d"})
  end

  test "SQL insights, bad origins and origins on links are refused", c do
    assert {:error, %Error{code: :invalid_input}} =
             create(c, %{"target_type" => "insight", "target_id" => c.sql})

    assert {:error, %Error{code: :invalid_input}} =
             create(c, %{
               "target_type" => "dashboard",
               "target_id" => c.dash,
               "mode" => "embed",
               "allowed_origins" => ["https://a.example.com/path"]
             })

    assert {:error, %Error{code: :invalid_input}} =
             create(c, %{
               "target_type" => "dashboard",
               "target_id" => c.dash,
               "allowed_origins" => ["https://a.example.com"]
             })

    assert {:error, %Error{code: :not_found}} =
             create(c, %{"target_type" => "dashboard", "target_id" => c.trend})
  end

  test "signed embeds need a valid, fresh signature; signed filters are added", c do
    {:ok, %{token: token, embed_secret: key, share: share}} =
      create(c, %{
        "target_type" => "dashboard",
        "target_id" => c.dash,
        "mode" => "embed",
        "allowed_origins" => ["https://admin.example.com"],
        "signed" => true
      })

    assert share.signed
    {:ok, s} = Shares.authenticate(token)
    assert Shares.frame_ancestors(s) == "frame-ancestors https://admin.example.com"

    assert {:error, %Error{code: :not_found}} = view(c, token)

    exp = System.os_time(:second) + 600
    f = Base.url_encode64(Jason.encode!(%{"tenant" => "t-7"}), padding: false)
    sig = Shares.sign(key, token, exp, f)
    signed = %{"exp" => exp, "filters" => f, "sig" => sig}

    assert {:ok, %{target: %{name: "Growth"}}} = view(c, token, signed)

    assert {:ok, %{result: %{kind: "trends"}}} =
             view(c, token, Map.put(signed, "tile_id", "chart"), executor: exec(self()))

    assert sent() =~ "t-7"

    # tampered filters, a wrong key, an expiry past 24 h
    other = Base.url_encode64(Jason.encode!(%{"tenant" => "t-8"}), padding: false)
    assert {:error, %Error{code: :not_found}} = view(c, token, %{signed | "filters" => other})

    assert {:error, %Error{code: :not_found}} =
             view(c, token, %{signed | "sig" => Shares.sign("nope", token, exp, f)})

    far = exp + 2 * 86_400

    assert {:error, %Error{code: :not_found}} =
             view(c, token, %{signed | "exp" => far, "sig" => Shares.sign(key, token, far, f)})
  end

  test "embed origins take *, wildcard subdomains and ports; frame-ancestors lists them", c do
    for o <- [
          "https://a.example.com/x",
          "ftp://a.com",
          "https://a.com x",
          "https://a.com;",
          "*.example.com"
        ],
        do: refute(Shares.origin?(o), o)

    for o <- ["*", "https://*.example.com", "http://localhost:5180", "https://[::1]:8443"],
        do: assert(Shares.origin?(o), o)

    {:ok, %{token: token}} =
      create(c, %{
        "target_type" => "dashboard",
        "target_id" => c.dash,
        "mode" => "embed",
        "allowed_origins" => ["*", "https://*.example.com"]
      })

    {:ok, s} = Shares.authenticate(token)
    assert Shares.frame_ancestors(s) == "frame-ancestors * https://*.example.com"
  end

  test "embeds need an origin; locked filters are validated at create", c do
    embed = %{"target_type" => "dashboard", "target_id" => c.dash, "mode" => "embed"}
    assert {:error, %Error{code: :invalid_input}} = create(c, embed)

    assert {:error, %Error{code: :invalid_input}} =
             create(c, Map.put(embed, "allowed_origins", []))

    bad = [%{"scope" => "event", "prop" => "tenant", "op" => "nope", "value" => "x"}]

    assert {:error, %Error{code: :invalid_input, message: "filters: " <> _}} =
             create(c, %{
               "target_type" => "dashboard",
               "target_id" => c.dash,
               "locked_filters" => bad
             })

    assert {:error, %Error{code: :invalid_input}} =
             create(c, %{
               "target_type" => "dashboard",
               "target_id" => c.dash,
               "locked_filters" => [%{"scope" => "event", "op" => "eq", "value" => "x"}]
             })
  end

  test "an expired share is not found", c do
    {:ok, %{token: token, share: %{id: id}}} =
      create(c, %{"target_type" => "dashboard", "target_id" => c.dash})

    past = DateTime.add(DateTime.utc_now(), -1, :second)
    Repo.update_all(from(s in Shares, where: s.id == ^id), set: [expires_at: past])

    assert :error = Shares.authenticate(token)

    assert {:ok, %{shares: [%{status: "expired"}]}} =
             Ops.run("shares.list", c.actor, %{"org_id" => c.org.id, "env_id" => c.env.id})
  end

  test "shares.list: status is exact (revoked rows never count as active or expired), q matches label or name",
       c do
    {:ok, %{share: %{id: active}}} =
      create(c, %{"target_type" => "dashboard", "target_id" => c.dash})

    {:ok, %{share: %{id: expired}}} =
      create(c, %{"target_type" => "insight", "target_id" => c.trend, "label" => "Partner"})

    {:ok, %{share: %{id: revoked}}} =
      create(c, %{"target_type" => "dashboard", "target_id" => c.dash})

    past = DateTime.add(DateTime.utc_now(), -1, :second)
    Repo.update_all(from(s in Shares, where: s.id == ^expired), set: [expires_at: past])
    {:ok, _} = Ops.run("shares.revoke", c.actor, %{"env_id" => c.env.id, "id" => revoked})

    list = fn extra ->
      {:ok, %{shares: rows, total: total}} =
        Ops.run(
          "shares.list",
          c.actor,
          Map.merge(%{"org_id" => c.org.id, "project_id" => c.p.id}, extra)
        )

      {Enum.map(rows, & &1.id), total}
    end

    for revoked? <- [false, true] do
      assert {[^active], 1} = list.(%{"status" => "active", "include_revoked" => revoked?})
      assert {[^expired], 1} = list.(%{"status" => "expired", "include_revoked" => revoked?})
    end

    assert {[^revoked], 1} = list.(%{"status" => "revoked"})
    assert {_, 3} = list.(%{"include_revoked" => true})
    assert {[^expired], 1} = list.(%{"q" => "PARTN"})
    assert {[^expired], 1} = list.(%{"q" => "signups"})
    assert {[^active], 1} = list.(%{"q" => "growth"})
    assert {[], 0} = list.(%{"q" => "growth", "mode" => "embed"})

    # a dashboard of the same name in another org does not match this org's shares
    {:ok, org2} = Tenancy.create_org(%{slug: "other", name: "Other"})
    {:ok, p2} = Tenancy.create_project(%{org_id: org2.id, slug: "app", name: "App"})
    mem2 = Repo.insert!(%Member{email: "z#{System.unique_integer([:positive])}@b.c"})
    Repo.insert!(%ProjectGrant{project_id: p2.id, member_id: mem2.id, role: "project_admin"})
    actor2 = %Actor{kind: :member, id: mem2.id, org_id: org2.id, request_id: "req-2"}
    {:ok, _} = Ops.run("dashboards.create", actor2, %{"project_id" => p2.id, "name" => "Growth"})
    assert {[^active], 1} = list.(%{"q" => "growth"})
  end

  test "a share is revoked only through its own environment", c do
    {:ok, other} =
      Tenancy.create_environment(%{
        project_id: c.p.id,
        slug: "dev",
        name: "D",
        kind: :development
      })

    {:ok, %{token: token, share: %{id: id}}} =
      create(c, %{"target_type" => "dashboard", "target_id" => c.dash})

    assert {:error, %Error{code: :not_found}} =
             Ops.run("shares.revoke", c.actor, %{"env_id" => other.id, "id" => id})

    assert {:ok, _} = Shares.authenticate(token)
  end

  test "a share actor runs shares.view and nothing else", c do
    {:ok, %{token: token}} = create(c, %{"target_type" => "dashboard", "target_id" => c.dash})
    {:ok, s} = Shares.authenticate(token)

    for {name, input} <- [
          {"dashboards.list", %{"project_id" => c.p.id}},
          {"insights.query",
           %{
             "env_id" => c.env.id,
             "query" => %{"kind" => "trends", "series" => [%{"event" => "signup"}]}
           }}
        ] do
      assert {:error, %Error{code: :forbidden}} = Ops.run(name, share_actor(s), input),
             "#{name} ran for a share actor"
    end
  end

  test "a dashboard turned private serves only its owner's links", c do
    {:ok, %{token: token}} = create(c, %{"target_type" => "dashboard", "target_id" => c.dash})

    # the link's creator made it private: still theirs to share
    assert {:ok, %{private: true}} =
             Ops.run("dashboards.update", c.actor, %{
               "project_id" => c.p.id,
               "id" => c.dash,
               "private" => true
             })

    assert {:ok, %{target: %{name: "Growth"}}} = view(c, token)

    # another member's private dashboard: the old link stops serving it
    Repo.update_all(from(d in Dashboards, where: d.id == ^c.dash), set: [owner_id: "mem_other"])
    assert {:error, %Error{code: :not_found}} = view(c, token)
  end

  test "at most 4 queries of one share run at once" do
    id = "shl_slot_#{System.unique_integer([:positive])}"
    nest = fn f, n -> Shares.slot(id, fn -> if n == 1, do: :ran, else: f.(f, n - 1) end) end

    assert nest.(nest, 4) == :ran
    assert {:error, %Error{code: :rate_limited}} = nest.(nest, 5)
  end

  defp export(c, token, extra, opts \\ []) do
    {:ok, s} = Shares.authenticate(token)
    params = Map.merge(%{"token" => token, "env_id" => c.env.id}, extra)
    Ops.run("shares.export", share_actor(s), params, opts)
  end

  test "downloads are off by default; allowed formats are stored and checked", c do
    {:ok, %{share: share}} = create(c, %{"target_type" => "insight", "target_id" => c.trend})
    assert %{allow_export: false, export_formats: ["csv", "png"]} = share

    assert {:ok, %{share: %{allow_export: true, export_formats: ["csv", "xlsx"]}}} =
             create(c, %{
               "target_type" => "insight",
               "target_id" => c.trend,
               "allow_export" => true,
               "export_formats" => ["xlsx", "csv", "xlsx"]
             })

    assert {:error, %Error{code: :invalid_input}} =
             create(c, %{
               "target_type" => "insight",
               "target_id" => c.trend,
               "allow_export" => true,
               "export_formats" => ["json"]
             })
  end

  test "a link without allow_export cannot export (not_found); formats outside the list are refused",
       c do
    {:ok, %{token: off}} = create(c, %{"target_type" => "dashboard", "target_id" => c.dash})

    assert {:error, %Error{code: :not_found}} =
             export(c, off, %{"tile_id" => "chart", "format" => "csv"})

    # the view tells the page there is nothing to download
    assert {:ok, %{share: %{export_formats: []}}} = view(c, off)

    {:ok, %{token: on}} =
      create(c, %{
        "target_type" => "dashboard",
        "target_id" => c.dash,
        "allow_export" => true,
        "export_formats" => ["csv"]
      })

    assert {:ok, %{share: %{export_formats: ["csv"]}}} = view(c, on)

    for f <- ["xlsx", "svg", "png"] do
      assert {:error, %Error{code: :invalid_input, message: "this link exports csv"}} =
               export(c, on, %{"tile_id" => "chart", "format" => f})
    end

    # SQL and text tiles stay unavailable, unknown tiles are not found
    assert {:error, %Error{code: :invalid_input}} =
             export(c, on, %{"tile_id" => "orders", "format" => "csv"})

    assert {:error, %Error{code: :not_found}} =
             export(c, on, %{"tile_id" => "nope", "format" => "csv"})
  end

  test "a share token runs shares.export, but a signed embed needs its signature there too", c do
    {:ok, %{token: token}} =
      create(c, %{
        "target_type" => "dashboard",
        "target_id" => c.dash,
        "mode" => "embed",
        "allowed_origins" => ["https://a.example.com"],
        "signed" => true,
        "allow_export" => true
      })

    assert {:error, %Error{code: :not_found}} =
             export(c, token, %{"tile_id" => "chart", "format" => "csv"})
  end

  test "export renders take their own 4 slots per share" do
    id = "shl_slot_x#{System.unique_integer([:positive])}"

    nest = fn f, n ->
      Shares.slot(id, :share_export, fn -> if n == 1, do: :ran, else: f.(f, n - 1) end)
    end

    # a view slot does not count against the export slots
    assert Shares.slot(id, fn -> nest.(nest, 4) end) == :ran
    assert {:error, %Error{code: :rate_limited}} = nest.(nest, 5)
  end

  describe "an allowed link exports" do
    @describetag :workerd
    @describetag :tmp_dir

    setup %{tmp_dir: tmp} do
      boot = Application.get_env(:ket, :boot, [])

      Application.put_env(
        :ket,
        :boot,
        Keyword.put(boot, :secret_key_base, String.duplicate("k", 64))
      )

      Application.put_env(:ket, Ket.Storage, root: tmp)

      on_exit(fn ->
        Application.put_env(:ket, :boot, boot)
        Application.delete_env(:ket, Ket.Storage)
      end)

      start_runtime()
    end

    # the render worker (tables and charts) runs on the scripts runtime: one default and one sandbox process
    defp start_runtime do
      dir = Path.join(System.tmp_dir!(), "ket-share-export-#{System.unique_integer([:positive])}")
      File.mkdir_p!(dir)
      File.chmod!(dir, 0o700)
      on_exit(fn -> File.rm_rf(dir) end)

      env =
        Map.merge(
          %{
            "KET_WORKERD_PROCS" => "1",
            "KET_SCRIPTS_SANDBOX_PROCS" => "1",
            "KET_WORKERD_MODE" => "nocgroup"
          },
          Map.take(System.get_env(), ["KET_WORKERD_BIN"])
        )

      me = self()
      id = make_ref()

      :telemetry.attach(
        id,
        [:ket, :scripts, :proc, :ready],
        fn _, _, _, _ -> send(me, :proc_ready) end,
        nil
      )

      on_exit(fn -> :telemetry.detach(id) end)
      {:ok, boot} = Ket.Config.from_env(env)
      start_supervised!({Ket.Scripts.Runtime, Keyword.put(boot, :runtime_dir, dir)})
      for _ <- 1..2, do: assert_receive(:proc_ready, 10_000)
      :ok
    end

    test "a masked CSV, recorded and audited with the link as the actor", c do
      {:ok, _, _} = Ket.Events.update_property(c.p.id, "email", %{pii: "hash"})

      {:ok, by_email} =
        Ops.run("insights.create", c.actor, %{
          "project_id" => c.p.id,
          "name" => "By email",
          "query" => %{
            "kind" => "trends",
            "date_range" => %{"from" => "-30d"},
            "series" => [%{"event" => "signup", "math" => "total"}],
            "breakdown" => %{"scope" => "event", "prop" => "email"}
          }
        })

      {:ok, %{token: token, share: %{id: id}}} =
        create(c, %{
          "target_type" => "insight",
          "target_id" => by_email.id,
          "allow_export" => true,
          "locked_filters" => [
            %{"scope" => "event", "prop" => "tenant", "op" => "eq", "value" => "t-42"}
          ]
        })

      assert {:ok, %{status: "done", content_type: "text/csv", url: url} = out} =
               export(c, token, %{"format" => "csv", "inline" => true}, executor: emails(self()))

      csv = Base.decode64!(out.content_base64)
      refute csv =~ "@x.io"
      assert csv =~ "[pii 1]" and csv =~ "[pii 2]"
      assert url =~ "/api/v1/objects/"
      # untrusted viewers: the file and its link last an hour, not 7 days
      assert DateTime.diff(out.expires_at, DateTime.utc_now()) in 3500..3600
      # the stored query: the locked filters ran
      assert sent() =~ "t-42"

      assert %{created_by: ^id, source: %{"mask" => ["email"]}, expires_at: exp} =
               Repo.get!(Ket.Pipelines.AdhocExport, out.export_id)

      assert DateTime.diff(exp, DateTime.utc_now()) in 3500..3600

      assert [%{actor_kind: "share", actor_id: ^id, changes: %{"format" => [nil, "csv"]}}] =
               Repo.all(
                 from(a in Ket.Audit.Entry,
                   where: a.op == "read:shares.export" and a.env_id == ^c.env.id
                 )
               )
    end
  end

  test "members without dashboards:share cannot create or list", c do
    m = Repo.insert!(%Member{email: "v#{System.unique_integer([:positive])}@b.c"})
    Repo.insert!(%ProjectGrant{project_id: c.p.id, member_id: m.id, role: "developer"})
    dev = %Actor{kind: :member, id: m.id, org_id: c.org.id, request_id: "r"}

    assert {:error, %Error{code: :forbidden}} =
             Ops.run("shares.create", dev, %{
               "env_id" => c.env.id,
               "target_type" => "dashboard",
               "target_id" => c.dash
             })
  end

  describe "POST /api/v1/shares/view" do
    defp post(body, ip \\ {127, 0, 0, 1}) do
      conn =
        Plug.Test.conn(
          :post,
          "/api/v1/shares/view",
          if(is_binary(body), do: body, else: Jason.encode!(body))
        )

      %{conn | remote_ip: ip}
      |> Plug.Conn.put_req_header("content-type", "application/json")
      |> KetWeb.PathDispatch.call(KetWeb.PathDispatch.init([]))
    end

    # a fresh IP per test: the rate-limit table is shared
    defp fresh_ip, do: {10, 77, rem(System.unique_integer([:positive]), 250), 1}

    test "per-token and per-IP budgets; the IP one also counts unknown tokens", c do
      {:ok, %{token: token, share: %{id: id}}} =
        create(c, %{"target_type" => "dashboard", "target_id" => c.dash})

      ip = fresh_ip()
      assert post(%{"token" => token}, ip).status == 200

      # the token's bucket (10/s, burst 200) drained: 429 with retry-after
      {:ok, _, _} = RateLimit.check_api({:share, id}, 199, {10, 200})
      conn = post(%{"token" => token}, fresh_ip())
      assert conn.status == 429
      assert [_] = Plug.Conn.get_resp_header(conn, "retry-after")

      # the IP's bucket drained: even an unknown token is 429, not a DB lookup
      ip = fresh_ip()
      peer = ip |> :inet.ntoa() |> to_string()
      {:ok, _, _} = RateLimit.check_api({:share_ip, peer}, 200, {5, 200})
      assert post(%{"token" => "ket_shr_" <> String.duplicate("b", 43)}, ip).status == 429
    end

    defp post_export(body, ip) do
      conn = Plug.Test.conn(:post, "/api/v1/shares/export", Jason.encode!(body))

      %{conn | remote_ip: ip}
      |> Plug.Conn.put_req_header("content-type", "application/json")
      |> KetWeb.PathDispatch.call(KetWeb.PathDispatch.init([]))
    end

    test "POST /api/v1/shares/export: 404 without allow_export, 10 per minute per token", c do
      {:ok, %{token: off}} = create(c, %{"target_type" => "dashboard", "target_id" => c.dash})
      conn = post_export(%{"token" => off, "tile_id" => "chart", "format" => "csv"}, fresh_ip())
      assert conn.status == 404, conn.resp_body

      {:ok, %{token: on, share: %{id: id}}} =
        create(c, %{"target_type" => "dashboard", "target_id" => c.dash, "allow_export" => true})

      # a format the link does not allow: refused by the Op, after the limits
      conn = post_export(%{"token" => on, "tile_id" => "chart", "format" => "pdf"}, fresh_ip())
      assert conn.status == 400, conn.resp_body

      # the bucket holds 10; that call took one
      for _ <- 1..9, do: assert(:ok = RateLimit.check_share_export(id))
      conn = post_export(%{"token" => on, "tile_id" => "chart", "format" => "csv"}, fresh_ip())
      assert conn.status == 429
      assert [_] = Plug.Conn.get_resp_header(conn, "retry-after")
    end

    test "bodies over 16 KiB are refused", c do
      {:ok, %{token: token}} = create(c, %{"target_type" => "dashboard", "target_id" => c.dash})
      big = Jason.encode!(%{"token" => token, "pad" => String.duplicate("x", 20_000)})
      assert post(big, fresh_ip()).status == 413
    end

    test "shares.view is refused inside a batch", c do
      {:ok, %{token: token}} = create(c, %{"target_type" => "dashboard", "target_id" => c.dash})
      {:ok, sk, _} = Keys.issue(%{kind: :sk, org_id: c.org.id, env_id: c.env.id, name: "sk"})

      body = %{ops: [%{name: "shares.view", input: %{token: token}}]}

      conn =
        Plug.Test.conn(:post, "/api/v1/batch", Jason.encode!(body))
        |> Plug.Conn.put_req_header("content-type", "application/json")
        |> Plug.Conn.put_req_header("authorization", "Bearer " <> sk)
        |> KetWeb.PathDispatch.call(KetWeb.PathDispatch.init([]))

      assert conn.status == 200, conn.resp_body

      assert %{"results" => [%{"error" => %{"code" => "invalid_input"}}]} =
               Jason.decode!(conn.resp_body)
    end

    test "the token is the credential; unknown and revoked tokens are 404", c do
      {:ok, %{token: token, share: %{id: id}}} =
        create(c, %{"target_type" => "dashboard", "target_id" => c.dash})

      conn = post(%{"token" => token})
      assert conn.status == 200, conn.resp_body
      assert %{"target" => %{"name" => "Growth"}} = Jason.decode!(conn.resp_body)
      assert ["no-store"] = Plug.Conn.get_resp_header(conn, "cache-control")

      assert post(%{}).status == 401
      assert post(%{"token" => "ket_shr_" <> String.duplicate("a", 43)}).status == 404

      {:ok, _} = Ops.run("shares.revoke", c.actor, %{"env_id" => c.env.id, "id" => id})
      assert post(%{"token" => token}).status == 404
    end
  end
end
