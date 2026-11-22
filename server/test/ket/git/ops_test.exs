defmodule Ket.Git.OpsTest do
  # The git_* Ops (03 §18, §21): the REST twins of fetch and push, the ref-update pipeline (Ket.Git.Apply) and GC,
  # on both app DBs. No git binary needed: objects are built in Elixir.
  use Ket.RepoCase, async: true

  import Ket.GitFixture

  alias Ket.Actor
  alias Ket.Git.Jobs.GC
  alias Ket.Git.{Object, Store}
  alias Ket.Ops
  alias Ket.Tenancy
  alias Ket.Tenancy.{Member, Membership, ProjectGrant}

  setup do
    {:ok, org} = Tenancy.create_org(%{slug: "acme", name: "Acme"})
    {:ok, prj} = Tenancy.create_project(%{org_id: org.id, slug: "app", name: "App"})

    {:ok, env} =
      Tenancy.create_environment(%{
        project_id: prj.id,
        slug: "production",
        name: "P",
        kind: :production
      })

    dev = member(org, prj, "developer")
    viewer = member(org, prj, "viewer")
    admin = member(org, prj, "project_admin")

    %{
      org: org,
      prj: prj,
      env: env,
      dev: %Actor{kind: :member, id: dev.id, org_id: org.id},
      viewer: %Actor{kind: :member, id: viewer.id, org_id: org.id},
      admin: %Actor{kind: :member, id: admin.id, org_id: org.id}
    }
  end

  defp member(org, prj, role) do
    m = Repo.insert!(%Member{email: "m#{System.unique_integer([:positive])}@b.c", name: "Dev"})
    Repo.insert!(%Membership{org_id: org.id, member_id: m.id, role: "member"})
    Repo.insert!(%ProjectGrant{project_id: prj.id, member_id: m.id, role: role})
    m
  end

  defp commit_files(c, branch, files, extra \\ %{}) do
    params =
      Map.merge(%{project_id: c.prj.id, branch: branch, message: "change", files: files}, extra)

    Ops.run("git_commits.create", c.dev, params)
  end

  test "commits, log, trees and blobs", c do
    assert {:ok, %{branch: "refs/heads/main", commit: first}} =
             commit_files(c, "main", [
               %{path: "scripts/a/index.ts", content: "export default 1\n"},
               %{path: "scripts/a/script.json", content: ~s({"name":"a"})},
               %{
                 path: "bin/x",
                 content: Base.encode64(<<0, 255>>),
                 encoding: "base64",
                 mode: "100755"
               }
             ])

    assert first.parents == []

    assert {:ok, %{commit: second}} =
             commit_files(c, "main", [
               %{path: "scripts/b/index.ts", content: "b\n"},
               %{path: "bin", delete: true}
             ])

    assert second.parents == [first.sha]

    # the parent check (409 when the branch moved)
    assert {:error, %{code: :conflict}} =
             commit_files(c, "main", [%{path: "x", content: "y"}], %{parent: first.sha})

    assert {:ok, %{commits: [%{sha: s2}, %{sha: s1}], next: nil}} =
             Ops.run("git.log", c.viewer, %{project_id: c.prj.id})

    assert {s2, s1} == {second.sha, first.sha}

    assert {:ok, %{commits: [%{sha: ^s1}]}} =
             Ops.run("git.log", c.viewer, %{project_id: c.prj.id, path: "scripts/a"})

    assert {:ok, %{commits: [%{sha: ^s2}], next: ^s1}} =
             Ops.run("git.log", c.viewer, %{project_id: c.prj.id, limit: 1})

    assert {:ok, %{commits: [%{sha: ^s1}], next: nil}} =
             Ops.run("git.log", c.viewer, %{project_id: c.prj.id, limit: 1, after: s1})

    assert {:ok, %{entries: [%{name: "scripts", type: "tree"}]}} =
             Ops.run("git_trees.get", c.viewer, %{project_id: c.prj.id})

    assert {:ok, %{entries: entries, truncated: false}} =
             Ops.run("git_trees.get", c.viewer, %{
               project_id: c.prj.id,
               path: "scripts",
               recursive: true
             })

    assert Enum.map(entries, & &1.path) == [
             "scripts/a/index.ts",
             "scripts/a/script.json",
             "scripts/b/index.ts"
           ]

    assert {:ok, %{content: "export default 1\n", encoding: "utf-8"}} =
             Ops.run("git_blobs.get", c.viewer, %{
               project_id: c.prj.id,
               path: "scripts/a/index.ts"
             })

    assert {:ok, %{content: content, encoding: "base64"}} =
             Ops.run("git_blobs.get", c.viewer, %{
               project_id: c.prj.id,
               ref: first.sha,
               path: "bin/x"
             })

    assert Base.decode64!(content) == <<0, 255>>

    assert {:error, %{code: :not_found}} =
             Ops.run("git_blobs.get", c.viewer, %{project_id: c.prj.id, path: "bin/x"})

    assert {:error, %{code: :forbidden}} =
             commit_files(%{c | dev: c.viewer}, "main", [%{path: "z", content: "z"}])
  end

  test "commit input validation", c do
    for files <- [
          [%{path: "a/../b", content: "x"}],
          [%{path: ".git/config", content: "x"}],
          [%{path: "a"}],
          [%{path: "a", content: "!!", encoding: "base64"}]
        ] do
      assert {:error, %{code: :invalid_input}} = commit_files(c, "main", files), inspect(files)
    end

    assert {:ok, _} = commit_files(c, "main", [%{path: "a", content: "file"}])

    assert {:error, %{code: :invalid_input}} =
             commit_files(c, "main", [%{path: "a/b", content: "x"}])

    # an env branch takes commits (a deploy, 03 §21.4) but is never created by one
    assert {:ok, %{deploy_request_id: nil}} =
             commit_files(c, "env/production", [%{path: "x", content: "x"}])

    assert {:error,
            %{code: :conflict, message: "env branches are created with their environment"}} =
             commit_files(c, "env/nope", [%{path: "x", content: "x"}])
  end

  test "branches, refs and the ref-update pipeline", c do
    {:ok, %{commit: %{sha: main}}} = commit_files(c, "main", [%{path: "a", content: "1"}])
    {:ok, main_sha} = Object.from_hex(main)

    assert {:ok, %{name: "refs/heads/feature/x", sha: ^main}} =
             Ops.run("git_branches.create", c.dev, %{
               project_id: c.prj.id,
               name: "feature/x",
               from: "main"
             })

    assert {:error, %{code: :conflict}} =
             Ops.run("git_branches.create", c.dev, %{project_id: c.prj.id, name: "feature/x"})

    assert {:error, %{code: :conflict}} =
             Ops.run("git_branches.create", c.dev, %{project_id: c.prj.id, name: "bad..name"})

    {:ok, %{commit: %{sha: feat}}} = commit_files(c, "feature/x", [%{path: "b", content: "2"}])

    assert {:ok, %{refs: refs, next: nil}} =
             Ops.run("git_refs.list", c.viewer, %{project_id: c.prj.id})

    # the env refs are synthesized with the repository (03 §21.4)
    assert Enum.map(refs, & &1.name) == [
             "refs/heads/env/production",
             "refs/heads/feature/x",
             "refs/heads/main",
             "refs/ket/deployed/production"
           ]

    # fast-forward main to the feature, then a non-fast-forward back needs force
    zero = String.duplicate("0", 40)

    up = fn refs, extra ->
      Ops.run("git_refs.update", c.dev, Map.merge(%{project_id: c.prj.id, refs: refs}, extra))
    end

    assert {:ok, %{refs: [%{status: "ok"}]}} =
             up.([%{name: "refs/heads/main", old: main, new: feat}], %{})

    assert {:ok, %{refs: [%{status: "ng", reason: "non-fast-forward"}]}} =
             up.([%{name: "refs/heads/main", new: main}], %{})

    assert {:ok, %{refs: [%{status: "ok"}]}} =
             up.([%{name: "refs/heads/main", new: main}], %{force: true})

    # stale old, missing object, namespaces, tags
    assert {:ok, %{refs: [%{reason: "ref changed, fetch and retry"}]}} =
             up.([%{name: "refs/heads/main", old: feat, new: feat}], %{})

    assert {:ok, %{refs: [%{reason: "missing necessary objects"}]}} =
             up.([%{name: "refs/heads/y", old: zero, new: String.duplicate("a", 40)}], %{})

    assert {:ok,
            %{
              refs: [
                %{reason: "refs/ket/* is managed by Ket"},
                %{reason: "only refs/heads/* and refs/tags/* can be updated"},
                %{status: "ok"}
              ]
            }} =
             up.(
               [
                 %{name: "refs/ket/deployed/production", new: main},
                 %{name: "refs/notes/x", new: main},
                 %{name: "refs/tags/v1", new: main}
               ],
               %{}
             )

    # atomic: one bad ref fails all, nothing moves, no audit
    assert {:error,
            %{
              code: :conflict,
              details: %{refs: [%{status: "ng", reason: "atomic push failed"}, %{status: "ng"}]}
            }} =
             up.(
               [
                 %{name: "refs/heads/ok", old: zero, new: main},
                 %{name: "refs/heads/main", old: zero, new: main}
               ],
               %{atomic: true}
             )

    refute Store.ref(Store.repo(c.prj.id), "refs/heads/ok")

    # the default branch and protected branches cannot be deleted; others can
    assert {:error, %{code: :conflict, message: "refusing to delete the default branch"}} =
             Ops.run("git_branches.delete", c.dev, %{project_id: c.prj.id, name: "main"})

    assert {:ok, _} =
             Ops.run("git_settings.update", c.admin, %{
               project_id: c.prj.id,
               protected: ["feature/*"],
               max_branches: 2
             })

    assert {:error, %{code: :forbidden}} =
             Ops.run("git_settings.update", c.dev, %{project_id: c.prj.id, max_branches: 5})

    assert {:error, %{message: "protected branch"}} =
             Ops.run("git_branches.delete", c.dev, %{project_id: c.prj.id, name: "feature/x"})

    assert {:ok, %{refs: [%{reason: "non-fast-forward"}]}} =
             up.([%{name: "refs/heads/feature/x", new: main}], %{force: true})

    assert {:ok, %{refs: [%{reason: "branch limit (2) reached"}]}} =
             up.([%{name: "refs/heads/third", old: zero, new: main}], %{})

    {:ok, _} = Ops.run("git_settings.update", c.admin, %{project_id: c.prj.id, protected: []})

    assert {:ok, %{name: "refs/heads/feature/x"}} =
             Ops.run("git_branches.delete", c.dev, %{project_id: c.prj.id, name: "feature/x"})

    assert {:ok, %{branches: 1, protected: [], max_branches: 2, clone_path: "/acme/app.git"}} =
             Ops.run("git_repos.get", c.viewer, %{project_id: c.prj.id})

    # the ref log and audit rows
    repo = Store.repo(c.prj.id)

    assert Enum.any?(
             Store.ref_log(repo, "refs/heads/main"),
             &(&1.new_sha == main_sha and &1.via == :api)
           )

    assert Repo.exists?(from(a in "audit_entries", where: a.op == "git_refs.update"))
  end

  test "env refs are hidden from actors that cannot read the env", c do
    repo = Store.repo(c.prj.id)
    {:ok, [sha]} = Store.write(c.prj.id, [commit(Object.sha(:tree, ""), [], "x\n")])
    {:ok, _} = Store.write(c.prj.id, [{:tree, ""}])
    :ok = Store.cas(repo, "refs/heads/env/production", nil, sha, "system")
    :ok = Store.cas(repo, "refs/heads/main", nil, sha, "system")

    limited = %{c.viewer | env_ids: [Ket.ID.generate("env")]}
    assert {:ok, %{refs: [_, _]}} = Ops.run("git_refs.list", c.viewer, %{project_id: c.prj.id})

    assert {:ok, %{refs: refs}} =
             Ops.run("git_refs.list", %{c.viewer | env_ids: [c.env.id]}, %{project_id: c.prj.id})

    assert length(refs) == 2

    assert [%{name: "refs/heads/main"}] =
             Ket.Git.visible_refs(limited, %{id: c.prj.id, org_id: c.org.id}, repo)

    # the REST reads resolve only refs the actor can see
    {:ok, staging} =
      Tenancy.create_environment(%{
        project_id: c.prj.id,
        slug: "staging",
        name: "S",
        kind: :staging
      })

    limited = %{c.viewer | env_ids: [staging.id]}
    tree = fn actor, ref -> Ops.run("git_trees.get", actor, %{project_id: c.prj.id, ref: ref}) end
    assert {:ok, _} = tree.(limited, "main")
    assert {:error, %{code: :not_found}} = tree.(limited, "env/production")
    assert {:error, %{code: :not_found}} = tree.(limited, "refs/heads/env/production")
    assert {:ok, _} = tree.(c.viewer, "env/production")
  end

  test "GC deletes unreachable objects older than the grace period", c do
    {:ok, %{commit: %{sha: hex}}} = commit_files(c, "main", [%{path: "a", content: "kept"}])
    {:ok, [orphan]} = Store.write(c.prj.id, [blob("orphan")])
    repo = Store.repo(c.prj.id)
    later = DateTime.add(DateTime.utc_now(), 2 * 86_400, :second)

    assert GC.collect(repo) == 0
    assert GC.collect(repo, now: later) == 1
    assert Store.existing(c.prj.id, [orphan]) == MapSet.new()
    {:ok, head} = Object.from_hex(hex)
    assert MapSet.member?(Store.existing(c.prj.id, [head]), head)

    # an old unreachable object that a push or commit stores again gets a fresh age: GC keeps it
    {:ok, [again]} = Store.write(c.prj.id, [blob("again")])
    old = DateTime.add(DateTime.utc_now(), -3 * 86_400, :second)

    Repo.update_all(from(o in Ket.Git.StoredObject, where: o.sha == ^again),
      set: [inserted_at: old]
    )

    {:ok, [^again]} = Store.write(c.prj.id, [blob("again")])
    assert GC.collect(repo) == 0
    assert MapSet.member?(Store.existing(c.prj.id, [again]), again)
    assert :ok = perform_job(GC)
  end

  defp perform_job(worker), do: worker.perform(%Oban.Job{args: %{}})
end
