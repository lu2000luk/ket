defmodule Ket.Git.BrowseTest do
  # The repo-browser read Ops (08 §13, #173): git_trees.last_commits, git.blame, git_commits.get, on both app DBs.
  use Ket.RepoCase, async: true

  alias Ket.Actor
  alias Ket.Ops
  alias Ket.Tenancy
  alias Ket.Tenancy.{Member, Membership, ProjectGrant}

  setup do
    {:ok, org} = Tenancy.create_org(%{slug: "acme", name: "Acme"})
    {:ok, prj} = Tenancy.create_project(%{org_id: org.id, slug: "app", name: "App"})
    m = Repo.insert!(%Member{email: "m#{System.unique_integer([:positive])}@b.c", name: "Dev"})
    Repo.insert!(%Membership{org_id: org.id, member_id: m.id, role: "member"})
    Repo.insert!(%ProjectGrant{project_id: prj.id, member_id: m.id, role: "developer"})
    actor = %Actor{kind: :member, id: m.id, org_id: org.id}

    commit = fn files ->
      {:ok, %{commit: %{sha: sha}}} =
        Ops.run("git_commits.create", actor, %{
          project_id: prj.id,
          branch: "main",
          message: "change",
          files: files
        })

      sha
    end

    c1 = commit.([%{path: "a.txt", content: "1\n2\n3\n"}, %{path: "d/x", content: "x\n"}])
    c2 = commit.([%{path: "a.txt", content: "1\nTWO\n3\n4\n"}])
    c3 = commit.([%{path: "d/y", content: "y\n"}])
    %{prj: prj, actor: actor, c1: c1, c2: c2, c3: c3, commit: commit}
  end

  defp run(c, op, input), do: Ops.run(op, c.actor, Map.put(input, :project_id, c.prj.id))

  test "last commit per directory entry", %{c1: c1, c2: c2, c3: c3} = c do
    assert {:ok, out} = run(c, "git_trees.last_commits", %{})
    assert out.entries == [%{name: "a.txt", commit: c2}, %{name: "d", commit: c3}]
    assert out.latest == c3 and out.commit == c3 and out.truncated == false
    assert out.commits |> Enum.map(& &1.sha) |> Enum.sort() == Enum.sort([c2, c3])

    assert {:ok, %{entries: [%{name: "x", commit: ^c1}, %{name: "y", commit: ^c3}], latest: ^c3}} =
             run(c, "git_trees.last_commits", %{path: "d/"})

    # at an older revision
    assert {:ok, %{entries: [%{name: "a.txt", commit: ^c2}, %{name: "d", commit: ^c1}]}} =
             run(c, "git_trees.last_commits", %{ref: c2})

    assert {:error, %{code: :not_found}} = run(c, "git_trees.last_commits", %{path: "a.txt"})
  end

  test "blame", %{c1: c1, c2: c2} = c do
    assert {:ok, out} = run(c, "git.blame", %{path: "a.txt"})
    assert out.lines == 4 and out.truncated == false

    assert out.ranges == [
             %{start: 1, count: 1, commit: c1},
             %{start: 2, count: 1, commit: c2},
             %{start: 3, count: 1, commit: c1},
             %{start: 4, count: 1, commit: c2}
           ]

    assert out.commits |> Enum.map(& &1.sha) |> Enum.sort() == Enum.sort([c1, c2])

    assert {:ok, %{ranges: [%{start: 1, count: 3, commit: ^c1}]}} =
             run(c, "git.blame", %{path: "a.txt", ref: c1})

    assert {:error, %{code: :not_found}} = run(c, "git.blame", %{path: "d"})
    assert {:error, %{code: :not_found}} = run(c, "git.blame", %{path: "nope"})
  end

  test "a commit and its diff", %{c1: c1, c2: c2, c3: c3} = c do
    assert {:ok, out} = run(c, "git_commits.get", %{sha: c2})
    assert out.base == c1 and out.commit.sha == c2
    assert {out.additions, out.deletions, out.truncated} == {2, 1, false}

    assert [
             %{
               path: "a.txt",
               status: "modified",
               binary: false,
               hunks: [
                 %{
                   old_start: 1,
                   old_lines: 3,
                   new_start: 1,
                   new_lines: 4,
                   lines: [" 1", "-2", "+TWO", " 3", "+4"]
                 }
               ]
             }
           ] = out.files

    # a root commit: everything added
    assert {:ok, %{base: nil, files: files}} = run(c, "git_commits.get", %{sha: c1})
    assert Enum.map(files, &{&1.path, &1.status}) == [{"a.txt", "added"}, {"d/x", "added"}]

    # compare against a base, and a path filter
    assert {:ok, %{files: files}} = run(c, "git_commits.get", %{sha: c3, base: c1})
    assert Enum.map(files, &{&1.path, &1.status}) == [{"a.txt", "modified"}, {"d/y", "added"}]

    assert {:ok, %{files: [%{path: "d/y"}]}} =
             run(c, "git_commits.get", %{sha: "main", base: c1, path: "d"})

    assert {:error, %{code: :not_found}} = run(c, "git_commits.get", %{sha: "nope"})
  end

  test "path filter applies before the 300-file cut; pure additions start at 0", c do
    docs = for i <- 1..400, do: %{path: "docs/f#{i}", content: "#{i}
"}
    scripts = for i <- 1..3, do: %{path: "scripts/s#{i}", content: "s
"}
    sha = c.commit.(docs ++ scripts)

    assert {:ok, %{files: files, truncated: false}} =
             run(c, "git_commits.get", %{sha: sha, path: "scripts"})

    assert Enum.map(files, & &1.path) == ["scripts/s1", "scripts/s2", "scripts/s3"]
    assert [%{old_start: 0, old_lines: 0, new_start: 1, new_lines: 1}] = hd(files).hunks

    assert {:ok, %{files: all, truncated: true}} = run(c, "git_commits.get", %{sha: sha})
    assert length(all) == 300
  end
end
