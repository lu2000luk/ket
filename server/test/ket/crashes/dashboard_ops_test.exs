defmodule Ket.Crashes.DashboardOpsTest do
  # The read Ops the crash dashboard added (#103): issues.trends and issues.tags against a real ClickHouse,
  # issues.list first_release and artifacts.list_uploads. The issue writer, boot ch_url and storage root are
  # node-global: not async.
  use Ket.AnalyticsCase, repo: true

  alias Ket.{Actor, Ops, Tenancy}
  alias Ket.Crashes.{Grouping, IssueWriter}
  alias Ket.QueryFixture, as: F
  alias Ket.Tenancy.{Member, Membership, ProjectGrant}

  @moduletag :tmp_dir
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

  setup %{tmp_dir: dir} do
    old = Application.get_env(:ket, Ket.Storage)
    Application.put_env(:ket, Ket.Storage, root: dir)
    on_exit(fn -> Application.put_env(:ket, Ket.Storage, old || []) end)

    {:ok, org} = Tenancy.create_org(%{slug: "acme", name: "Acme"})
    {:ok, p} = Tenancy.create_project(%{org_id: org.id, slug: "app", name: "App"})

    {:ok, env} =
      Tenancy.create_environment(%{project_id: p.id, slug: "prod", name: "P", kind: :custom})

    owner = Repo.insert!(%Member{email: "o#{System.unique_integer([:positive])}@b.c"})
    Repo.insert!(%Membership{org_id: org.id, member_id: owner.id, role: "owner"})
    viewer = Repo.insert!(%Member{email: "v#{System.unique_integer([:positive])}@b.c"})
    Repo.insert!(%ProjectGrant{project_id: p.id, member_id: viewer.id, role: "viewer"})
    IssueWriter.flush()

    %{
      project: p,
      env: env,
      owner: %Actor{kind: :member, id: owner.id, org_id: org.id, request_id: "r1"},
      viewer: %Actor{kind: :member, id: viewer.id, org_id: org.id, request_id: "r2"}
    }
  end

  defp issue(env, n, release) do
    f = Grouping.hash(["dash", Integer.to_string(n)])
    id = Ket.ID.derive_issue(env.id, f)

    :ok =
      IssueWriter.seen(%{
        env_id: env.id,
        issue_id: id,
        fingerprint: Base.encode16(f, case: :lower),
        title: "TypeError: boom #{n}",
        culprit: "f (a.js)",
        platform: "javascript",
        level: "error",
        priority: 2,
        ts: DateTime.utc_now(),
        release: release,
        assignee: nil,
        event: nil
      })

    id
  end

  defp uuid(id, prefix) do
    {:ok, bin} = Ket.ID.decode(id, prefix)
    Ecto.UUID.cast!(bin)
  end

  defp occurrence(fx, env, issue_id, n, ago_s, props) do
    ts =
      DateTime.utc_now()
      |> DateTime.add(-ago_s, :second)
      |> Calendar.strftime("%Y-%m-%d %H:%M:%S")

    Ch.query!(
      fx.w,
      """
      INSERT INTO #{fx.db}.crash_occurrences (env_id, ts, uuid, issue_id, release, os, platform, level,
        properties, received_at, retention_days)
      SELECT toUUID({env:String}), toDateTime64({ts:String}, 3, 'UTC'), toUUID({uuid:String}),
        toUUID({issue:String}), 'web@1.0', 'Windows', 'javascript', 'error', CAST({props:String}, 'JSON'),
        toDateTime64({ts:String}, 3, 'UTC'), 365
      """,
      %{
        "env" => uuid(env.id, "env"),
        "ts" => ts,
        "uuid" => F.uuid(5000 + n),
        "issue" => uuid(issue_id, "iss"),
        "props" => Jason.encode!(props)
      },
      settings: [insert_deduplicate: 0]
    )
  end

  defp op(c, actor \\ nil, name, params),
    do: Ops.run(name, actor || c.owner, Map.put(params, "env_id", c.env.id), conn: c.fx.r)

  test "issues.trends: dense hourly and daily buckets per issue", c do
    a = issue(c.env, 1, "web@1.0")
    b = issue(c.env, 2, "web@1.0")
    IssueWriter.flush()
    occurrence(c.fx, c.env, a, 1, 60, %{})
    occurrence(c.fx, c.env, a, 2, 2 * 3600, %{})
    occurrence(c.fx, c.env, a, 3, 3 * 86_400, %{})

    assert {:ok,
            %{
              period: "24h",
              buckets: buckets,
              issues: [%{id: ^a, counts: ca}, %{id: ^b, counts: cb}]
            }} =
             op(c, "issues.trends", %{"ids" => [a, b, a]})

    assert length(buckets) == 24 and length(ca) == 24
    assert Enum.sum(ca) == 2 and Enum.all?(cb, &(&1 == 0))
    hour = DateTime.utc_now() |> DateTime.to_unix() |> div(3600) |> Kernel.*(3600)
    assert DateTime.to_unix(List.last(buckets)) == hour

    assert {:ok, %{buckets: days, issues: [%{counts: daily}]}} =
             op(c, "issues.trends", %{"ids" => [a], "period" => "14d"})

    assert length(days) == 14 and Enum.sum(daily) == 3

    # the viewer role reads issues; an unknown period is refused by the schema
    assert {:ok, _} = op(c, c.viewer, "issues.trends", %{"ids" => [a]})

    assert {:error, %Ket.Error{code: :invalid_input}} =
             op(c, "issues.trends", %{"ids" => [a], "period" => "1y"})
  end

  test "issues.tags: top values per column and SDK tag, with the window total", c do
    a = issue(c.env, 3, "web@1.0")
    IssueWriter.flush()
    occurrence(c.fx, c.env, a, 10, 60, %{"browser" => "Chrome"})
    occurrence(c.fx, c.env, a, 11, 120, %{"browser" => "Chrome"})
    occurrence(c.fx, c.env, a, 12, 180, %{"browser" => "Firefox", "route" => "/cart"})
    occurrence(c.fx, c.env, a, 13, 40 * 86_400, %{"browser" => "Safari"})

    assert {:ok, %{days: 30, total: 3, tags: tags}} = op(c, "issues.tags", %{"id" => a})
    by = Map.new(tags, &{&1.key, &1.values})

    assert by["browser"] == [%{value: "Chrome", count: 2}, %{value: "Firefox", count: 1}]
    assert by["route"] == [%{value: "/cart", count: 1}]
    assert by["release"] == [%{value: "web@1.0", count: 3}]
    assert by["os"] == [%{value: "Windows", count: 3}]
    # empty columns are left out; keys are sorted
    refute Map.has_key?(by, "device_model")
    assert Enum.map(tags, & &1.key) == Enum.sort(Map.keys(by))

    assert {:ok, %{total: 4}} = op(c, "issues.tags", %{"id" => a, "days" => 90})

    assert {:error, %Ket.Error{code: :not_found}} =
             op(c, "issues.tags", %{"id" => Ket.ID.derive_issue(c.env.id, Grouping.hash(["x"]))})
  end

  test "issues.list first_release lists the issues new in a release", c do
    a = issue(c.env, 4, "web@2.0")
    _ = issue(c.env, 5, "web@1.9")
    IssueWriter.flush()

    assert {:ok, %{issues: [%{id: ^a}]}} = op(c, "issues.list", %{"first_release" => "web@2.0"})
  end

  test "artifacts.list_uploads: newest first, filtered, read permission", c do
    run = fn actor, name, params ->
      Ops.run(name, actor, Map.put(params, "project_id", c.project.id))
    end

    assert {:ok, %{upload: %{id: u1}}} =
             run.(c.owner, "artifacts.create_upload", %{"type" => "proguard", "name" => "m.txt"})

    assert {:ok, %{upload: %{id: u2}}} =
             run.(c.owner, "artifacts.create_upload", %{"type" => "bundle", "release" => "web@1"})

    assert {:ok, %{uploads: [%{id: ^u2, status: "pending"}, %{id: ^u1}], next: nil}} =
             run.(c.viewer, "artifacts.list_uploads", %{})

    assert {:ok, %{uploads: [%{id: ^u1}]}} =
             run.(c.owner, "artifacts.list_uploads", %{"type" => "proguard"})

    assert {:ok, %{uploads: [%{id: ^u2}]}} =
             run.(c.owner, "artifacts.list_uploads", %{"release" => "web@1"})

    assert {:ok, %{uploads: []}} = run.(c.owner, "artifacts.list_uploads", %{"status" => "done"})

    assert {:ok, %{uploads: [_], next: next}} =
             run.(c.owner, "artifacts.list_uploads", %{"limit" => 1})

    assert {:ok, %{uploads: [%{id: ^u1}]}} =
             run.(c.owner, "artifacts.list_uploads", %{"limit" => 1, "after" => next})
  end
end
