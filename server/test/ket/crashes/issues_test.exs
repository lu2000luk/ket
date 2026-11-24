defmodule Ket.Crashes.IssuesTest do
  # The issue writer (creation, short numbers, coalescing, regressions, ownership, releases) and the issue,
  # release and rule Ops on the app DB. No ClickHouse: issues.get's stats are null. The writer is a named
  # singleton: not async.
  use Ket.RepoCase, async: false

  alias Ket.{Actor, Ops, Tenancy}
  alias Ket.Crashes.{Grouping, Issue, IssueActivity, IssueWriter, Pipeline, Release}
  alias Ket.Crashes.Grouping.Rules
  alias Ket.Crashes.Jobs.IgnoreConditions
  alias Ket.Tenancy.{Member, Membership}

  setup do
    {:ok, org} = Tenancy.create_org(%{slug: "acme", name: "Acme"})
    {:ok, p} = Tenancy.create_project(%{org_id: org.id, slug: "app", name: "App"})

    {:ok, env} =
      Tenancy.create_environment(%{project_id: p.id, slug: "prod", name: "P", kind: :custom})

    owner = Repo.insert!(%Member{email: "o@b.c"})
    Repo.insert!(%Membership{org_id: org.id, member_id: owner.id, role: "owner"})
    dev = Repo.insert!(%Member{email: "dev@b.c"})
    Repo.insert!(%Membership{org_id: org.id, member_id: dev.id, role: "owner"})
    # the edge role's writer (flush_ms: :infinity in tests); drop what earlier tests left
    IssueWriter.flush()

    %{
      org: org,
      project: p,
      env: env,
      dev: dev,
      owner: %Actor{kind: :member, id: owner.id, org_id: org.id, request_id: "r1"}
    }
  end

  defp fp(n), do: Grouping.hash(["test", Integer.to_string(n)])

  defp touch(env, n, ts, opts \\ []) do
    f = fp(n)

    %{
      env_id: env.id,
      issue_id: Ket.ID.derive_issue(env.id, f),
      fingerprint: Base.encode16(f, case: :lower),
      title: "TypeError: boom #{n}",
      culprit: "f (a.js)",
      platform: "javascript",
      level: opts[:level] || "error",
      priority: opts[:priority] || 2,
      ts: ts,
      release: opts[:release] || "",
      assignee: opts[:assignee],
      event: nil
    }
  end

  defp seen(t) do
    :ok = IssueWriter.seen(t)
    t.issue_id
  end

  defp op(c, name, params), do: Ops.run(name, c.owner, Map.put(params, "env_id", c.env.id))

  test "first occurrences create issues with short numbers; later ones coalesce", c do
    t0 = ~U[2026-11-20 10:00:00.000Z]
    a = seen(touch(c.env, 1, t0, release: "web@1.0.0"))
    seen(touch(c.env, 1, DateTime.add(t0, 60), release: "web@1.0.1", level: "fatal", priority: 3))
    b = seen(touch(c.env, 2, t0))

    assert %{created: created, regressed: []} = IssueWriter.flush()
    assert Enum.sort(created) == Enum.sort([a, b])

    ia = Repo.get!(Issue, a)
    assert ia.times_seen == 2 and ia.level == "fatal" and ia.priority == 3
    assert ia.first_release == "web@1.0.0" and ia.last_release == "web@1.0.1"
    assert ia.status == "unresolved" and ia.substatus == "new"
    assert Enum.sort([ia.short_number, Repo.get!(Issue, b).short_number]) == [1, 2]

    # releases are project-level and created once
    assert ["web@1.0.0", "web@1.0.1"] ==
             Repo.all(from(r in Release, select: r.version, order_by: r.version))

    # a later flush only updates
    seen(touch(c.env, 1, DateTime.add(t0, 120)))
    assert %{created: []} = IssueWriter.flush()
    assert Repo.get!(Issue, a).times_seen == 3

    assert {:ok, %{issues: [%{id: ^a, short_id: "APP-" <> _}, %{id: ^b}]}} =
             op(c, "issues.list", %{"sort" => "times_seen"})
  end

  test "resolve now regresses after the grace; in_release only on a newer release", c do
    t0 = DateTime.utc_now()
    a = seen(touch(c.env, 1, t0, release: "web@1.4.2"))
    IssueWriter.flush()

    assert {:ok, %{status: "resolved", resolution: %{"mode" => "now"}}} =
             op(c, "issues.update", %{"id" => a, "status" => "resolved"})

    # within the 60 s grace: no regression
    seen(touch(c.env, 1, DateTime.add(t0, 30, :second)))
    assert %{regressed: []} = IssueWriter.flush()

    seen(touch(c.env, 1, DateTime.add(t0, 120, :second)))
    assert %{regressed: [^a]} = IssueWriter.flush()
    i = Repo.get!(Issue, a)
    assert i.status == "unresolved" and i.substatus == "regressed" and i.regressed_at

    assert {:ok, _} =
             op(c, "issues.update", %{
               "id" => a,
               "resolution" => %{"mode" => "in_release", "release" => "web@1.4.3"}
             })

    later = DateTime.add(t0, 600, :second)
    seen(touch(c.env, 1, later, release: "web@1.4.3"))
    seen(touch(c.env, 1, later, release: "web@1.4.0"))
    assert %{regressed: []} = IssueWriter.flush()

    seen(touch(c.env, 1, later, release: "web@1.10.0"))
    assert %{regressed: [^a]} = IssueWriter.flush()

    kinds = Repo.all(from(x in IssueActivity, where: x.issue_id == ^a, select: x.kind))
    assert Enum.count(kinds, &(&1 == "regression")) == 2
  end

  test "in_next_release binds the issue's current release", c do
    t0 = DateTime.utc_now()
    a = seen(touch(c.env, 1, t0, release: "web@2.0.0"))
    IssueWriter.flush()

    assert {:ok, %{resolution: %{"mode" => "in_next_release", "release" => "web@2.0.0"}}} =
             op(c, "issues.update", %{"id" => a, "resolution" => %{"mode" => "in_next_release"}})

    seen(touch(c.env, 1, DateTime.add(t0, 300, :second), release: "web@2.0.0"))
    assert %{regressed: []} = IssueWriter.flush()
    seen(touch(c.env, 1, DateTime.add(t0, 300, :second), release: "web@2.0.1"))
    assert %{regressed: [^a]} = IssueWriter.flush()
  end

  test "ownership rules assign new issues; validation of rules and assignees", c do
    rule = %{"match" => %{"path_glob" => "src/cart/**"}, "assignee" => c.dev.id}

    assert {:ok, %{ownership_rules: [_]}} =
             op(c, "ownership_rules.update", %{"ownership_rules" => [rule]})

    stranger = Repo.insert!(%Member{email: "x@y.z"})

    assert {:error, %{code: :invalid_input}} =
             op(c, "ownership_rules.update", %{
               "ownership_rules" => [%{rule | "assignee" => stranger.id}]
             })

    assert {:error, %{code: :invalid_input}} =
             op(c, "ownership_rules.update", %{
               "ownership_rules" => [%{"match" => %{}, "assignee" => c.dev.id}]
             })

    a = seen(touch(c.env, 1, DateTime.utc_now(), assignee: c.dev.id))
    IssueWriter.flush()
    assert Repo.get!(Issue, a).assignee_member_id == c.dev.id

    assert {:ok, %{ownership_rules: [%{"assignee" => _}]}} = op(c, "ownership_rules.get", %{})
  end

  test "update, bulk_update, comment, link, activities, list filters", c do
    t = DateTime.utc_now()
    a = seen(touch(c.env, 1, t))
    b = seen(touch(c.env, 2, t, level: "warning"))
    IssueWriter.flush()

    assert {:ok, %{assignee_id: dev_id, priority: 5, priority_override: 5}} =
             op(c, "issues.update", %{
               "id" => a,
               "assignee" => "dev@b.c",
               "priority_override" => 5
             })

    assert dev_id == c.dev.id
    assert {:ok, %{issues: [%{id: ^a}]}} = op(c, "issues.list", %{"query" => "is:assigned"})
    assert {:ok, %{issues: [%{id: ^a}]}} = op(c, "issues.list", %{"priority_min" => 4})

    assert {:ok, %{issues: [%{id: ^b}]}} =
             op(c, "issues.list", %{"query" => "level:warning boom"})

    # explicit nulls clear
    assert {:ok, %{assignee_id: nil, priority_override: nil}} =
             op(c, "issues.update", %{"id" => a, "assignee" => nil, "priority_override" => nil})

    assert {:error, %{code: :invalid_input}} =
             op(c, "issues.update", %{"id" => a, "assignee" => "nobody@x.y"})

    assert {:ok, %{updated: [^a, ^b], not_found: [missing]}} =
             op(c, "issues.bulk_update", %{
               "ids" => [a, b, Ket.ID.derive_issue(c.env.id, fp(99))],
               "status" => "ignored",
               "ignore" => %{"mode" => "until_date", "until" => "2099-01-01T00:00:00Z"}
             })

    assert is_binary(missing)
    assert {:ok, %{issues: []}} = op(c, "issues.list", %{})
    assert {:ok, %{issues: [_, _]}} = op(c, "issues.list", %{"query" => "is:ignored"})

    assert {:error, %{code: :invalid_input}} =
             op(c, "issues.update", %{"id" => a, "ignore" => %{"mode" => "until_count"}})

    assert {:ok, %{kind: "comment"}} = op(c, "issues.comment", %{"id" => a, "text" => "on it"})

    assert {:ok, %{links: [%{"provider" => "linear"}]}} =
             op(c, "issues.link", %{"id" => a, "url" => "https://linear.app/acme/issue/K-1"})

    assert {:ok, %{links: []}} =
             op(c, "issues.link", %{
               "id" => a,
               "url" => "https://linear.app/acme/issue/K-1",
               "remove" => true
             })

    assert {:ok, %{activities: acts, next: nil}} = op(c, "issues.activities", %{"id" => a})

    assert Enum.map(acts, & &1.kind) ==
             ["assign", "priority", "assign", "priority", "status", "comment", "link", "link"]

    assert {:ok, %{id: ^a, stats: nil, merged_ids: []}} = op(c, "issues.get", %{"id" => a})
  end

  test "merge routes fingerprints to the target and hides the sources", c do
    t = DateTime.utc_now()
    a = seen(touch(c.env, 1, t))
    b = seen(touch(c.env, 2, t))
    IssueWriter.flush()

    assert {:ok, %{id: ^a, times_seen: 2}} =
             op(c, "issues.merge", %{"id" => a, "source_ids" => [b]})

    assert Repo.get!(Issue, b).merged_into_id == a

    assert %{merges: %{} = merges} = Rules.get(c.env.id)
    assert merges[Base.encode16(fp(2), case: :lower)] == a
    assert {:ok, %{issues: [%{id: ^a}]}} = op(c, "issues.list", %{})
    assert {:ok, %{merged_ids: [^b]}} = op(c, "issues.get", %{"id" => a})

    assert {:error, %{code: :invalid_input}} =
             op(c, "issues.merge", %{"id" => a, "source_ids" => [b]})
  end

  test "the ignore sweep unignores past until_date and ages substatuses", c do
    old = DateTime.add(DateTime.utc_now(), -8 * 86_400, :second)
    a = seen(touch(c.env, 1, old))
    IssueWriter.flush()

    Repo.update_all(from(i in Issue, where: i.id == ^a),
      set: [
        status: "ignored",
        ignore_condition: %{"mode" => "until_date", "until" => "2020-01-01T00:00:00Z"}
      ]
    )

    assert IgnoreConditions.run(DateTime.utc_now()) == [a]
    i = Repo.get!(Issue, a)
    assert i.status == "unresolved" and i.substatus == "ongoing" and is_nil(i.ignore_condition)
  end

  test "releases.create / list / deploy / deploys and grouping rules", c do
    pr = %{"project_id" => c.project.id}

    assert {:ok, %{version: "web@1.2.0", semver: true}} =
             Ops.run("releases.create", c.owner, Map.put(pr, "version", "web@1.2.0"))

    assert {:ok, %{version: "web@1.2.0"}} =
             Ops.run("releases.create", c.owner, Map.put(pr, "version", "web@1.2.0"))

    assert {:ok, %{version: "web@1.3.0", release_id: rel}} =
             op(c, "releases.deploy", %{"version" => "web@1.3.0", "url" => "https://x.example"})

    assert {:error, %{code: :invalid_input}} =
             op(c, "releases.deploy", %{"version" => "web@1.3.0", "url" => "javascript:alert(1)"})

    assert {:ok, %{releases: [%{version: "web@1.3.0", id: ^rel, deploys: [_]}, _], next: nil}} =
             Ops.run("releases.list", c.owner, pr)

    assert {:ok, %{releases: [%{version: "web@1.2.0"}]}} =
             Ops.run("releases.list", c.owner, Map.put(pr, "query", "1.2"))

    # exact version: "1.3" is a substring of web@1.3.0 but not that version
    assert {:ok, %{releases: [%{version: "web@1.3.0"}]}} =
             Ops.run("releases.list", c.owner, Map.put(pr, "version", "web@1.3.0"))

    assert {:ok, %{releases: []}} =
             Ops.run("releases.list", c.owner, Map.put(pr, "version", "1.3"))

    assert {:ok, %{deploys: [%{version: "web@1.3.0"}]}} = op(c, "releases.deploys", %{})

    rules = [%{"match" => %{"type" => "ChunkLoadError"}, "fingerprint" => ["chunk"]}]

    assert {:ok, %{fingerprint_rules: [_], stack_rules: []}} =
             op(c, "grouping_rules.update", %{"fingerprint_rules" => rules})

    assert {:error, %{code: :invalid_input}} =
             op(c, "grouping_rules.update", %{
               "stack_rules" => [%{"match" => %{"path_glob" => "x"}, "action" => "?"}]
             })

    assert {:ok, %{fingerprint_rules: [%{"fingerprint" => ["chunk"]}]}} =
             op(c, "grouping_rules.get", %{})

    compiled = Rules.get(c.env.id).rules
    assert [%{fingerprint: ["chunk"]}] = compiled.fingerprint
  end

  test "a poison issue is retried alone, does not block its chunk and is dropped on its third flush",
       c do
    now = DateTime.utc_now()
    bad = %{touch(c.env, 900, now) | title: nil}
    seen(bad)
    good = seen(touch(c.env, 901, now))
    assert %{created: [^good]} = IssueWriter.flush()

    for n <- 902..903 do
      id = seen(touch(c.env, n, now))
      assert %{created: [^id]} = IssueWriter.flush()
    end

    assert :sys.get_state(IssueWriter).issues == %{}
    refute Repo.get(Issue, bad.issue_id)
  end

  test "storm guard: a hit refreshes a known id, so the sweep keeps it", c do
    id = Ket.ID.derive_issue(c.env.id, fp(950))
    :ets.insert(:ket_crash_known, {id, System.monotonic_time(:millisecond) - 7_200_000})
    assert Pipeline.storm(c.env.id, id) == :ok
    Pipeline.sweep()
    assert [{^id, _}] = :ets.lookup(:ket_crash_known, id)
  end
end
