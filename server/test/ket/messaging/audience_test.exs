defmodule Ket.Messaging.AudienceTest do
  # Broadcast audiences (#417, 22 §4): an uploaded list imported into `audience_list_members` (match, invalid,
  # duplicate and unmatched rows, the unmatched file behind pii:read, masked member attrs), created profiles with
  # their consent records, audience resolution (union, intersection, exclusion, cohort, filter and list parts, the
  # MD5 sample, merged identities) with result parity on every analytics backend, and broadcasts.estimate against
  # the members a planned run pages. Oban and the app env are node-global: not async.
  use Ket.AnalyticsCase, repo: true

  import Ecto.Query, only: [from: 2]

  alias Ket.{Cohorts, Ops, Storage}
  alias Ket.Messaging.{Audience, AudienceList, AudienceLists, Journeys}
  alias Ket.Messaging.Broadcasts.Estimate
  alias Ket.Ops.Messaging.EnrollmentView
  alias Ket.QueryFixture, as: F
  alias Ket.Tenancy.{Member, ProjectGrant}
  alias Ket.Test.ConnectorsFixture

  @moduletag :tmp_dir

  setup_all do
    fx = F.setup_db()
    cfg = [ch: fx.w, database: fx.db, canon_fn: fx.canon]
    Application.put_env(:ket, Cohorts, cfg)
    Application.put_env(:ket, AudienceLists, cfg)

    on_exit(fn ->
      Application.delete_env(:ket, Cohorts)
      Application.delete_env(:ket, AudienceLists)
      F.drop(fx)
    end)

    %{fx: Map.take(fx, [:backend, :db, :canon, :w, :r]), cfg: cfg}
  end

  setup %{tmp_dir: dir, cfg: cfg} = ctx do
    c = ConnectorsFixture.tenancy()
    opts = Ket.Jobs.options(false, Ket.Application.jobs())
    start_supervised!({Oban, Keyword.put(opts, :testing, :manual)})

    storage = Application.get_env(:ket, Ket.Storage)
    Application.put_env(:ket, Ket.Storage, root: dir)
    me = self()

    emit = fn env, events ->
      send(me, {:emitted, env, events})
      {:ok, %{rejected: []}}
    end

    Application.put_env(:ket, AudienceLists, cfg ++ [emit: emit])

    on_exit(fn ->
      Application.put_env(:ket, AudienceLists, cfg)

      if storage,
        do: Application.put_env(:ket, Ket.Storage, storage),
        else: Application.delete_env(:ket, Ket.Storage)
    end)

    viewer = Repo.insert!(%Member{email: "v@b.c"})
    Repo.insert!(%ProjectGrant{project_id: c.project, member_id: viewer.id, role: "viewer"})

    c =
      Map.merge(c, %{
        fx: ctx.fx,
        envu: uuid(c.env, "env"),
        viewer: %Ket.Actor{kind: :member, id: viewer.id, org_id: c.org}
      })

    seed(c)
    c
  end

  defp uuid(id, prefix) do
    {:ok, bin} = Ket.ID.decode(id, prefix)
    Ecto.UUID.load!(bin)
  end

  defp usr(n), do: Ket.ID.encode("usr", Ecto.UUID.dump!(F.uuid(n)))

  defp day, do: "#{Date.add(Date.utc_today(), -1)} 10:00:00"

  defp props(c, rows) do
    for {user, key, value} <- rows do
      F.exec!(c.fx, """
      INSERT INTO #{c.fx.db}.user_properties (env_id, user_id, key, value, value_type, version, is_deleted, ts, source_uuid)
      SELECT toUUID('#{c.envu}'), toUUID('#{F.uuid(user)}'), '#{key}', '#{value}', 'string', 1, 0, now64(3), generateUUIDv4()
      """)
    end
  end

  # users 1..8; 1-3 in IT, 4-5 in DE; 1 and 4 on plan pro; 1..6 have an email
  defp seed(c) do
    F.events(c.fx, for(n <- 1..8, do: {"#{c.env}-#{n}", n, "view", day(), env: c.envu}))

    props(
      c,
      for(n <- 1..6, do: {n, "$email", ~s("u#{n}@example.com")}) ++
        [
          {1, "country", ~s("IT")},
          {2, "country", ~s("IT")},
          {3, "country", ~s("IT")},
          {4, "country", ~s("DE")},
          {5, "country", ~s("DE")},
          {1, "plan", ~s("pro")},
          {4, "plan", ~s("pro")}
        ]
    )
  end

  defp merge(c, from, to) do
    F.exec!(c.fx, """
    INSERT INTO #{c.fx.db}.user_id_overrides (env_id, from_user_id, to_user_id, from_distinct_id, reason, version, is_deleted, created_at)
    SELECT toUUID('#{c.envu}'), toUUID('#{F.uuid(from)}'), toUUID('#{F.uuid(to)}'), 'x', 'identify', 1, 0, now64(3)
    """)

    F.exec!(c.fx, "SYSTEM RELOAD DICTIONARY #{c.fx.db}.user_overrides_dict")
  end

  defp list!(c, csv, attrs \\ %{}) do
    {:ok, l} =
      Ops.run(
        "audience_lists.create",
        c.admin,
        Map.merge(
          %{
            env_id: c.env,
            name: "L",
            id_column: "Email",
            id_kind: "email",
            columns: ["First name"]
          },
          attrs
        )
      )

    {:ok, %{audience_list: %{status: "importing"}, upload: nil}} =
      Ops.run("audience_lists.upload", c.admin, %{env_id: c.env, id: l.id, content: csv})

    [job] =
      Repo.all(
        from(j in Oban.Job,
          where: j.worker == "Ket.Messaging.Jobs.AudienceImport" and j.state == "available"
        )
      )

    :ok = AudienceLists.import(job.args)
    Repo.delete!(job)
    {:ok, l} = Ops.run("audience_lists.get", c.admin, %{env_id: c.env, id: l.id})
    l
  end

  defp env(c), do: Ket.Tenancy.get_environment(c.env)

  defp members(c, a) do
    {:ok, a} = Audience.check(env(c), a)
    {:ok, %{members: m}} = Audience.page(c.env, a, nil)
    {:ok, %{audience: n}} = Audience.count(c.env, a)
    assert n == length(m)
    Enum.sort(m)
  end

  @csv "Email,First name\nU1@Example.com,Ann\nu4@example.com,Dan\nnobody@example.com,No\nbad-address,Bad\nu1@example.com,Again\n"

  test "an upload: matched, unmatched, invalid and duplicate rows; the unmatched file needs pii:read",
       c do
    l = list!(c, @csv)

    assert {l.status, l.size} == {"ready", 2}

    assert Map.take(
             l.import,
             ~w(status rows matched unmatched invalid duplicates created members)
           ) == %{
             "status" => "done",
             "rows" => 5,
             "matched" => 2,
             "unmatched" => 1,
             "invalid" => 1,
             "duplicates" => 1,
             "created" => 0,
             "members" => 2
           }

    assert l.import["invalid_rows"] == [%{"line" => 5, "reason" => "invalid email"}]
    refute Map.has_key?(l.import, "unmatched_key")

    {:ok, page} = Ops.run("audience_lists.members", c.admin, %{env_id: c.env, id: l.id})

    assert Enum.map(page.members, &{&1.user_id, &1.attrs}) |> Enum.sort() ==
             Enum.sort([{usr(1), %{"First name" => "Ann"}}, {usr(4), %{"First name" => "Dan"}}])

    assert hd(page.members).id_hash =~ ~r/\A[0-9a-f]{64}\z/

    {:ok, masked} = Ops.run("audience_lists.members", c.viewer, %{env_id: c.env, id: l.id})
    assert Enum.all?(masked.members, &(&1.attrs == %{"First name" => "[pii]"}))

    assert {:error, %Ket.Error{code: :forbidden}} =
             Ops.run("audience_lists.unmatched", c.viewer, %{env_id: c.env, id: l.id})

    assert {:ok, %{rows: 2, url: url}} =
             Ops.run("audience_lists.unmatched", c.admin, %{env_id: c.env, id: l.id})

    assert is_binary(url)

    key = Repo.get!(AudienceList, l.id).import["unmatched_key"]
    {:ok, file} = Storage.get(key)

    assert IO.iodata_to_binary(file) ==
             "line,identifier,reason\r\n4,nobody@example.com,no matching user\r\n5,bad-address,invalid email\r\n"

    # a second import replaces the snapshot; the first is retired
    l2 = list_again!(c, l.id, "Email\nu2@example.com\n")
    assert {l2.size, l2.import["members"]} == {1, 1}
    assert members(c, %{"include" => [%{"list" => l.id}]}) == [usr(2)]
  end

  defp list_again!(c, id, csv) do
    {:ok, _} = Ops.run("audience_lists.upload", c.admin, %{env_id: c.env, id: id, content: csv})
    [job] = Repo.all(from(j in Oban.Job, where: j.worker == "Ket.Messaging.Jobs.AudienceImport"))
    :ok = AudienceLists.import(job.args)
    {:ok, l} = Ops.run("audience_lists.get", c.admin, %{env_id: c.env, id: id})
    l
  end

  test "create_profiles needs attested consent; each created profile carries a consent record",
       c do
    assert {:error, %Ket.Error{code: :invalid_input}} =
             Ops.run("audience_lists.create", c.admin, %{
               env_id: c.env,
               name: "X",
               unmatched_policy: "create_profiles"
             })

    env_id = c.env

    l =
      list!(c, "Email,First name\nu1@example.com,Ann\nnew@example.com,Neo\n", %{
        unmatched_policy: "create_profiles",
        consent_basis: "attested"
      })

    assert Map.take(l.import, ~w(matched unmatched created members)) ==
             %{"matched" => 1, "unmatched" => 0, "created" => 1, "members" => 2}

    assert_received {:emitted, ^env_id, [consent, set]}
    anon = consent["anonymous_id"]
    assert "aul:" <> _ = anon

    assert %{
             "event" => "$consent",
             "consent" => 0x4003,
             "properties" => %{
               "purposes" => %{"analytics" => true, "marketing" => true},
               "source" => "import",
               "policy_version" => "attested"
             }
           } = consent

    assert %{
             "event" => "$set",
             "anonymous_id" => ^anon,
             "set" => %{"$email" => "new@example.com", "First name" => "Neo"}
           } =
             set

    {:ok, page} = Ops.run("audience_lists.members", c.admin, %{env_id: c.env, id: l.id})
    assert Ket.ID.derive_user(c.env, :anonymous, anon) in Enum.map(page.members, & &1.user_id)
  end

  test "a profile whose events ingest rejected is not created and stays unmatched", c do
    me = self()

    emit = fn _env, events ->
      send(me, {:emitted, events})
      # rejects the $set of the second created profile
      {:ok, %{rejected: [%{index: 3, code: "invalid_event"}]}}
    end

    Application.put_env(:ket, AudienceLists, c.cfg ++ [emit: emit])

    l =
      list!(c, "Email,First name
new1@example.com,A
new2@example.com,B
", %{
        unmatched_policy: "create_profiles",
        consent_basis: "attested"
      })

    assert Map.take(l.import, ~w(matched unmatched created members)) ==
             %{"matched" => 0, "unmatched" => 1, "created" => 1, "members" => 1}

    assert_received {:emitted, [first | _]}
    {:ok, page} = Ops.run("audience_lists.members", c.admin, %{env_id: c.env, id: l.id})

    assert Enum.map(page.members, & &1.user_id) ==
             [Ket.ID.derive_user(c.env, :anonymous, first["anonymous_id"])]
  end

  test "enrollment views mask the list columns in vars without pii:read" do
    e =
      Map.new(
        ~w(id journey_id version user_id app_user_id node step_seq state waiting_for next_at goal_reached_at test
           trace inserted_at updated_at)a,
        &{&1, nil}
      )
      |> Map.put(:vars, %{"$broadcast_run" => 1, "$list" => %{"Name" => "Ada"}})

    assert EnrollmentView.render(e).vars["$list"] == %{"Name" => "Ada"}

    assert EnrollmentView.render(e, true).vars ==
             %{"$broadcast_run" => 1, "$list" => %{"Name" => "[pii]"}}
  end

  test "previewing a URL list masks its rows without pii:read", c do
    Application.put_env(
      :ket,
      AudienceLists,
      c.cfg ++ [fetch: fn _url -> {:ok, "Email,Name
ada@example.com,Ada
"} end]
    )

    {:ok, l} =
      Ops.run("audience_lists.create", c.admin, %{
        env_id: c.env,
        name: "U",
        source: "url",
        url: "https://lists.example.com/l.csv",
        refresh_s: 3600,
        id_column: "Email",
        id_kind: "email"
      })

    dev = Repo.insert!(%Member{email: "d@b.c"})
    Repo.insert!(%ProjectGrant{project_id: c.project, member_id: dev.id, role: "developer"})
    dev = %Ket.Actor{kind: :member, id: dev.id, org_id: c.org}

    assert {:ok, %{rows: [["ada@example.com", "Ada"]]}} =
             Ops.run("audience_lists.preview", c.admin, %{env_id: c.env, id: l.id})

    assert {:ok, %{rows: [["[pii]", "[pii]"]]}} =
             Ops.run("audience_lists.preview", dev, %{env_id: c.env, id: l.id})

    # a file the caller sends is its own data
    assert {:ok, %{rows: [["ada@example.com", "Ada"]]}} =
             Ops.run("audience_lists.preview", dev, %{
               env_id: c.env,
               content: "Email,Name
ada@example.com,Ada
"
             })
  end

  test "union, intersection, exclusion, cohorts and the MD5 sample give the same recipients on every backend",
       c do
    l = list!(c, @csv)
    it = %{"filter" => [%{"prop" => "country", "op" => "eq", "value" => "IT"}]}
    pro = %{"filter" => [%{"prop" => "plan", "op" => "eq", "value" => "pro"}]}
    list = %{"list" => l.id}

    assert parity(members(c, %{"include" => [it, list]}), :any) == Enum.map([1, 2, 3, 4], &usr/1)
    assert parity(members(c, %{"include" => [it, list], "match" => "all"}), :all) == [usr(1)]

    assert parity(members(c, %{"include" => [it, list], "exclude" => [pro]}), :exclude) == [
             usr(2),
             usr(3)
           ]

    {:ok, coh} =
      Ops.run("cohorts.create", c.admin, %{
        project_id: c.project,
        name: "IT",
        definition: %{rules: [%{scope: "user", prop: "country", op: "eq", value: "IT"}]}
      })

    {:ok, _} = Cohorts.materialize(c.env, coh.id)

    assert parity(
             members(c, %{"include" => [%{"cohort" => coh.id}], "exclude" => [list]}),
             :cohort
           ) ==
             [usr(2), usr(3)]

    {:ok, a} =
      Audience.check(env(c), %{
        "include" => [it, list],
        "exclude" => [],
        "limit" => 2,
        "sample_seed" => "s"
      })

    {:ok, counts} = Audience.count(c.env, a)
    assert counts == %{audience: 2, include: [3, 2], exclude: []}

    {:ok, %{members: sampled}} = Audience.page(c.env, a, nil)

    # the documented order: lowercase hex MD5 of "<seed>:<user uuid>"
    expected =
      [1, 2, 3, 4]
      |> Enum.sort_by(&Base.encode16(:crypto.hash(:md5, "s:" <> F.uuid(&1)), case: :lower))
      |> Enum.take(2)
      |> Enum.map(&usr/1)
      |> Enum.sort()

    assert parity(Enum.sort(sampled), :sample) == expected
  end

  test "a merged user is one recipient: list rows of both ids land on the canonical user", c do
    merge(c, 5, 6)
    l = list!(c, "Email\nu5@example.com\nu6@example.com\n")
    assert l.import["matched"] == 2

    assert parity(members(c, %{"include" => [%{"list" => l.id}]}), :merged) == [usr(6)]
  end

  test "broadcasts.estimate matches the planned run's members and where on the fixture", c do
    block = %{
      "audience" => %{
        "include" => [%{"filter" => [%{"prop" => "country", "op" => "eq", "value" => "IT"}]}],
        "where" => ~s(user.props.plan == "pro")
      },
      "channels" => [%{"channel" => "in_app"}],
      "variants" => [%{"key" => "a", "content" => %{"in_app" => %{"message" => "promo"}}}]
    }

    {:ok, b} =
      Ops.run("broadcasts.create", c.admin, %{
        env_id: c.env,
        key: "promo",
        name: "Promo",
        broadcast: block
      })

    assert b.audience["where"] == ~s(user.props.plan == "pro")
    assert %{valid: true} = Journeys.validate(env(c), b.draft)

    {:ok, est} = Ops.run("broadcasts.estimate", c.admin, %{env_id: c.env, id: "promo"})
    assert {est.audience, est.sample, est.parts} == {3, 3, %{include: [3], exclude: []}}

    [ch] = est.channels

    assert {ch.channel, ch.reachable, ch.suppressed} ==
             {"in_app", 1, [%{reason: "audience", recipients: 2, rate: 0.6667}]}

    [lo, hi] = ch.interval
    assert lo <= 1 and 1 <= hi

    # the planned run: the audience's pages, then `where` per recipient
    {:ok, a} = Audience.check(env(c), block["audience"])
    {:ok, %{members: planned}} = Audience.page(c.env, a, nil)
    assert Enum.sort(planned) == [usr(1), usr(2), usr(3)]

    assert est.first_reachable == [
             %{channel: "in_app", recipients: 1, rate: 0.3333},
             %{channel: "none", recipients: 2, rate: 0.6667}
           ]
  end

  test "the split: holdout, then weighted variants by largest remainder" do
    b = %{
      "holdout" => %{"fraction" => 10_000},
      "variants" => [%{"key" => "a", "weight" => 66_667}, %{"key" => "b", "weight" => 33_333}]
    }

    assert Estimate.split(b, 1000) == %{
             mode: "split",
             holdout: 100,
             test: 900,
             remainder: 0,
             variants: [%{key: "a", recipients: 600}, %{key: "b", recipients: 300}]
           }

    b = Map.put(b, "ab", %{"mode" => "test_then_winner", "test_fraction" => 20_000})

    assert %{
             holdout: 100,
             test: 200,
             remainder: 700,
             variants: [%{recipients: 133}, %{recipients: 67}]
           } = Estimate.split(b, 1000)
  end
end
