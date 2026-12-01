defmodule Ket.UsersReadTest do
  # The users read Ops on real ClickHouse (both app DBs): users.list (order, merged ids, properties, filters,
  # search, paging), users.get (profile, merged and distinct ids, PII masking), users.devices, users.event_counts,
  # users.timeline and events.list (filters, paging, bots), and users.set_properties writing a `$set` event.
  use Ket.AnalyticsCase, repo: true

  alias Ket.{Actor, Error, IngestWALMemory, Ops, Tenancy}
  alias Ket.Ingest.EnvConfig
  alias Ket.QueryFixture, as: F
  alias Ket.Tenancy.{Member, ProjectGrant}

  @host System.get_env("KET_DEPS_HOST", "127.0.0.1")

  setup_all do
    fx = F.setup_db()
    boot = Application.get_env(:ket, :boot, [])

    Application.put_env(
      :ket,
      :boot,
      Keyword.put(boot, :ch_url, "http://ket:ket@#{@host}:18123/#{fx.db}")
    )

    on_exit(fn ->
      Application.put_env(:ket, :boot, boot)
      F.drop(fx)
    end)

    %{fx: fx}
  end

  setup %{fx: fx} do
    {:ok, org} = Tenancy.create_org(%{slug: "acme", name: "Acme"})
    {:ok, p} = Tenancy.create_project(%{org_id: org.id, slug: "app", name: "App"})

    env = fn slug ->
      {:ok, e} =
        Tenancy.create_environment(%{
          project_id: p.id,
          slug: slug,
          name: slug,
          kind: :custom,
          settings: %{"consent" => %{"enforcement" => "trust_sdk"}}
        })

      {:ok, bin} = Ket.ID.decode(e.id, "env")
      {:ok, uuid} = Ecto.UUID.load(bin)
      %{id: e.id, uuid: uuid}
    end

    member = fn role ->
      m = Repo.insert!(%Member{email: "#{role}#{System.unique_integer([:positive])}@b.c"})

      if role != "nobody",
        do: Repo.insert!(%ProjectGrant{project_id: p.id, member_id: m.id, role: role})

      %Actor{kind: :member, id: m.id, org_id: org.id, request_id: "req-1"}
    end

    %{
      fx: fx,
      project: p,
      env: env.("prod"),
      other: env.("dev"),
      viewer: member.("viewer"),
      developer: member.("developer"),
      admin: member.("project_admin"),
      nobody: member.("nobody")
    }
  end

  defp usr(n), do: Ket.ID.encode("usr", Ecto.UUID.dump!(F.uuid(n)))

  # events with the columns these reads use: {id, user_n, event, ts, opts}; opts app, device (n), os, country,
  # props, bot, env (uuid), distinct (default the id's user), lib, device_type, browser, app_version
  defp insert(c, rows) do
    selects =
      for {id, user, event, ts, o} <- rows do
        defaults = [env: c.env.uuid, distinct: "d#{id}", device: 0, bot: 0, props: %{}]
        o = Keyword.merge(defaults, o)
        s = &(o[&1] || "")

        """
        SELECT toUUID('#{o[:env]}'), toDateTime64('#{ts}', 3, 'UTC'), '#{event}',
          reinterpretAsUUID(sipHash128('#{id}')), '#{o[:distinct]}', toUUID('#{uid(user)}'),
          '#{s.(:app)}', toUUID('#{F.uuid(o[:device])}'), '#{s.(:os)}', '#{s.(:country)}',
          #{o[:bot]}, 365, toDateTime64('#{ts}', 3, 'UTC'), CAST('#{Jason.encode!(o[:props])}' AS JSON),
          '#{s.(:lib)}', '#{s.(:device_type)}', '#{s.(:browser)}', '#{s.(:app_version)}'
        """
      end

    Ch.query!(
      c.fx.w,
      """
      INSERT INTO #{c.fx.db}.events (env_id, ts, event, uuid, distinct_id, user_id, app_user_id, device_id, os,
        country_code, is_bot, retention_days, received_at, properties, lib, device_type, browser, app_version)
      #{Enum.join(selects, "UNION ALL\n")}
      """,
      [],
      settings: [insert_deduplicate: 0, json_type_escape_dots_in_keys: 1]
    )
  end

  defp uid(user) when is_binary(user), do: user
  defp uid(user), do: F.uuid(user)

  defp props(c, rows, env \\ nil) do
    selects =
      for {user, key, value, version} <- rows do
        "SELECT toUUID('#{env || c.env.uuid}'), toUUID('#{F.uuid(user)}'), '#{key}', '#{value}', 'string', #{version}, 0, now64(3), generateUUIDv4()"
      end

    Ch.query!(c.fx.w, """
    INSERT INTO #{c.fx.db}.user_properties (env_id, user_id, key, value, value_type, version, is_deleted, ts, source_uuid)
    #{Enum.join(selects, "\nUNION ALL\n")}
    """)
  end

  defp merge(c, from, to) do
    Ch.query!(c.fx.w, """
    INSERT INTO #{c.fx.db}.user_id_overrides (env_id, from_user_id, to_user_id, from_distinct_id, reason, version, is_deleted, created_at)
    SELECT toUUID('#{c.env.uuid}'), toUUID('#{F.uuid(from)}'), toUUID('#{F.uuid(to)}'), 'anon-#{from}', 'identify', 1, 0, now64(3)
    """)

    Ch.query!(c.fx.w, "SYSTEM RELOAD DICTIONARY #{c.fx.db}.user_overrides_dict")
  end

  defp run(c, op, actor \\ nil, input) do
    Ops.run(op, actor || c.viewer, Map.put_new(input, "env_id", c.env.id),
      conn: c.fx.r,
      canon_fn: c.fx.canon
    )
  end

  describe "reads" do
    setup c do
      # user 1 (ada, app id u-ada; user 2 merged into it), user 3 (bob), user 4 (only a bot event later)
      insert(c, [
        {"e1", 1, "signup", "2026-03-01 10:00:00",
         app: "u-ada",
         device: 1,
         os: "iOS",
         country: "DE",
         props: %{plan: "pro"},
         lib: "ket-swift",
         device_type: "mobile",
         app_version: "2.1.0"},
        {"e2", 2, "view", "2026-03-04 10:00:00",
         device: 2, os: "Android", distinct: "anon-2", lib: "android"},
        {"e3", 3, "view", "2026-03-03 10:00:00",
         app: "u-bob", device: 3, os: "macOS", lib: "web", browser: "Safari"},
        {"e4", 3, "checkout", "2026-03-05 10:00:00",
         app: "u-bob", device: 3, props: %{plan: "free"}, lib: "ket-node"},
        {"e5", 4, "view", "2026-03-02 10:00:00", os: "Linux"},
        {"e6", 4, "view", "2026-03-09 10:00:00", bot: 1},
        {"x1", 9, "view", "2026-03-08 10:00:00", env: c.other.uuid, app: "u-ada"}
      ])

      props(c, [
        {1, "email", ~s("ada@example.com"), 1},
        {1, "plan", ~s("pro"), 1},
        {2, "plan", ~s("trial"), 0},
        {3, "email", ~s("bob@example.com"), 1},
        {3, "plan", ~s("free"), 1}
      ])

      merge(c, 2, 1)
      :ok
    end

    test "users.list: canonical users by last seen, aggregates and properties", c do
      assert {:ok, %{users: us, next: nil}} = run(c, "users.list", %{})

      assert for(u <- us, do: {u.user_id, u.event_count, u.app_user_id}) == [
               {usr(3), 2, "u-bob"},
               {usr(1), 2, "u-ada"},
               {usr(4), 1, nil}
             ]

      ada = Enum.at(us, 1)
      assert ada.properties == %{"email" => "ada@example.com", "plan" => "pro"}

      assert {ada.first_seen, ada.last_seen} ==
               {~U[2026-03-01 10:00:00.000Z], ~U[2026-03-04 10:00:00.000Z]}

      # the latest non-empty value wins: user 2's merged event has no country or app version
      assert {ada.last_os, ada.country, ada.app_version} == {"Android", "DE", "2.1.0"}

      # the os list: one entry per OS name, latest use first, merged ids included
      assert for(o <- ada.os, do: {o.name, o.type, o.event_count}) == [
               {"android", "mobile", 1},
               {"ios", "mobile", 1}
             ]

      assert hd(ada.os).last_use == ~U[2026-03-04 10:00:00.000Z]

      assert %{kind: "app", lib: "ket-swift", app_version: "2.1.0"} =
               List.last(ada.os).associated_client

      bob = hd(us)

      assert for(o <- bob.os, do: {o.name, o.type}) == [
               {"server", "server"},
               {"macos", "desktop"}
             ]

      assert %{kind: "browser", browser: "Safari"} = List.last(bob.os).associated_client
      # a bot's events are no platform
      assert for(o <- List.last(us).os, do: o.name) == ["linux"]

      # env isolation
      assert {:ok, %{users: [%{user_id: u9}]}} = run(c, "users.list", %{"env_id" => c.other.id})
      assert u9 == usr(9)
    end

    test "users.list: filters, search, paging, bad input", c do
      pro = [%{"scope" => "user", "prop" => "plan", "op" => "eq", "value" => "pro"}]
      assert {:ok, %{users: [%{user_id: u}]}} = run(c, "users.list", %{"filters" => pro})
      assert u == usr(1)

      for s <- ["U-BO", "bob@", "ada@EXAMPLE", usr(2)] do
        assert {:ok, %{users: [%{user_id: found}]}} = run(c, "users.list", %{"search" => s}),
               "search #{s}"

        assert found in [usr(1), usr(3)]
      end

      # an exact anonymous id finds the user derived from it
      anon = Ket.ID.derive_user(c.other.id, :anonymous, "anon-x")
      {:ok, bin} = Ket.ID.decode(anon, "usr")
      insert(c, [{"ax", Ecto.UUID.load!(bin), "view", "2026-03-06 10:00:00", env: c.other.uuid}])

      assert {:ok, %{users: [%{user_id: ^anon}]}} =
               run(c, "users.list", %{"env_id" => c.other.id, "search" => "anon-x"})

      assert {:ok, %{users: [a, b], next: next}} = run(c, "users.list", %{"limit" => 2})
      assert {a.user_id, b.user_id} == {usr(3), usr(1)} and is_binary(next)

      assert {:ok, %{users: [%{user_id: last}], next: nil}} =
               run(c, "users.list", %{"limit" => 2, "after" => next})

      assert last == usr(4)

      assert {:error, %Error{code: :invalid_input}} = run(c, "users.list", %{"after" => "!!"})

      # "uses android", "has desktop", "has a server SDK", "never on iOS"
      for {prop, op, value, users} <- [
            {"$os_name", "eq", "android", [usr(1)]},
            {"$os_type", "eq", "desktop", [usr(3), usr(4)]},
            {"$os_type", "in", ["server"], [usr(3)]},
            {"$os_name", "neq", "ios", [usr(3), usr(4)]},
            {"$os_name", "is_set", nil, [usr(3), usr(1), usr(4)]}
          ] do
        f = [%{"scope" => "user", "prop" => prop, "op" => op, "value" => value}]
        assert {:ok, %{users: found}} = run(c, "users.list", %{"filters" => f})
        assert Enum.map(found, & &1.user_id) == users, "#{prop} #{op} #{inspect(value)}"
      end

      event_filter = [%{"scope" => "event", "prop" => "plan", "op" => "eq", "value" => "pro"}]

      assert {:error, %Error{code: :invalid_input}} =
               run(c, "users.list", %{"filters" => event_filter})
    end

    test "users.get: profile, merged ids, distinct ids; not_found; PII masked without pii:read",
         c do
      for id <- [usr(1), usr(2)] do
        assert {:ok, p} = run(c, "users.get", %{"user_id" => id})
        assert p.user_id == usr(1) and p.event_count == 2 and p.app_user_id == "u-ada"
        assert [%{user_id: m, distinct_id: "anon-2", reason: "identify"}] = p.merged_ids
        assert m == usr(2)
        assert Enum.map(p.distinct_ids, & &1.distinct_id) == ["anon-2", "de1"]
      end

      assert {:error, %Error{code: :not_found}} = run(c, "users.get", %{"user_id" => usr(77)})
      assert {:error, %Error{code: :invalid_input}} = run(c, "users.get", %{"user_id" => "nope"})

      {:ok, _, _} = Ket.Events.update_property(c.project.id, "email", %{pii: "hash"})

      assert {:ok, %{properties: %{"email" => "[pii]", "plan" => "pro"}}} =
               run(c, "users.get", %{"user_id" => usr(1)})

      assert {:ok, %{properties: %{"email" => "ada@example.com"}}} =
               run(c, "users.get", c.admin, %{"user_id" => usr(1)})

      # a PII-tagged key is not searchable without pii:read
      assert {:ok, %{users: []}} = run(c, "users.list", %{"search" => "bob@"})
      assert {:ok, %{users: [_]}} = run(c, "users.list", c.admin, %{"search" => "bob@"})

      # nor filterable (eq / contains / regex would read the value out), on users and on events
      by_email = [%{"scope" => "user", "prop" => "email", "op" => "contains", "value" => "bob@"}]

      assert {:error, %Error{code: :forbidden}} =
               run(c, "users.list", %{"filters" => by_email})

      assert {:ok, %{users: [_]}} = run(c, "users.list", c.admin, %{"filters" => by_email})

      ev_email = [%{"scope" => "event", "prop" => "email", "op" => "is_set"}]

      assert {:error, %Error{code: :forbidden}} =
               run(c, "events.list", %{"filters" => ev_email})

      assert {:error, %Error{code: :forbidden}} =
               run(c, "users.timeline", %{"user_id" => usr(1), "filters" => ev_email})
    end

    test "users.devices and users.event_counts", c do
      assert {:ok, %{devices: ds}} = run(c, "users.devices", %{"user_id" => usr(1)})

      assert for(d <- ds, do: {d.device_id, d.os, d.event_count}) == [
               {F.uuid(2), "Android", 1},
               {F.uuid(1), "iOS", 1}
             ]

      assert {:ok, %{events: es, daily: daily}} =
               run(c, "users.event_counts", %{"user_id" => usr(3), "days" => 1100})

      assert Enum.sort(for e <- es, do: {e.event, e.count}) == [{"checkout", 1}, {"view", 1}]
      assert for(d <- daily, do: {d.day, d.count}) == [{~D[2026-03-03], 1}, {~D[2026-03-05], 1}]
    end

    test "users.timeline and events.list: order, filters, paging, bots", c do
      since = "2026-01-01T00:00:00Z"

      assert {:ok, %{events: es, next: nil}} = run(c, "users.timeline", %{"user_id" => usr(2)})
      assert for(e <- es, do: e.event) == ["view", "signup"]
      assert Enum.all?(es, &(&1.user_id == usr(1)))
      assert List.last(es).properties == %{"plan" => "pro"}

      assert {:ok, %{events: all}} = run(c, "events.list", %{"since" => since})
      assert length(all) == 5 and hd(all).event == "checkout"

      assert {:ok, %{events: with_bots}} =
               run(c, "events.list", %{"since" => since, "include_bots" => true})

      assert length(with_bots) == 6 and hd(with_bots).is_bot

      assert {:ok, %{events: [%{event: "checkout"}]}} =
               run(c, "events.list", %{
                 "since" => since,
                 "filters" => [
                   %{"scope" => "event", "prop" => "plan", "op" => "eq", "value" => "free"}
                 ]
               })

      assert {:ok, %{events: [_, _]}} =
               run(c, "events.list", %{
                 "since" => since,
                 "events" => ["view"],
                 "until" => "2026-03-04T00:00:00Z"
               })

      assert {:ok, %{events: [_, _], next: next}} =
               run(c, "events.list", %{"since" => since, "limit" => 2})

      assert {:ok, %{events: page2}} =
               run(c, "events.list", %{"since" => since, "limit" => 2, "after" => next})

      assert for(e <- page2, do: e.uuid) |> Enum.uniq() |> length() == 2

      assert MapSet.disjoint?(
               MapSet.new(page2, & &1.uuid),
               MapSet.new(Enum.take(all, 2), & &1.uuid)
             )

      # the default window is the last 30 days: these March events are older
      assert {:ok, %{events: []}} = run(c, "events.list", %{})

      assert {:error, %Error{code: :forbidden}} = run(c, "events.list", c.nobody, %{})
    end

    test "read Ops need users:read", c do
      for {op, input} <- [
            {"users.list", %{}},
            {"users.get", %{"user_id" => usr(1)}},
            {"users.timeline", %{"user_id" => usr(1)}},
            {"users.devices", %{"user_id" => usr(1)}},
            {"users.event_counts", %{"user_id" => usr(1)}}
          ] do
        assert {:ok, o} = Ops.fetch(op)
        assert {o.permission, o.scope, o.risk} == {"users:read", :environment, :read}
        assert {:error, %Error{code: :forbidden}} = run(c, op, c.nobody, input)
      end
    end
  end

  test "users.set_properties writes a $set event; needs users:write and one id", c do
    IngestWALMemory.reset()
    EnvConfig.invalidate(c.env.id)

    assert {:ok, %{accepted: 1, rejected: []}} =
             run(c, "users.set_properties", c.developer, %{
               "app_user_id" => "u-ada",
               "set" => %{"plan" => "pro"},
               "unset" => ["trial"]
             })

    assert [{ev, _}] = IngestWALMemory.appended() |> Enum.flat_map(&elem(&1, 1))
    assert {elem(ev, 0), elem(ev, 3)} == {"$set", "u-ada"}
    assert Jason.decode!(elem(ev, 9)) == %{"plan" => "pro"}

    assert {:error, %Error{code: :invalid_input}} =
             run(c, "users.set_properties", c.developer, %{"set" => %{"a" => 1}})

    assert {:error, %Error{code: :invalid_input}} =
             run(c, "users.set_properties", c.developer, %{"app_user_id" => "x"})

    assert {:error, %Error{code: :forbidden}} =
             run(c, "users.set_properties", c.viewer, %{
               "app_user_id" => "x",
               "set" => %{"a" => 1}
             })
  end
end
