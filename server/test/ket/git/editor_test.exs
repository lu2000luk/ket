defmodule Ket.Git.EditorTest do
  # What the repo page's in-place editor needs from the git Ops (08 §13, as built Milestone F): renames and moves
  # (`from_path`), new branches (`create`), conflict details and `rebase` on git_commits.create, protected and env
  # branches through the same pipeline as a push, git.log `until`/`count`, the cached git_trees.last_commits. Builds
  # run Ket.Test.FakeBuilder; deploys touch the node-global handler registry: not async.
  use Ket.RepoCase, async: false

  alias Ket.{Actor, Ops, Tenancy}
  alias Ket.Git.Store
  alias Ket.Tenancy.{Member, Membership, ProjectGrant}

  setup do
    root = Path.join(System.tmp_dir!(), "ket-giteditor-#{System.unique_integer([:positive])}")
    Application.put_env(:ket, Ket.Storage, root: root)

    on_exit(fn ->
      Application.delete_env(:ket, Ket.Storage)
      File.rm_rf(root)
    end)

    {:ok, org} = Tenancy.create_org(%{slug: "acme", name: "Acme"})
    {:ok, prj} = Tenancy.create_project(%{org_id: org.id, slug: "app", name: "App"})

    {:ok, prod} =
      Tenancy.create_environment(%{
        project_id: prj.id,
        slug: "production",
        name: "P",
        kind: :production
      })

    member = fn org_role, project_role ->
      m = Repo.insert!(%Member{email: "m#{System.unique_integer([:positive])}@b.c", name: "Dev"})
      Repo.insert!(%Membership{org_id: org.id, member_id: m.id, role: org_role})

      if project_role,
        do: Repo.insert!(%ProjectGrant{project_id: prj.id, member_id: m.id, role: project_role})

      %Actor{kind: :member, id: m.id, org_id: org.id}
    end

    %{prj: prj, prod: prod, dev: member.("member", "developer"), admin: member.("admin", nil)}
  end

  defp commit(c, branch, files, extra \\ %{}) do
    Ops.run(
      "git_commits.create",
      c.dev,
      Map.merge(%{project_id: c.prj.id, branch: branch, message: "change", files: files}, extra)
    )
  end

  defp run(c, op, input), do: Ops.run(op, c.dev, Map.put(input, :project_id, c.prj.id))

  defp blob(c, ref, path) do
    case run(c, "git_blobs.get", %{ref: ref, path: path}) do
      {:ok, %{content: content}} -> content
      {:error, %{code: :not_found}} -> nil
    end
  end

  test "renames and moves files and directories", c do
    {:ok, %{commit: c1}} =
      commit(c, "main", [
        %{path: "a.txt", content: "a\n"},
        %{path: "d/x.txt", content: "x\n"},
        %{path: "d/y.txt", content: "y\n"}
      ])

    # rename keeps the blob; rename with new content; a directory moves whole
    assert {:ok, %{commit: c2}} =
             commit(
               c,
               "main",
               [
                 %{path: "b.txt", from_path: "a.txt"},
                 %{path: "e/z.txt", from_path: "d/y.txt", content: "z\n"},
                 %{path: "moved/d", from_path: "d"}
               ],
               %{parent: c1.sha}
             )

    assert c2.parents == [c1.sha]
    assert blob(c, "main", "b.txt") == "a\n" and blob(c, "main", "a.txt") == nil
    assert blob(c, "main", "e/z.txt") == "z\n"
    assert blob(c, "main", "moved/d/x.txt") == "x\n"
    assert blob(c, "main", "moved/d/y.txt") == "y\n" and blob(c, "main", "d/x.txt") == nil

    assert {:error, %{code: :not_found}} = commit(c, "main", [%{path: "q", from_path: "nope"}])

    assert {:error, %{code: :invalid_input}} =
             commit(c, "main", [%{path: "q", from_path: "../x"}])

    assert {:error, %{code: :invalid_input}} = commit(c, "main", [%{path: "q"}])
  end

  test "a new branch from the opened commit; create refuses an existing branch", c do
    {:ok, %{commit: c1}} = commit(c, "main", [%{path: "a.txt", content: "a\n"}])

    assert {:ok, %{branch: "refs/heads/edit/a", commit: e1}} =
             commit(c, "edit/a", [%{path: "a.txt", content: "A\n"}], %{
               from: c1.sha,
               create: true
             })

    assert e1.parents == [c1.sha]
    assert blob(c, "main", "a.txt") == "a\n" and blob(c, "edit/a", "a.txt") == "A\n"

    head = e1.sha

    assert {:error, %{code: :conflict, details: %{head: ^head}}} =
             commit(c, "edit/a", [%{path: "a.txt", content: "B\n"}], %{from: c1.sha, create: true})
  end

  test "conflicts: the branch moved; rebase when the edited files are untouched", c do
    {:ok, %{commit: c1}} =
      commit(c, "main", [%{path: "a.txt", content: "a\n"}, %{path: "b.txt", content: "b\n"}])

    # someone else changes b.txt
    {:ok, %{commit: c2}} = commit(c, "main", [%{path: "b.txt", content: "B\n"}])
    head = c2.sha

    # an edit of a.txt opened at c1: refused without rebase, with the new head
    assert {:error, %{code: :conflict, details: %{head: ^head, conflicts: []}}} =
             commit(c, "main", [%{path: "a.txt", content: "A\n"}], %{parent: c1.sha})

    # rebased onto the new head: b.txt keeps the other change
    assert {:ok, %{commit: c3}} =
             commit(c, "main", [%{path: "a.txt", content: "A\n"}], %{parent: c1.sha, rebase: true})

    assert c3.parents == [c2.sha]
    assert blob(c, "main", "a.txt") == "A\n" and blob(c, "main", "b.txt") == "B\n"

    # an edit of b.txt opened at c1 conflicts with c2's change of the same file
    assert {:error, %{code: :conflict, details: %{head: h, conflicts: ["b.txt"]}}} =
             commit(c, "main", [%{path: "b.txt", content: "mine\n"}], %{
               parent: c1.sha,
               rebase: true
             })

    assert h == c3.sha

    # a rename whose source changed conflicts (its new path is new on both sides)
    assert {:error, %{details: %{conflicts: ["b.txt"]}}} =
             commit(c, "main", [%{path: "c.txt", from_path: "b.txt"}], %{
               parent: c1.sha,
               rebase: true
             })

    # a deleted branch
    assert {:error, %{code: :conflict, details: %{head: nil}}} =
             commit(c, "gone", [%{path: "a.txt", content: "x"}], %{parent: c1.sha})
  end

  test "protected branches take fast-forward commits and refuse deletes", c do
    {:ok, %{commit: c1}} = commit(c, "release/1", [%{path: "a.txt", content: "a\n"}])

    assert {:ok, _} =
             Ops.run("git_settings.update", c.admin, %{
               project_id: c.prj.id,
               protected: ["release/*"]
             })

    assert {:ok, %{commit: %{parents: [p]}}} =
             commit(c, "release/1", [%{path: "a.txt", content: "b\n"}], %{parent: c1.sha})

    assert p == c1.sha

    assert {:error, %{code: :conflict}} =
             run(c, "git_branches.delete", %{name: "release/1"})

    assert Store.ref(Store.get_repo(c.prj.id), "refs/heads/release/1")
  end

  test "an edit on a protected env: a new branch, then a promotion that waits for approval", c do
    {:ok, _} =
      Ops.run("git_commits.create", c.admin, %{
        project_id: c.prj.id,
        branch: "env/production",
        message: "init",
        files: [%{path: "scripts/a/index.ts", content: "// a1\n"}]
      })

    assert {:ok, _} =
             Ops.run("environments.protection_update", c.admin, %{
               env_id: c.prod.id,
               require_approval: ["scripts:deploy"]
             })

    {:ok, %{commit: base}} =
      run(c, "git.log", %{ref: "env/production", limit: 1}) |> head_commit()

    # committing on the env branch itself deploys like a push: here it waits for approval
    assert {:ok, %{deploy_request_id: "dpr_" <> _}} =
             commit(c, "env/production", [%{path: "scripts/a/index.ts", content: "// a2\n"}], %{
               parent: base.sha
             })

    # or a branch off it, then the promotion (the compare view's "Create deploy request")
    assert {:ok, %{branch: "refs/heads/edit-a"}} =
             commit(c, "edit-a", [%{path: "scripts/a/index.ts", content: "// a3\n"}], %{
               from: "env/production",
               create: true
             })

    assert {:ok, %{deploy_request_id: "dpr_" <> _}} =
             Ops.run("git_branches.promote", c.dev, %{env_id: c.prod.id, from: "edit-a"})
  end

  defp head_commit({:ok, %{commits: [commit | _]}}), do: {:ok, %{commit: commit}}

  test "git.log until and count; last commits are cached per commit", c do
    {:ok, %{commit: c1}} = commit(c, "main", [%{path: "a.txt", content: "1\n"}])
    {:ok, %{commit: c2}} = commit(c, "main", [%{path: "b.txt", content: "1\n"}])
    {:ok, %{commit: c3}} = commit(c, "main", [%{path: "a.txt", content: "2\n"}])

    assert {:ok, %{commits: [%{sha: s3}, %{sha: s2}], next: nil}} =
             run(c, "git.log", %{ref: "main", until: c1.sha})

    assert {s3, s2} == {c3.sha, c2.sha}

    assert {:ok, %{total: 3, total_capped: false, commits: [_]}} =
             run(c, "git.log", %{ref: "main", count: true, limit: 1})

    assert {:ok, %{total: 2}} = run(c, "git.log", %{ref: "main", count: true, path: "a.txt"})
    assert {:ok, %{total: 1}} = run(c, "git.log", %{ref: "main", count: true, until: c2.sha})
    assert {:ok, out} = run(c, "git.log", %{ref: "main"})
    refute Map.has_key?(out, :total)

    assert {:ok, first} = run(c, "git_trees.last_commits", %{ref: c3.sha})
    assert {:ok, ^first} = run(c, "git_trees.last_commits", %{ref: c3.sha})
    assert Enum.map(first.entries, & &1.commit) == [c3.sha, c2.sha]
  end
end
