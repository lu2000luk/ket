defmodule Ket.CohortsExtraTest do
  # The completeness features of cohorts (02 §10.6, §17.2): member_of and its cache, CSV upload, duplicate,
  # save as cohort from trends / funnel / retention, sequences, size history, export, config_version bumps and the
  # cluster-wide materialization lock. Real ClickHouse (a fresh migrated database); Oban and the app env are
  # node-global: not async.
  use Ket.AnalyticsCase, repo: true

  alias Ket.{Actor, Cohorts, Ops, Tenancy}
  alias Ket.Cohorts.CSV
  alias Ket.QueryFixture, as: F
  alias Ket.Tenancy.{Member, Membership, ProjectGrant}

  setup_all do
    fx = F.setup_db()
    Application.put_env(:ket, Cohorts, ch: fx.w, database: fx.db, canon_fn: fx.canon)

    on_exit(fn ->
      Application.delete_env(:ket, Cohorts)
      F.drop(fx)
    end)

    fx
  end

  setup fx do
    {:ok, org} = Tenancy.create_org(%{slug: "acme", name: "Acme"})
    {:ok, prj} = Tenancy.create_project(%{org_id: org.id, slug: "app", name: "App"})

    {:ok, env} =
      Tenancy.create_environment(%{
        project_id: prj.id,
        slug: "prod",
        name: "P",
        kind: :production
      })

    mem = Repo.insert!(%Member{email: "a@b.c"})
    Repo.insert!(%Membership{org_id: org.id, member_id: mem.id, role: "admin"})
    viewer = Repo.insert!(%Member{email: "v@b.c"})
    Repo.insert!(%ProjectGrant{project_id: prj.id, member_id: viewer.id, role: "viewer"})

    opts = Ket.Jobs.options(false, Ket.Application.jobs())
    start_supervised!({Oban, Keyword.put(opts, :testing, :manual)})

    %{
      fx: Map.take(fx, [:db, :canon, :w, :r]),
      prj: prj,
      env: env.id,
      envu: uuid(env.id, "env"),
      admin: %Actor{kind: :member, id: mem.id, org_id: org.id},
      viewer: %Actor{kind: :member, id: viewer.id, org_id: org.id}
    }
  end

  defp uuid(id, prefix) do
    {:ok, bin} = Ket.ID.decode(id, prefix)
    {:ok, u} = Ecto.UUID.load(bin)
    u
  end

  defp usr(n), do: Ket.ID.encode("usr", Ecto.UUID.dump!(F.uuid(n)))
  defp day(n), do: "#{Date.add(Date.utc_today(), -n)} 10:00:00"

  defp create!(c, attrs) do
    {:ok, coh} = Ops.run("cohorts.create", c.admin, Map.put(attrs, :project_id, c.prj.id))
    coh
  end

  defp members(c, id) do
    {:ok, coh} = Cohorts.get(c.prj.id, id)
    {:ok, %{members: m}} = Cohorts.members(c.env, coh, limit: 1000)
    Enum.sort(m)
  end

  defp materialize!(c, id) do
    {:ok, state} = Cohorts.materialize(c.env, id)
    state
  end

  defp props(c, rows) do
    for {user, key, value, version} <- rows do
      Ch.query!(c.fx.w, """
      INSERT INTO #{c.fx.db}.user_properties (env_id, user_id, key, value, value_type, version, is_deleted, ts, source_uuid)
      SELECT toUUID('#{c.envu}'), toUUID('#{F.uuid(user)}'), '#{key}', '#{value}', 'string', #{version}, 0, now64(3), generateUUIDv4()
      """)
    end
  end

  defp did(event, n \\ 1, days \\ 30),
    do: %{
      name: "did #{event}",
      definition: %{rules: [%{scope: "behavior", event: event, op: "gte", value: n, days: days}]}
    }

  describe "member_of" do
    test "the cohorts a user is in, canonical through merges, cached until the next materialization",
         c do
      F.events(c.fx, [
        {"a1", 1, "m", day(1), env: c.envu},
        {"a2", 2, "n", day(1), env: c.envu}
      ])

      m = create!(c, did("m"))
      n = create!(c, did("n"))
      materialize!(c, m.id)
      materialize!(c, n.id)

      assert Cohorts.member_of(c.env, usr(1)) == [m.id]
      assert Cohorts.member_of(c.env, F.uuid(2)) == [n.id]
      assert Cohorts.member_of(c.env, usr(3)) == []
      assert Cohorts.member_of(c.env, "garbage") == []

      # cached: a change in ClickHouse is not seen until a materialization finishes
      F.events(c.fx, [{"a3", 1, "n", day(1), env: c.envu}])
      materialize!(c, n.id)
      assert Cohorts.member_of(c.env, usr(1), cache: false) == Enum.sort([m.id, n.id])

      # the broadcast is in the cache process's mailbox before this call: it has been handled after it
      :sys.get_state(Ket.Cohorts.Membership)
      assert Enum.sort(Cohorts.member_of(c.env, usr(1))) == Enum.sort([m.id, n.id])

      # the Op, as a viewer
      assert {:ok, %{cohorts: [_, _]}} =
               Ops.run("cohorts.member_of", c.viewer, %{env_id: c.env, user_id: usr(1)})

      assert {:error, %Ket.Error{code: :invalid_input}} =
               Ops.run("cohorts.member_of", c.viewer, %{env_id: c.env, user_id: "nope"})
    end

    test "a deleted cohort is not listed before its members are tombstoned", c do
      F.events(c.fx, [{"d1", 1, "m", day(1), env: c.envu}, {"d2", 1, "n", day(1), env: c.envu}])
      m = create!(c, did("m"))
      n = create!(c, did("n"))
      materialize!(c, m.id)
      materialize!(c, n.id)
      assert Cohorts.member_of(c.env, usr(1)) == Enum.sort([m.id, n.id])

      # the delete job has not run: the rows are still live in ClickHouse
      {:ok, _} = Cohorts.delete(c.prj.id, n.id)
      :sys.get_state(Ket.Cohorts.Membership)
      assert Cohorts.member_of(c.env, usr(1)) == [m.id]
      assert Cohorts.member_of(c.env, usr(1), cache: false) == [m.id]
    end
  end

  describe "CSV upload" do
    test "parse: header detection, named columns, quotes, rejections and bounds" do
      csv =
        "app_user_id,plan\nu1,pro\n\"u,2\",free\n\n u1 \n,x\n\"broken\n" <>
          String.duplicate("y", 201)

      assert {:ok, r} = CSV.parse(csv)
      assert r.ids == ["u,2", "u1"]
      assert {r.accepted, r.duplicates, r.rejected_count} == {2, 1, 3}

      assert r.rejected == [
               %{line: 6, reason: "empty id"},
               %{line: 7, reason: "unbalanced quotes"},
               %{line: 8, reason: "id longer than 200 bytes"}
             ]

      assert {:ok, %{ids: ["free", "pro"]}} =
               CSV.parse("a;plan\nx;pro\ny;free", column: "plan", delimiter: ";")

      assert {:error, %{code: :invalid_input}} = CSV.parse("a,b\n1,2", column: "zzz")

      assert {:ok, %{ids: [], rejected: [%{reason: "not a usr_ id"}]}} =
               CSV.parse("nope", id_type: "user_id")

      assert {:error, %{code: :invalid_input}} = CSV.parse(String.duplicate("x", 9 * 1024 * 1024))

      # Excel "CSV UTF-8" starts with a BOM
      assert {:ok, %{ids: ["u1"], accepted: 1}} = CSV.parse("﻿app_user_id\nu1")
      assert {:ok, %{ids: ["a@x.io"]}} = CSV.parse("﻿email,n\na@x.io,1", column: "email")
    end

    test "creates a static cohort, then replaces and appends its ids", c do
      {:ok, out} =
        Ops.run("cohorts.import_csv", c.admin, %{
          project_id: c.prj.id,
          name: "Beta",
          csv: "app_user_id\nalice\nbob\n\nbob\n,\n"
        })

      assert %{accepted: 2, duplicates: 1, rejected_count: 1, cohort: %{id: id, kind: :static}} =
               out

      materialize!(c, id)
      derived = &Ket.ID.derive_user(c.env, :app_user, &1)
      assert members(c, id) == Enum.sort([derived.("alice"), derived.("bob")])

      {:ok, _} =
        Ops.run("cohorts.import_csv", c.admin, %{
          project_id: c.prj.id,
          id: id,
          csv: "carol",
          mode: "append"
        })

      {:ok, coh} = Cohorts.get(c.prj.id, id)
      assert Enum.sort(coh.definition["ids"]) == ["alice", "bob", "carol"]

      {:ok, _} =
        Ops.run("cohorts.import_csv", c.admin, %{project_id: c.prj.id, id: id, csv: "dan"})

      {:ok, coh} = Cohorts.get(c.prj.id, id)
      assert coh.definition["ids"] == ["dan"]

      # usr_ ids as they are
      {:ok, %{cohort: %{id: uid}}} =
        Ops.run("cohorts.import_csv", c.admin, %{
          project_id: c.prj.id,
          name: "By id",
          id_type: "user_id",
          csv: usr(4)
        })

      materialize!(c, uid)
      assert members(c, uid) == [usr(4)]

      for bad <- [
            %{project_id: c.prj.id, csv: "x"},
            %{project_id: c.prj.id, name: "e", csv: "\n,\n"},
            %{project_id: c.prj.id, id: uid, csv: "x", mode: "append"}
          ],
          do:
            assert(
              {:error, %Ket.Error{code: :invalid_input}} =
                Ops.run("cohorts.import_csv", c.admin, bad)
            )

      dyn = create!(c, did("m"))

      assert {:error, %Ket.Error{code: :invalid_input}} =
               Ops.run("cohorts.import_csv", c.admin, %{
                 project_id: c.prj.id,
                 id: dyn.id,
                 csv: "x"
               })

      assert {:error, %Ket.Error{code: :forbidden}} =
               Ops.run("cohorts.import_csv", c.viewer, %{
                 project_id: c.prj.id,
                 name: "v",
                 csv: "x"
               })
    end
  end

  test "duplicate copies the definition under a new name", c do
    coh = create!(c, did("m", 2, 7))
    {:ok, copy} = Ops.run("cohorts.duplicate", c.admin, %{project_id: c.prj.id, id: coh.id})
    assert copy.name == "did m (copy)" and copy.id != coh.id and copy.definition == coh.definition

    {:ok, named} =
      Ops.run("cohorts.duplicate", c.admin, %{project_id: c.prj.id, id: coh.id, name: "Other"})

    assert named.name == "Other"
  end

  test "sequence rules: did A then B within N days", c do
    F.events(c.fx, [
      {"s1", 1, "a", day(5), env: c.envu},
      {"s2", 1, "b", day(4), env: c.envu},
      {"s3", 2, "a", day(9), env: c.envu},
      {"s4", 2, "b", day(1), env: c.envu},
      {"s5", 3, "b", day(5), env: c.envu},
      {"s6", 3, "a", day(4), env: c.envu}
    ])

    coh =
      create!(c, %{
        name: "seq",
        definition: %{
          rules: [
            %{scope: "behavior", op: "sequence", event: "a", then: "b", within_days: 2, days: 30}
          ]
        }
      })

    materialize!(c, coh.id)
    # 2 took 8 days, 3 did them the other way round
    assert members(c, coh.id) == [usr(1)]

    assert {:error, %Ket.Error{code: :invalid_input}} =
             Ops.run("cohorts.create", c.admin, %{
               project_id: c.prj.id,
               name: "bad",
               definition: %{rules: [%{scope: "behavior", op: "sequence", event: "a", days: 3}]}
             })
  end

  describe "save as cohort" do
    setup c do
      # day(2): users 1, 2 view; day(1): users 2, 3 view; 1 and 2 also buy
      F.events(c.fx, [
        {"v1", 1, "view", day(2), env: c.envu, os: "ios"},
        {"v2", 2, "view", day(2), env: c.envu, os: "android"},
        {"v3", 2, "view", day(1), env: c.envu, os: "android"},
        {"v4", 3, "view", day(1), env: c.envu, os: "ios"},
        {"b1", 1, "buy", "#{Date.add(Date.utc_today(), -2)} 11:00:00", env: c.envu},
        {"b2", 2, "buy", "#{Date.add(Date.utc_today(), -1)} 11:00:00", env: c.envu}
      ])

      :ok
    end

    defp from_insight(c, query, select) do
      Ops.run("cohorts.create_from_insight", c.admin, %{
        env_id: c.env,
        name: "saved",
        query: query,
        select: select
      })
    end

    defp bucket(n) do
      Date.utc_today() |> Date.add(-n) |> DateTime.new!(~T[00:00:00]) |> DateTime.to_unix()
    end

    test "a trends bucket, a breakdown value and the whole range", c do
      q = %{
        kind: "trends",
        date_range: %{from: "-7d"},
        interval: "day",
        series: [%{event: "view"}]
      }

      {:ok, day2} = from_insight(c, q, %{series: 0, bucket: bucket(2)})
      materialize!(c, day2.id)
      assert members(c, day2.id) == [usr(1), usr(2)]

      {:ok, all} = from_insight(c, q, %{series: 0})
      materialize!(c, all.id)
      assert members(c, all.id) == [usr(1), usr(2), usr(3)]

      bq = Map.put(q, :breakdown, %{scope: "event", prop: "$os"})
      {:ok, ios} = from_insight(c, bq, %{series: 0, breakdown: "ios"})
      materialize!(c, ios.id)
      assert members(c, ios.id) == [usr(1), usr(3)]

      for {query, sel} <- [
            {q, %{series: 3}},
            {q, %{series: 0, breakdown: "x"}},
            {bq, %{series: 0, breakdown: "$other"}},
            {bq, %{series: 0, breakdown: %{a: 1}}},
            {Map.put(q, :aggregation_group_type, "company"), %{series: 0}},
            {Map.put(q, :kind, "paths"), %{}}
          ],
          do: assert({:error, %Ket.Error{code: :invalid_input}} = from_insight(c, query, sel))
    end

    test "a saved insight keeps its members across runs until it is edited", c do
      q = %{
        kind: "trends",
        date_range: %{from: "-7d"},
        interval: "day",
        series: [%{event: "view"}]
      }

      {:ok, all} = from_insight(c, q, %{series: 0})
      materialize!(c, all.id)
      assert members(c, all.id) == [usr(1), usr(2), usr(3)]

      # a late event (or events expiring) no longer changes the snapshot
      F.events(c.fx, [{"late", 4, "view", day(1), env: c.envu}])
      assert %{size: 3} = materialize!(c, all.id)
      assert members(c, all.id) == [usr(1), usr(2), usr(3)]

      {:ok, coh} = Cohorts.get(c.prj.id, all.id)
      d = put_in(coh.definition, ["insight", "now"], System.os_time(:millisecond))
      {:ok, _} = Cohorts.update(c.prj.id, all.id, %{definition: d})
      materialize!(c, all.id)
      assert members(c, all.id) == [usr(1), usr(2), usr(3), usr(4)]
    end

    test "funnel steps and drop-offs", c do
      q = %{
        kind: "funnel",
        date_range: %{from: "-7d"},
        series: [%{event: "view"}, %{event: "buy"}],
        funnel: %{window: %{value: 1, unit: "day"}}
      }

      {:ok, converted} = from_insight(c, q, %{step: 2})
      {:ok, dropped} = from_insight(c, q, %{step: 2, dropoff: true})
      materialize!(c, converted.id)
      materialize!(c, dropped.id)
      assert members(c, converted.id) == [usr(1), usr(2)]
      assert members(c, dropped.id) == [usr(3)]

      assert {:error, %Ket.Error{code: :invalid_input}} =
               from_insight(c, q, %{step: 1, dropoff: true})
    end

    test "a retention cell; members only in the env it was run in", c do
      q = %{
        kind: "retention",
        date_range: %{from: "-7d"},
        interval: "day",
        series: [%{event: "view"}, %{event: "view"}],
        retention: %{periods: 3}
      }

      {:ok, back} = from_insight(c, q, %{cohort: bucket(2), period: 1})
      {:ok, whole} = from_insight(c, q, %{cohort: bucket(2), period: 0})
      materialize!(c, back.id)
      materialize!(c, whole.id)
      # of day(2)'s users (1, 2), only 2 viewed again the next day
      assert members(c, back.id) == [usr(2)]
      assert members(c, whole.id) == [usr(1), usr(2)]

      {:ok, other} =
        Tenancy.create_environment(%{
          project_id: c.prj.id,
          slug: "dev",
          name: "D",
          kind: :development
        })

      F.events(c.fx, [{"o1", 1, "view", day(2), env: uuid(other.id, "env")}])
      assert {:ok, %{size: 0}} = Cohorts.materialize(other.id, back.id)
    end

    test "a retention cell follows cumulative, brackets and the breakdown row", c do
      # day(2)'s cohort: user 1 also returns in period 2, user 2 in period 1
      F.events(c.fx, [{"v5", 1, "view", "#{Date.utc_today()} 00:00:01", env: c.envu}])

      q = %{
        kind: "retention",
        date_range: %{from: "-7d"},
        interval: "day",
        series: [%{event: "view"}, %{event: "view"}],
        retention: %{periods: 3}
      }

      saved = fn query, sel ->
        {:ok, coh} = from_insight(c, query, sel)
        materialize!(c, coh.id)
        members(c, coh.id)
      end

      cohort = bucket(2)
      assert saved.(q, %{cohort: cohort, period: 1}) == [usr(2)]

      assert saved.(put_in(q.retention[:cumulative], true), %{cohort: cohort, period: 1}) ==
               [usr(1), usr(2)]

      # column 1 covers periods 1-2
      assert saved.(%{q | retention: %{brackets: [2]}}, %{cohort: cohort, period: 1}) ==
               [usr(1), usr(2)]

      bq = Map.put(q, :breakdown, %{scope: "event", prop: "$os"})
      assert saved.(bq, %{cohort: cohort, period: 0, breakdown: "ios"}) == [usr(1)]

      assert {:error, %Ket.Error{code: :invalid_input}} =
               from_insight(c, q, %{cohort: cohort, period: 0, breakdown: "ios"})
    end

    test "an insight definition saved through cohorts.create is checked", c do
      {:ok, other} = Tenancy.create_org(%{slug: "other", name: "O"})
      {:ok, op} = Tenancy.create_project(%{org_id: other.id, slug: "o", name: "O"})

      {:ok, oe} =
        Tenancy.create_environment(%{project_id: op.id, slug: "p", name: "P", kind: :production})

      q = %{kind: "trends", date_range: %{from: "-7d"}, series: [%{event: "view"}]}

      def_for =
        &%{insight: %{env_id: &1, query: &2, select: %{series: 0}, now: 1_700_000_000_000}}

      assert {:ok, _} =
               Ops.run("cohorts.create", c.admin, %{
                 project_id: c.prj.id,
                 name: "ok",
                 kind: "static",
                 definition: def_for.(c.envu, q)
               })

      for d <- [def_for.(uuid(oe.id, "env"), q), def_for.(c.envu, Map.put(q, :kind, "paths"))],
          do:
            assert(
              {:error, %Ket.Error{code: :invalid_input}} =
                Ops.run("cohorts.create", c.admin, %{
                  project_id: c.prj.id,
                  name: "bad",
                  kind: "static",
                  definition: d
                })
            )
    end
  end

  test "size history, newest first", c do
    F.events(c.fx, [{"h1", 1, "m", day(1), env: c.envu}])
    coh = create!(c, did("m"))
    materialize!(c, coh.id)
    F.events(c.fx, [{"h2", 2, "m", day(1), env: c.envu}])
    materialize!(c, coh.id)

    {:ok, %{points: [p2, p1]}} =
      Ops.run("cohorts.size_history", c.viewer, %{env_id: c.env, id: coh.id})

    assert {p2.size, p1.size} == {2, 1} and p2.version > p1.version
  end

  test "export: members with user properties, JSON and CSV pages", c do
    F.events(c.fx, [{"e1", 1, "m", day(1), env: c.envu}, {"e2", 2, "m", day(1), env: c.envu}])

    props(c, [
      {1, "email", ~s("a@x.io"), 1},
      {1, "plan", ~s("pro, plus"), 1},
      {2, "email", ~s("b@x.io"), 1}
    ])

    coh = create!(c, did("m"))
    materialize!(c, coh.id)

    {:ok, page} =
      Ops.run("cohorts.export", c.viewer, %{
        env_id: c.env,
        id: coh.id,
        properties: ["email", "plan"],
        format: "csv",
        limit: 1
      })

    assert page.members == [
             %{user_id: usr(1), properties: %{"email" => "a@x.io", "plan" => "pro, plus"}}
           ]

    assert page.csv == "user_id,email,plan\r\n#{usr(1)},a@x.io,\"pro, plus\"\r\n"
    assert page.next == usr(1)

    {:ok, page2} =
      Ops.run("cohorts.export", c.viewer, %{
        env_id: c.env,
        id: coh.id,
        properties: ["email", "plan"],
        after: page.next
      })

    assert page2.members == [
             %{user_id: usr(2), properties: %{"email" => "b@x.io", "plan" => nil}}
           ]

    refute Map.has_key?(page2, :csv)

    # a formula from an end user is neutralized; a property stored under a merged id still reads
    props(c, [{2, "evil", ~s("=1+1"), 1}, {9, "alias", ~s("via9"), 1}])

    Ch.query!(c.fx.w, """
    INSERT INTO #{c.fx.db}.user_id_overrides (env_id, from_user_id, to_user_id, from_distinct_id, reason, version, is_deleted, created_at)
    SELECT toUUID('#{c.envu}'), toUUID('#{F.uuid(9)}'), toUUID('#{F.uuid(2)}'), 'x', 'identify', 1, 0, now64(3)
    """)

    Ch.query!(c.fx.w, "SYSTEM RELOAD DICTIONARY #{c.fx.db}.user_overrides_dict")

    {:ok, page3} =
      Ops.run("cohorts.export", c.viewer, %{
        env_id: c.env,
        id: coh.id,
        properties: ["evil", "alias"],
        format: "csv",
        after: page.next
      })

    assert page3.csv == "user_id,evil,alias\r\n#{usr(2)},'=1+1,via9\r\n"

    {:ok, %{members: [%{properties: %{}}, _]}} =
      Ops.run("cohorts.export", c.viewer, %{env_id: c.env, id: coh.id})
  end

  test "export: PII-tagged values are masked without pii:read (OD-26); every export is audited",
       c do
    F.events(c.fx, [{"e1", 1, "m", day(1), env: c.envu}])
    props(c, [{1, "email", ~s("a@x.io"), 1}, {1, "plan", ~s("pro"), 1}])
    coh = create!(c, did("m"))
    materialize!(c, coh.id)
    {:ok, _, _} = Ket.Events.update_property(c.prj.id, "email", %{pii: "hash"})
    params = %{env_id: c.env, id: coh.id, properties: ["email", "plan"], format: "csv"}

    {:ok, page} = Ops.run("cohorts.export", c.viewer, params)

    assert page.members == [
             %{user_id: usr(1), properties: %{"email" => "[pii]", "plan" => "pro"}}
           ]

    assert page.csv == "user_id,email,plan\r\n#{usr(1)},[pii],pro\r\n"

    # org admin holds pii:read
    {:ok, page} = Ops.run("cohorts.export", c.admin, params)

    assert page.members == [
             %{user_id: usr(1), properties: %{"email" => "a@x.io", "plan" => "pro"}}
           ]

    assert Repo.aggregate(
             from(a in "audit_entries", where: a.op == "read:cohorts.export"),
             :count
           ) ==
             2
  end

  test "edits and one-cohort runs bump the env's config_version", c do
    v0 = Tenancy.get_environment(c.env).config_version
    coh = create!(c, did("m"))
    v1 = Tenancy.get_environment(c.env).config_version
    assert v1 > v0

    {:ok, _} = Ops.run("cohorts.update", c.admin, %{project_id: c.prj.id, id: coh.id, name: "x"})
    v2 = Tenancy.get_environment(c.env).config_version
    assert v2 > v1

    {:ok, _} = Cohorts.materialize(c.env, coh.id, bump: true)
    assert Tenancy.get_environment(c.env).config_version > v2
  end

  test "one materialization of a cohort in an env at a time across the cluster", c do
    coh = create!(c, did("m"))
    lock = {{Ket.Cohorts, c.env, coh.id}, self()}
    true = :global.set_lock(lock)
    t = Task.async(fn -> Cohorts.materialize(c.env, coh.id) end)
    assert Task.yield(t, 300) == nil
    :global.del_lock(lock)
    assert {:ok, %{size: 0}} = Task.await(t)
  end
end
