defmodule Ket.EventsTest do
  # 02 §13: event and property definitions (Ops, authz, audit), what they change at the edge, discovery from a real
  # ClickHouse database and `events.volume`. Shares the edge tables and the node's boot config: not async.
  use Ket.AnalyticsCase, repo: true

  alias Ket.{Actor, IngestWALMemory, Keys, Ops, Repo, Tenancy}
  alias Ket.Events.Jobs.Discover
  alias Ket.Ingest.{EnvConfig, RateLimit}
  alias Ket.QueryFixture, as: F
  alias Ket.Tenancy.{Member, ProjectGrant}

  setup_all do
    fx = F.setup_db()
    boot = Application.get_env(:ket, :boot, [])
    host = System.get_env("KET_DEPS_HOST", "127.0.0.1")

    Application.put_env(
      :ket,
      :boot,
      Keyword.put(boot, :ch_url, "http://ket:ket@#{host}:18123/#{fx.db}")
    )

    on_exit(fn ->
      Application.put_env(:ket, :boot, boot)
      F.drop(fx)
    end)

    %{fx: fx}
  end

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

    {:ok, pk, _} = Keys.issue(%{kind: :pk, org_id: org.id, env_id: env.id, name: "pk"})
    dev = Repo.insert!(%Member{email: "d#{System.unique_integer([:positive])}@b.c"})
    viewer = Repo.insert!(%Member{email: "v#{System.unique_integer([:positive])}@b.c"})
    Repo.insert!(%ProjectGrant{project_id: prj.id, member_id: dev.id, role: "developer"})
    Repo.insert!(%ProjectGrant{project_id: prj.id, member_id: viewer.id, role: "viewer"})
    actor = &%Actor{kind: :member, id: &1.id, org_id: org.id}

    IngestWALMemory.reset()
    :ets.delete_all_objects(RateLimit.table())
    :ets.delete_all_objects(:ket_ingest_dedup)

    %{prj: prj.id, env: env, pk: pk, dev: actor.(dev), viewer: actor.(viewer)}
  end

  defp op(name, actor, params), do: Ops.run(name, actor, params)

  defp ingest(c, events) do
    conn =
      Plug.Test.conn(:post, "/i/v1/batch", Jason.encode!(%{"events" => events}))
      |> Plug.Conn.put_req_header("authorization", "Bearer " <> c.pk)
      |> Plug.Conn.put_req_header("content-type", "application/json")
      |> KetWeb.PathDispatch.call(KetWeb.PathDispatch.init([]))

    assert conn.status == 200, conn.resp_body
    IngestWALMemory.appended() |> Enum.flat_map(&elem(&1, 1)) |> List.last() |> elem(0)
  end

  defp props(ev), do: Jason.decode!(elem(ev, 8))

  # the env's `cfg:` watcher on this node has handled every change message broadcast so far
  defp settled(env_id) do
    case :sys.get_state(Ket.Ingest.Tables) do
      %{^env_id => watcher} ->
        ref = make_ref()
        send(watcher, {:sync, self(), ref})
        assert_receive {^ref, :ok}

      _ ->
        :ok
    end
  end

  describe "definitions" do
    test "update creates or edits, is audited, needs events:write; list and get read", c do
      assert {:error, %Ket.Error{code: :not_found}} =
               op("events.get_definition", c.viewer, %{
                 "project_id" => c.prj,
                 "name" => "checkout"
               })

      assert {:ok, %{definition: %{name: "checkout", verified: true, tags: ["money"]}}} =
               op("events.update_definition", c.dev, %{
                 "project_id" => c.prj,
                 "name" => "checkout",
                 "description" => "Order placed",
                 "tags" => ["money"],
                 "verified" => true
               })

      assert {:ok, %{definition: %{description: "Order placed", hidden: true}}} =
               op("events.update_definition", c.dev, %{
                 "project_id" => c.prj,
                 "name" => "checkout",
                 "hidden" => true
               })

      assert {:error, %Ket.Error{code: :forbidden}} =
               op("events.update_definition", c.viewer, %{"project_id" => c.prj, "name" => "x"})

      assert {:error, %Ket.Error{code: :invalid_input}} =
               op("events.update_definition", c.dev, %{
                 "project_id" => c.prj,
                 "name" => "x",
                 "tags" => [""]
               })

      # hidden ones leave the default list
      assert {:ok, %{definitions: []}} =
               op("events.list_definitions", c.viewer, %{"project_id" => c.prj})

      assert {:ok, %{definitions: [%{name: "checkout"}]}} =
               op("events.list_definitions", c.viewer, %{
                 "project_id" => c.prj,
                 "hidden" => true,
                 "search" => "check"
               })

      assert {:ok,
              %{
                definition: %{builtin: true, name: "$pageview"},
                required_properties: ["$current_url"]
              }} =
               op("events.get_definition", c.viewer, %{
                 "project_id" => c.prj,
                 "name" => "$pageview"
               })

      assert [a, b] =
               Repo.all(
                 from e in Ket.Audit.Entry,
                   where: e.op == "events.update_definition",
                   order_by: e.id
               )

      # a nil or false old value is still a change
      assert a.changes["verified"] == [nil, true]
      assert a.changes["description"] == [nil, "Order placed"]
      assert b.changes == %{"hidden" => [false, true]}

      # an empty string clears the description
      assert {:ok, %{definition: %{description: nil}}} =
               op("events.update_definition", c.dev, %{
                 "project_id" => c.prj,
                 "name" => "checkout",
                 "description" => ""
               })

      # `_` in a search matches itself
      {:ok, _} =
        op("events.update_definition", c.dev, %{"project_id" => c.prj, "name" => "checkout_done"})

      assert {:ok, %{definitions: [%{name: "checkout_done"}]}} =
               op("events.list_definitions", c.viewer, %{
                 "project_id" => c.prj,
                 "search" => "checkout_d"
               })
    end

    test "discovery with more names than SQLite's bind limit records up to the bound", c do
      seen = DateTime.utc_now()
      props = Map.new(1..33_000, &{"k#{&1}", %{type: "int", last_seen: seen}})

      assert %{events: 0, properties: 10_000} =
               Ket.Events.record_discovered(c.prj, %{}, props)

      assert %{properties: 10_000} = Ket.Events.record_discovered(c.prj, %{}, props)
    end

    test "strict_schema flags unverified names; a pii-tagged property is hashed at the edge", c do
      {:ok, _} =
        op("events.update_definition", c.dev, %{
          "project_id" => c.prj,
          "name" => "known",
          "verified" => true
        })

      {:ok, %{property: %{key: "phone", pii: "hash"}}} =
        op("events.update_property", c.dev, %{
          "project_id" => c.prj,
          "key" => "phone",
          "pii" => "hash"
        })

      {:ok, _} =
        op("ingest.update_settings", c.dev, %{"env_id" => c.env.id, "strict_schema" => true})

      ev = %{"anonymous_id" => "a", "properties" => %{"phone" => "555"}}
      known = ingest(c, [Map.put(ev, "event", "known")])
      other = ingest(c, [Map.put(ev, "event", "other")])

      hashed =
        :crypto.mac(:hmac, :sha256, EnvConfig.pii_key(c.env.id), "555")
        |> Base.encode16(case: :lower)

      assert props(known) == %{"phone" => hashed}
      assert props(other) == %{"phone" => hashed, "$unverified" => true}

      # untagging applies at once (the curation broadcast reloads the edge config)
      {:ok, %{property: %{pii: nil}}} =
        op("events.update_property", c.dev, %{
          "project_id" => c.prj,
          "key" => "phone",
          "pii" => "none"
        })

      settled(c.env.id)
      assert props(ingest(c, [Map.put(ev, "event", "known")])) == %{"phone" => "555"}

      assert {:ok, %{properties: [%{key: "phone"}]}} =
               op("events.list_properties", c.viewer, %{"project_id" => c.prj, "pii" => false})
    end
  end

  describe "discovery and volume (ClickHouse)" do
    test "names, volumes and property types are discovered per project; events.volume reads the rollup",
         c do
      {:ok, bin} = Ket.ID.decode(c.env.id, "env")
      env = Ecto.UUID.load!(bin)
      now = DateTime.utc_now() |> DateTime.add(-60) |> Calendar.strftime("%Y-%m-%d %H:%M:%S")

      F.events(c.fx, [
        {F.uuid(1), 1, "signup", now, env: env, props: %{"plan" => "pro", "seats" => 3}},
        {F.uuid(2), 2, "signup", now, env: env, props: %{"plan" => "free", "seats" => 1.5}},
        {F.uuid(3), 1, "view", now, env: env, props: %{"ok" => true, "meta" => %{"page" => "x"}}}
      ])

      # a curated definition keeps its curation
      {:ok, _} =
        op("events.update_definition", c.dev, %{
          "project_id" => c.prj,
          "name" => "signup",
          "verified" => true
        })

      assert {:ok, %{} = result} = Discover.run(conn: c.fx.r, database: c.fx.db)
      assert %{events: 2} = result[c.prj]

      {:ok, %{definitions: defs}} =
        op("events.list_definitions", c.viewer, %{"project_id" => c.prj})

      assert [%{name: "signup", volume_30d: 2, verified: true}, %{name: "view", volume_30d: 1}] =
               defs

      assert %DateTime{} = hd(defs).last_seen
      # declared before its first event, it takes discovery's first_seen
      assert %DateTime{} = hd(defs).first_seen

      {:ok, %{properties: ps}} = op("events.list_properties", c.viewer, %{"project_id" => c.prj})
      types = Map.new(ps, &{&1.key, &1.type})
      assert types["plan"] == "string"
      assert types["seats"] == "number"
      assert types["ok"] == "boolean"
      assert types["meta.page"] == "string"

      # a second run updates, never duplicates
      assert {:ok, _} = Discover.run(conn: c.fx.r, database: c.fx.db)
      assert length(Ket.Events.list_definitions(c.prj)) == 2

      assert {:ok, %{rows: rows}} =
               Ops.run("events.volume", c.viewer, %{"env_id" => c.env.id, "interval" => "total"},
                 conn: c.fx.r
               )

      assert Enum.map(rows, &{&1.event, &1.count, &1.users}) == [{"signup", 2, 2}, {"view", 1, 1}]

      assert {:ok, %{rows: [%{event: "view", bucket: b}]}} =
               Ops.run(
                 "events.volume",
                 c.viewer,
                 %{"env_id" => c.env.id, "interval" => "hour", "event" => ["view"]},
                 conn: c.fx.r
               )

      assert is_binary(b)
      assert Discover.kind(["Int64", "String"]) == "mixed"
    end

    test "the property sample is per environment, so a busy one does not starve the others", c do
      {:ok, prj2} =
        Tenancy.create_project(%{
          org_id: Repo.get!(Tenancy.Project, c.prj).org_id,
          slug: "b",
          name: "B"
        })

      {:ok, env2} =
        Tenancy.create_environment(%{
          project_id: prj2.id,
          slug: "prod",
          name: "P",
          kind: :production
        })

      uuid = fn env_id -> Ecto.UUID.load!(elem(Ket.ID.decode(env_id, "env"), 1)) end
      now = DateTime.utc_now() |> DateTime.add(-60) |> Calendar.strftime("%Y-%m-%d %H:%M:%S")

      F.events(c.fx, [
        {F.uuid(11), 1, "a", now, env: uuid.(c.env.id), props: %{"one" => 1}},
        {F.uuid(12), 1, "a", now, env: uuid.(c.env.id), props: %{"one" => 2}},
        {F.uuid(13), 2, "a", now, env: uuid.(env2.id), props: %{"two" => 1}},
        {F.uuid(14), 2, "a", now, env: uuid.(env2.id), props: %{"two" => 2}}
      ])

      assert {:ok, _} = Discover.run(conn: c.fx.r, database: c.fx.db, sample_rows: 1)
      assert "one" in Enum.map(Ket.Events.list_properties(c.prj), & &1.key)
      assert "two" in Enum.map(Ket.Events.list_properties(prj2.id), & &1.key)
    end
  end
end
