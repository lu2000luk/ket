defmodule Ket.Flags.LifecycleTest do
  # 05 §7.2: flags.stale_report over real ClickHouse flag_exposures, and flags.upload_code_refs.
  use Ket.RepoCase, async: false

  alias Ket.{Actor, Error, Ops, Tenancy}
  alias Ket.Flags.{EnvState, Flag, Lifecycle, Store}
  alias Ket.QueryFixture, as: F
  alias Ket.Tenancy.{Member, ProjectGrant}

  @host System.get_env("KET_DEPS_HOST", "127.0.0.1")
  @sys %Actor{kind: :system}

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

  setup do
    {:ok, org} = Tenancy.create_org(%{slug: "acme", name: "Acme"})
    {:ok, p} = Tenancy.create_project(%{org_id: org.id, slug: "app", name: "App"})

    {:ok, prod} =
      Tenancy.create_environment(%{project_id: p.id, slug: "prod", name: "P", kind: :production})

    {:ok, dev} =
      Tenancy.create_environment(%{project_id: p.id, slug: "dev", name: "D", kind: :development})

    mem = Repo.insert!(%Member{email: "m#{System.unique_integer([:positive])}@b.c"})
    Repo.insert!(%ProjectGrant{project_id: p.id, member_id: mem.id, role: "developer"})
    actor = %Actor{kind: :member, id: mem.id, org_id: org.id, request_id: "req-1"}
    %{p: p, prod: prod, dev: dev, actor: actor}
  end

  defp uuid(env_id) do
    {:ok, bin} = Ket.ID.decode(env_id, "env")
    Ecto.UUID.load!(bin)
  end

  # flag_exposures rows: {env, flag_key, variant, days_ago, exposures}
  defp exposures(fx, rows) do
    selects =
      for {env, key, variant, ago, n} <- rows do
        """
        SELECT toUUID('#{uuid(env.id)}'), '#{key}', today() - #{ago}, generateUUIDv4(), '#{variant}',
          now64(3), now64(3), toUInt64(#{n}), 365
        """
      end

    Ch.query!(
      fx.w,
      """
      INSERT INTO #{fx.db}.flag_exposures (env_id, flag_key, day, user_id, variant, first_ts, last_ts,
        exposures, retention_days)
      #{Enum.join(selects, "UNION ALL\n")}
      """,
      [],
      settings: [insert_deduplicate: 0]
    )
  end

  # backdates a flag (and its states) so it is neither new nor recently changed
  defp age!(c, key, days) do
    at = DateTime.add(DateTime.utc_now(), -days * 86_400, :second)
    {:ok, f} = Store.get_definition(c.p.id, key)
    Repo.update_all(from(x in Flag, where: x.id == ^f.id), set: [inserted_at: at, updated_at: at])

    Repo.update_all(from(s in EnvState, where: s.flag_id == ^f.id),
      set: [updated_at: at]
    )
  end

  defp create!(c, key, attrs \\ %{}) do
    {:ok, _} =
      Store.create(c.p.id, Map.merge(%{key: key, name: key, value_type: "boolean"}, attrs), @sys)
  end

  test "statuses from exposures, lifecycle and changes; code refs decide safe_to_archive", c do
    for k <- ~w(launched inactive mixed perm expired) do
      create!(c, k, if(k == "perm", do: %{lifecycle: "permanent"}, else: %{}))
      age!(c, k, 40)
    end

    create!(c, "fresh")
    {:ok, _} = Store.update_definition(c.p.id, "expired", %{expires_on: "2020-01-01"}, @sys)
    age!(c, "expired", 40)

    exposures(c.fx, [
      {c.prod, "launched", "on", 1, 5000},
      {c.dev, "launched", "off", 2, 50},
      {c.prod, "mixed", "on", 1, 10},
      {c.prod, "mixed", "off", 3, 10},
      {c.prod, "perm", "on", 2, 100},
      {c.prod, "expired", "on", 2, 100},
      {c.prod, "inactive", "on", 45, 100}
    ])

    {:ok, 1} =
      Ops.run("flags.upload_code_refs", c.actor, %{
        "project_id" => c.p.id,
        "repo" => "github.com/acme/app",
        "branch" => "main",
        "commit_sha" => "abc",
        "refs" => [%{"flag_key" => "inactive", "path" => "src/a.ts", "line" => 3}]
      })
      |> then(fn {:ok, %{stored: n}} -> {:ok, n} end)

    assert {:ok, %{flags: flags}} =
             Ops.run("flags.stale_report", c.actor, %{"project_id" => c.p.id}, conn: c.fx.r)

    by = Map.new(flags, &{&1.key, &1})

    assert %{status: "stale", launched: true, dominant_variant: "on", safe_to_archive: true} =
             by["launched"]

    assert %{status: "stale", inactive: true, code_refs: 1, safe_to_archive: false} =
             by["inactive"]

    assert %{status: "active", launched: false} = by["mixed"]
    # permanent flags are never stale
    assert %{status: "launched"} = by["perm"]
    assert %{status: "stale", expired: true} = by["expired"]
    assert %{status: "new"} = by["fresh"]

    assert {:ok, %{flags: [%{key: "fresh"}]}} =
             Ops.run("flags.stale_report", c.actor, %{"project_id" => c.p.id, "status" => "new"},
               conn: c.fx.r
             )

    assert {:ok,
            %{
              refs: [
                %{
                  repo: "github.com/acme/app",
                  branch: "main",
                  path: "src/a.ts",
                  line: 3,
                  commit_sha: "abc"
                }
              ],
              next: nil
            }} =
             Ops.run("flags.list_code_refs", c.actor, %{
               "project_id" => c.p.id,
               "key" => "inactive"
             })

    # a re-upload replaces the branch's refs
    assert {:ok, %{stored: 0}} =
             Ops.run("flags.upload_code_refs", c.actor, %{
               "project_id" => c.p.id,
               "repo" => "github.com/acme/app",
               "branch" => "main",
               "commit_sha" => "def",
               "refs" => []
             })

    assert Lifecycle.code_refs(c.p.id, "inactive") == []
  end

  test "a flag tracking no exposures reports no_data, never inactive", c do
    create!(c, "cfg", %{value_type: "json", variants: [%{key: "a", value: %{}}]})
    age!(c, "cfg", 40)

    assert {:ok, %{flags: [%{key: "cfg", no_data: true, inactive: false, status: "active"}]}} =
             Ops.run("flags.stale_report", c.actor, %{"project_id" => c.p.id}, conn: c.fx.r)
  end

  test "code refs page by repo, branch, path and line", c do
    refs = for l <- [9, 2, 5], do: %{"flag_key" => "f", "path" => "a.ts", "line" => l}

    for branch <- ["main", "dev"] do
      {:ok, _} =
        Ops.run("flags.upload_code_refs", c.actor, %{
          "project_id" => c.p.id,
          "repo" => "r",
          "branch" => branch,
          "commit_sha" => "s",
          "refs" => refs
        })
    end

    input = %{"project_id" => c.p.id, "key" => "f", "limit" => 4}
    assert {:ok, %{refs: page1, next: next}} = Ops.run("flags.list_code_refs", c.actor, input)

    assert {:ok, %{refs: page2, next: nil}} =
             Ops.run("flags.list_code_refs", c.actor, Map.put(input, "after", next))

    assert Enum.map(page1 ++ page2, &{&1.branch, &1.line}) ==
             [{"dev", 2}, {"dev", 5}, {"dev", 9}, {"main", 2}, {"main", 5}, {"main", 9}]

    assert {:ok, %{refs: []}} =
             Ops.run("flags.list_code_refs", c.actor, %{"project_id" => c.p.id, "key" => "g"})
  end

  test "daily exposures per variant of one flag in one env", c do
    create!(c, "f")

    exposures(c.fx, [
      {c.prod, "f", "on", 0, 5},
      {c.prod, "f", "on", 0, 3},
      {c.prod, "f", "off", 1, 2},
      {c.prod, "f", "on", 40, 9},
      {c.dev, "f", "on", 0, 7},
      {c.prod, "g", "on", 0, 1}
    ])

    today = Date.utc_today()

    assert {:ok, %{days: 30, series: series}} =
             Ops.run("flags.exposures", c.actor, %{"env_id" => c.prod.id, "key" => "f"},
               conn: c.fx.r
             )

    assert series == [
             %{day: Date.to_iso8601(Date.add(today, -1)), variant: "off", units: 1, exposures: 2},
             %{day: Date.to_iso8601(today), variant: "on", units: 2, exposures: 8}
           ]

    assert {:ok, %{days: 1, series: [%{variant: "on"}]}} =
             Ops.run(
               "flags.exposures",
               c.actor,
               %{"env_id" => c.prod.id, "key" => "f", "days" => 1},
               conn: c.fx.r
             )

    assert {:error, %Error{code: :invalid_input}} =
             Ops.run("flags.exposures", c.actor, %{
               "env_id" => c.prod.id,
               "key" => "f",
               "days" => 91
             })
  end

  test "exposures and code refs need flags:read on the project", c do
    create!(c, "f")
    {:ok, other} = Tenancy.create_org(%{slug: "other", name: "Other"})
    mem = Repo.insert!(%Member{email: "x#{System.unique_integer([:positive])}@b.c"})
    outsider = %Actor{kind: :member, id: mem.id, org_id: other.id, request_id: "req-2"}

    for {op, input} <- [
          {"flags.exposures", %{"env_id" => c.prod.id, "key" => "f"}},
          {"flags.list_code_refs", %{"project_id" => c.p.id, "key" => "f"}}
        ] do
      assert {:error, %Error{code: code}} = Ops.run(op, outsider, input)
      assert code in [:forbidden, :not_found], "#{op}: #{code}"
    end
  end

  test "bad code refs are refused", c do
    assert {:error, %Error{code: :invalid_input}} =
             Ops.run("flags.upload_code_refs", c.actor, %{
               "project_id" => c.p.id,
               "repo" => "",
               "branch" => "main",
               "commit_sha" => "x",
               "refs" => []
             })
  end
end
