defmodule Ket.GrafanaTest do
  # Grafana dashboards (26 §17, roadmap #559) against `Ket.Test.FakeGrafana`: data source provisioning with a
  # minted read key, generate, sync and versions, drift under each policy, throttling, delete, the hourly job,
  # Live push frames, and a golden per generated dashboard. App env and the LivePush node singleton: not async.
  use Ket.RepoCase, async: false

  alias Ket.{Grafana, Keys, Ops}
  alias Ket.Grafana.{Dashboard, Generate, LivePush}
  alias Ket.Integrations.Integration
  alias Ket.Integrations.Kinds.Grafana, as: Kind
  alias Ket.Krm.{Ingest, Monitor}
  alias Ket.Obs.PromQL.Parser
  alias Ket.Test.{ConnectorsFixture, FakeGrafana}

  @goldens Path.expand("../fixtures/grafana/generated", __DIR__)
  @update System.get_env("KET_GOLDEN_UPDATE") == "1"
  @env_id "env_01h455vb4pex5vsknk084sn02q"

  setup do
    c = ConnectorsFixture.tenancy()
    fake = FakeGrafana.start()
    Application.put_env(:ket, Kind, allow_hosts: ["127.0.0.1"])

    on_exit(fn ->
      Application.delete_env(:ket, Kind)
      FakeGrafana.stop(fake)
    end)

    {:ok, _} =
      Ops.run("integrations.create", c.admin, %{
        org_id: c.org,
        project_id: c.project,
        kind: "grafana",
        name: "grafana",
        config: %{"url" => fake.url, "ket_url" => "https://ket.example.com"},
        credentials: %{"token" => FakeGrafana.token()}
      })

    Map.put(c, :fake, fake)
  end

  defp op(c, name, input), do: Ops.run(name, c.admin, Map.put(input, :env_id, c.env))

  defp target(c),
    do: %{
      org_id: c.org,
      project_id: c.project,
      env_id: c.env,
      env: Ket.Tenancy.get_environment(c.env)
    }

  defp inst(c), do: elem(Grafana.install(target(c), "grafana"), 1)

  defp ds_token(c) do
    "Bearer " <> token =
      FakeGrafana.state(c.fake).datasources["ket-prom-#{c.env}"]["secureJsonData"][
        "httpHeaderValue1"
      ]

    token
  end

  defp row(c, key), do: Repo.get_by!(Dashboard, env_id: c.env, key: key)
  defp action(results, key), do: Enum.find(results, &(&1.key == key)).action

  defp generated(c) do
    assert {:ok, %{created: n, results: results}} =
             op(c, "grafana_dashboards.generate", %{integration: "grafana"})

    {n, results}
  end

  describe "generated JSON" do
    test "a golden per dashboard, every runtime and Live panels on" do
      ctx = %{
        env_id: @env_id,
        links: %{
          "nodes" => "https://ket.example.com/acme/app/prod/nodes",
          "traces" => "https://ket.example.com/acme/app/prod/traces",
          "logs" => "https://ket.example.com/acme/app/prod/logs",
          "ai" => "https://ket.example.com/acme/app/prod/ai",
          "scripts" => "https://ket.example.com/acme/app/prod/scripts"
        },
        runtimes: Generate.runtimes(),
        live: %{stream: Generate.stream(@env_id), metrics: ["system.cpu.utilization"]}
      }

      dashboards = Generate.dashboards(ctx)
      assert Enum.map(dashboards, & &1.key) == Generate.keys(Generate.runtimes())

      for d <- dashboards do
        assert String.length(d.uid) <= 40
        path = Path.join(@goldens, d.key <> ".json")
        json = Generate.encode(d.json, pretty: true) <> "\n"

        if @update do
          File.mkdir_p!(@goldens)
          File.write!(path, json)
        else
          assert File.read!(path) == json,
                 "#{d.key} differs from its golden (KET_GOLDEN_UPDATE=1 rewrites it)"
        end

        decoded = Jason.decode!(json)
        assert decoded["uid"] == d.uid
        assert "ket" in decoded["tags"]
        assert decoded["panels"] != []
      end

      # the hash is stable across key order
      d = hd(dashboards)
      assert Generate.hash(d.json) == Generate.hash(Jason.decode!(Generate.encode(d.json)))
    end

    # 27 §8.4 (#565), 28 §15.4 (#585): the platform dashboards read their job's series by the PromQL API's names
    for {platform, second} <- [railway: "railway-service", cloudflare: "cloudflare-worker"] do
      @platform platform
      @second second

      test "the #{platform} dashboards: a golden each, only with #{platform} on",
        do: platform_goldens(@platform, @second)
    end

    defp platform_goldens(platform, second) do
      name = to_string(platform)
      ctx = %{env_id: @env_id, links: %{"nodes" => "https://ket.example.com/acme/app/prod/nodes"}}
      refute Enum.any?(Generate.dashboards(ctx), &String.starts_with?(&1.key, name))

      found =
        ctx
        |> Map.put(platform, true)
        |> Generate.dashboards()
        |> Enum.filter(&String.starts_with?(&1.key, name))

      assert Enum.map(found, & &1.key) == [name, second]

      for d <- found do
        path = Path.join(@goldens, d.key <> ".json")
        json = Generate.encode(d.json, pretty: true) <> "\n"

        if @update,
          do: File.write!(path, json),
          else: assert(File.read!(path) == json, "#{d.key} differs from its golden")

        exprs = for p <- d.json["panels"], t <- p["targets"], do: t["expr"]
        assert Enum.all?(exprs, &(&1 =~ ~s(job="#{name}")))
        # Ket's own PromQL API answers every one of them
        for e <- exprs, q = String.replace(e, "$__rate_interval", "5m") do
          assert {:ok, _} = Parser.parse(q)
        end
      end
    end
  end

  describe "data sources" do
    test "created, then updated with a new key; the old key is revoked", c do
      assert {:ok, first} =
               op(c, "grafana_dashboards.provision_datasources", %{integration: "grafana"})

      assert Enum.map(first.datasources, & &1.action) == ~w(created created created)
      assert Enum.map(first.datasources, & &1.type) == ~w(prometheus loki tempo)
      assert first.url == "https://ket.example.com/obs/v1/e/#{c.env}"

      ds = FakeGrafana.state(c.fake).datasources
      prom = ds["ket-prom-#{c.env}"]
      assert prom["url"] == first.url <> "/prometheus"
      assert prom["name"] == "Ket Prometheus app/prod"
      "Bearer " <> token = prom["secureJsonData"]["httpHeaderValue1"]
      assert {:ok, _} = Keys.authenticate(token, "obs")

      assert ds["ket-tempo-#{c.env}"]["jsonData"]["tracesToLogsV2"]["datasourceUid"] ==
               "ket-loki-#{c.env}"

      assert {:ok, second} =
               op(c, "grafana_dashboards.provision_datasources", %{integration: "grafana"})

      assert Enum.map(second.datasources, & &1.action) == ~w(updated updated updated)
      assert second.key_id != first.key_id
      assert :error = Keys.authenticate(token, "obs")

      "Bearer " <> new =
        FakeGrafana.state(c.fake).datasources["ket-prom-#{c.env}"]["secureJsonData"][
          "httpHeaderValue1"
        ]

      assert {:ok, _} = Keys.authenticate(new, "obs")
    end

    test "the caller must hold analytics:read and keys:write", c do
      writer = %{c.admin | scopes: ~w(integrations:read integrations:write)}

      assert {:error, %{code: :forbidden}} =
               Ops.run(
                 "grafana_dashboards.provision_datasources",
                 writer,
                 %{integration: "grafana", env_id: c.env}
               )

      assert inst(c).cursor["grafana_keys"] in [nil, %{}]
    end

    test "removing dashboard_sink or deleting the install revokes the read key", c do
      ids = %{org_id: c.org, project_id: c.project, id: inst(c).id}
      {:ok, _} = op(c, "grafana_dashboards.provision_datasources", %{integration: "grafana"})
      token = ds_token(c)

      assert {:ok, _} =
               Ops.run("integrations.update", c.admin, Map.put(ids, :provides, ["alert_source"]))

      assert :error = Keys.authenticate(token, "obs")
      refute Map.has_key?(Repo.get!(Integration, ids.id).cursor, "grafana_keys")

      {:ok, _} =
        Ops.run("integrations.update", c.admin, Map.put(ids, :provides, ["dashboard_sink"]))

      {:ok, _} = op(c, "grafana_dashboards.provision_datasources", %{integration: "grafana"})
      token = ds_token(c)
      assert {:ok, _} = Keys.authenticate(token, "obs")
      assert {:ok, _} = Ops.run("integrations.delete", c.admin, ids)
      assert :error = Keys.authenticate(token, "obs")
    end

    test "a Grafana failure revokes the new key", c do
      FakeGrafana.fail(c.fake, "/api/datasources")

      assert {:error, %{code: :unavailable}} =
               op(c, "grafana_dashboards.provision_datasources", %{integration: "grafana"})

      assert inst(c).cursor["grafana_keys"] in [nil, %{}]
    end
  end

  describe "generate and sync" do
    test "the folder and every dashboard are created, then unchanged", c do
      assert {:ok, preview} = op(c, "grafana_dashboards.preview", %{integration: "grafana"})
      assert Enum.all?(preview.dashboards, &(not &1.exists))
      assert length(preview.product_metrics) == 8

      assert {:ok, %{created: 9, metrics_created: metrics, results: results}} =
               op(c, "grafana_dashboards.generate", %{
                 integration: "grafana",
                 create_metrics: true
               })

      assert length(metrics) == 8
      assert Enum.all?(results, &(&1.action == "pushed"))
      assert Map.keys(FakeGrafana.state(c.fake).folders) == ["ket"]
      assert map_size(FakeGrafana.state(c.fake).dashboards) == 9

      fleet = row(c, "fleet")

      assert %{state: "synced", last_pushed_version: 1, grafana_version: 1, folder_uid: "ket"} =
               fleet

      assert FakeGrafana.dashboard(c.fake, fleet.uid).folder == "ket"

      assert {:ok, %{results: again}} =
               op(c, "grafana_dashboards.sync", %{integration: "grafana"})

      assert Enum.all?(again, &(&1.action == "unchanged"))

      assert {:ok, %{created: 0}} =
               op(c, "grafana_dashboards.generate", %{integration: "grafana"})

      assert {:ok, p2} = op(c, "grafana_dashboards.preview", %{integration: "grafana"})
      assert Enum.all?(p2.dashboards, & &1.exists)
      assert Enum.all?(p2.product_metrics, & &1.exists)

      assert {:ok, %{dashboards: page, next: next}} =
               op(c, "grafana_dashboards.list", %{limit: 4})

      assert length(page) == 4 and next
      assert {:ok, got} = op(c, "grafana_dashboards.get", %{id: fleet.id})
      assert got.uid == fleet.uid
    end

    test "an env with Railway monitors gets the Railway dashboards", c do
      Repo.insert!(%Monitor{
        org_id: c.org,
        project_id: c.project,
        env_id: c.env,
        name: "rw.api",
        platform: "railway",
        group_key: "railway:s1",
        state: "online"
      })

      assert {:ok, %{created: 11, results: results}} =
               op(c, "grafana_dashboards.generate", %{integration: "grafana"})

      assert action(results, "railway-service") == "pushed"
      pushed = FakeGrafana.dashboard(c.fake, row(c, "railway").uid)
      assert pushed.folder == "ket"
    end

    test "an env with a tracked Cloudflare Worker gets the Cloudflare dashboards", c do
      Repo.insert!(%Monitor{
        org_id: c.org,
        project_id: c.project,
        env_id: c.env,
        name: "cf.shop-api",
        platform: "cloudflare",
        group_key: "cloudflare:acc-1",
        state: "online"
      })

      assert {:ok, %{created: 11, results: results}} =
               op(c, "grafana_dashboards.generate", %{integration: "grafana"})

      assert action(results, "cloudflare-worker") == "pushed"
      pushed = FakeGrafana.dashboard(c.fake, row(c, "cloudflare").uid)
      assert pushed.folder == "ket"
    end

    test "only the given keys", c do
      assert {:ok, %{created: 2}} =
               op(c, "grafana_dashboards.generate", %{
                 integration: "grafana",
                 keys: ["fleet", "logs"]
               })

      assert map_size(FakeGrafana.state(c.fake).dashboards) == 2
    end

    test "a changed generation is pushed with a new version, throttled when unforced", c do
      generated(c)
      node = row(c, "node")
      live = %{inst(c) | config: Map.put(inst(c).config, "live_push", true)}
      env = target(c).env

      assert {:ok, results} = Grafana.sync(live, env)
      assert action(results, "node") == "throttled"
      assert action(results, "fleet") == "unchanged"

      node
      |> Ecto.Changeset.change(last_pushed_at: DateTime.add(DateTime.utc_now(), -120))
      |> Repo.update!()

      assert {:ok, results} = Grafana.sync(live, env)
      assert action(results, "node") == "pushed"
      assert %{last_pushed_version: 2, grafana_version: 2} = row(c, "node")

      assert FakeGrafana.dashboard(c.fake, node.uid).json["panels"]
             |> Enum.any?(&(&1["datasource"]["uid"] == "grafana"))
    end

    test "a missing folder fails the sync", c do
      FakeGrafana.fail(c.fake, "/api/folders")

      assert {:error, %{code: :unavailable}} =
               op(c, "grafana_dashboards.generate", %{integration: "grafana"})
    end

    test "a failed push is the row's error", c do
      FakeGrafana.fail(c.fake, "/api/dashboards/db")
      {_, results} = generated(c)
      assert Enum.all?(results, &(&1.action == "error"))
      assert %{state: "error", last_error: "HTTP 500: internal error"} = row(c, "fleet")
    end
  end

  describe "drift" do
    setup c do
      generated(c)
      :ok
    end

    defp edit(c, key),
      do: FakeGrafana.edit(c.fake, row(c, key).uid, &Map.put(&1, "refresh", "1m"))

    test "overwrite pushes Ket's version and records the edit", c do
      edit(c, "fleet")

      assert {:ok, %{results: results}} =
               op(c, "grafana_dashboards.sync", %{integration: "grafana"})

      assert action(results, "fleet") == "pushed"

      fleet = row(c, "fleet")
      assert %{state: "synced", last_pushed_version: 3} = fleet

      assert %{"resolution" => "overwritten", "pushed_version" => 1, "grafana_version" => 2} =
               fleet.drift

      assert %{"path" => "refresh", "ket" => "10s", "grafana" => "1m"} in fleet.drift["changes"]
      assert FakeGrafana.dashboard(c.fake, fleet.uid).json["refresh"] == "10s"
    end

    test "keep_theirs detaches; syncing it by id attaches it again", c do
      fleet = row(c, "fleet")

      assert {:ok, %{policy: "keep_theirs"}} =
               op(c, "grafana_dashboards.update", %{id: fleet.id, policy: "keep_theirs"})

      edit(c, "fleet")

      assert {:ok, %{results: results}} =
               op(c, "grafana_dashboards.sync", %{integration: "grafana"})

      assert action(results, "fleet") == "detached"
      assert %{state: "detached", drift: %{"resolution" => "kept"}} = row(c, "fleet")
      assert FakeGrafana.dashboard(c.fake, fleet.uid).json["refresh"] == "1m"

      assert {:ok, %{results: results}} =
               op(c, "grafana_dashboards.sync", %{integration: "grafana"})

      refute Enum.any?(results, &(&1.key == "fleet"))

      assert {:ok, %{results: [one]}} = op(c, "grafana_dashboards.sync", %{id: fleet.id})
      assert one.action == "pushed"
      assert %{state: "synced", policy: "overwrite"} = row(c, "fleet")
    end

    test "copy pushes to <uid>-ket and leaves theirs", c do
      fleet = row(c, "fleet")
      assert {:ok, _} = op(c, "grafana_dashboards.update", %{id: fleet.id, policy: "copy"})
      edit(c, "fleet")

      assert {:ok, %{results: results}} =
               op(c, "grafana_dashboards.sync", %{integration: "grafana"})

      assert action(results, "fleet") == "copied"

      copy = row(c, "fleet")
      assert copy.uid == fleet.uid <> "-ket"

      assert %{state: "drifted", drift: %{"resolution" => "copied", "original_uid" => original}} =
               copy

      assert original == fleet.uid
      assert FakeGrafana.dashboard(c.fake, fleet.uid).json["refresh"] == "1m"
      assert FakeGrafana.dashboard(c.fake, copy.uid).json["uid"] == copy.uid
      theirs = FakeGrafana.dashboard(c.fake, fleet.uid).json["title"]
      assert FakeGrafana.dashboard(c.fake, copy.uid).json["title"] == theirs <> " (Ket)"

      assert {:ok, %{results: results}} =
               op(c, "grafana_dashboards.sync", %{integration: "grafana"})

      assert action(results, "fleet") == "unchanged"
      assert row(c, "fleet").state == "drifted"
    end

    test "detach stops pushes; the hourly job syncs the rest", c do
      fleet = row(c, "fleet")
      assert {:ok, %{state: "detached"}} = op(c, "grafana_dashboards.detach", %{id: fleet.id})
      assert Grafana.sync_all() == 8

      assert {:ok, %{state: "pending"}} =
               op(c, "grafana_dashboards.update", %{id: fleet.id, policy: "copy"})

      assert Grafana.sync_all() == 9
    end
  end

  describe "delete" do
    setup c do
      generated(c)
      :ok
    end

    test "removes it from Grafana and Ket, or only from Ket", c do
      fleet = row(c, "fleet")
      assert {:ok, _} = op(c, "grafana_dashboards.delete", %{id: fleet.id})
      refute FakeGrafana.dashboard(c.fake, fleet.uid)
      refute Repo.get(Dashboard, fleet.id)

      logs = row(c, "logs")
      assert {:ok, _} = op(c, "grafana_dashboards.delete", %{id: logs.id, keep_in_grafana: true})
      assert FakeGrafana.dashboard(c.fake, logs.uid)
      refute Repo.get(Dashboard, logs.id)

      assert {:error, %{code: :not_found}} = op(c, "grafana_dashboards.get", %{id: logs.id})
    end
  end

  describe "Grafana Live" do
    test "the live metrics' points go out as line protocol frames", c do
      generated(c)

      assert {:ok, _} =
               Ops.run("integrations.update", c.admin, %{
                 org_id: c.org,
                 project_id: c.project,
                 id: inst(c).id,
                 config: %{"live_push" => true}
               })

      on_exit(fn -> LivePush.put_targets(%{}) end)
      targets = Grafana.live_targets()
      assert [%{name: "grafana"}] = targets[c.env]
      :ok = LivePush.put_targets(targets)

      m = %Monitor{env_id: c.env, name: "web-1"}
      ts = 1_765_000_000_000

      Ingest.published(m, [
        {%{name: "system.cpu.utilization", labels: %{"cpu" => "0", "state" => "user"}},
         {ts, 0.25}},
        {%{name: "system.disk.io", labels: %{}}, {ts, 10}}
      ])

      assert [{env, "grafana", :ok}] = LivePush.flush()
      assert env == c.env

      assert [{stream, body}] = FakeGrafana.pushes(c.fake)
      assert stream == "ket_" <> c.env

      assert body ==
               "system_cpu_utilization,monitor=web-1,cpu=0,state=user value=0.25 #{ts * 1_000_000}"

      assert LivePush.flush() == []
    end

    test "tag values are escaped" do
      assert LivePush.line("a b", %{name: "x.y", labels: %{"k" => "1,2=3"}}, {1, 2}) ==
               "x_y,monitor=a\\ b,k=1\\,2\\=3 value=2.0 1000000"

      assert LivePush.line("m", %{name: "x", labels: %{"k" => "a\nb\r"}}, {1, 2}) ==
               "x,monitor=m,k=ab value=2.0 1000000"
    end
  end
end
