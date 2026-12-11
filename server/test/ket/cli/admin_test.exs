defmodule Ket.CLI.AdminTest do
  use Ket.RepoCase, async: true

  import ExUnit.CaptureIO

  alias Ket.Tenancy.{Member, Membership, Org}

  @io [tty: false, color: false]

  defp cli(argv, input) do
    me = self()

    err =
      capture_io(:stderr, fn ->
        out = capture_io(input, fn -> send(me, {:code, Ket.CLI.run(argv, @io)}) end)
        send(me, {:out, out})
      end)

    assert_received {:code, code}
    assert_received {:out, out}
    {code, out, err}
  end

  test "admin create makes an org owner who can sign in; --reset sets a new password" do
    assert {0, out, _} = cli(~w(admin create Owner@Example.com), "correct horse battery\n")
    assert out =~ "Owner@Example.com created, owner of org default"

    member = Repo.get_by!(Member, email: "Owner@Example.com")
    org = Repo.get_by!(Org, slug: "default")
    assert %{role: "owner"} = Repo.get_by!(Membership, org_id: org.id, member_id: member.id)

    assert {:ok, _token, _s, %{id: id}} =
             Ket.Accounts.login("owner@example.com", "correct horse battery", %{})

    assert id == member.id
    assert [%{op: "admin.create", actor_id: "cli"}] = Repo.all(Ket.Audit.Entry)

    assert {1, _, err} = cli(~w(admin create owner@example.com), "another password!\n")
    assert err =~ "a member with this email exists"

    assert {0, out, _} = cli(~w(admin create owner@example.com --reset), "another password!\n")
    assert out =~ "updated, owner of org default"
    assert {:ok, _, _, _} = Ket.Accounts.login("owner@example.com", "another password!", %{})
  end

  @tag :tmp_dir
  test "--org creates a named org; --password-file; with several orgs --org is required", %{
    tmp_dir: dir
  } do
    pw = Path.join(dir, "pw")
    File.write!(pw, "file password 123\n")

    assert {0, out, _} =
             cli(["admin", "create", "a@ket.dev", "--org", "acme", "--password-file", pw], "")

    assert out =~ "owner of org acme"
    assert {:ok, _, _, _} = Ket.Accounts.login("a@ket.dev", "file password 123", %{})

    {:ok, _} = Ket.Tenancy.create_org(%{slug: "beta", name: "Beta"})
    assert {1, _, err} = cli(~w(admin create b@ket.dev), "long enough pass\n")
    assert err =~ "name one with --org"
  end

  test "--project creates the org's first project with dev and prod once" do
    assert {0, out, _} = cli(~w(admin create p@ket.dev --project app), "long enough pass\n")
    assert out =~ "p@ket.dev created, owner of org default, project app"

    org = Repo.get_by!(Org, slug: "default")
    project = Ket.Tenancy.get_project_by_slug(org.id, "app")
    envs = Repo.all(Ket.Tenancy.Environment)

    assert Enum.sort(Enum.map(envs, &{&1.slug, &1.kind, &1.project_id})) ==
             [{"dev", :development, project.id}, {"prod", :production, project.id}]

    # an existing project is kept as it is
    assert {0, out, _} =
             cli(~w(admin create p@ket.dev --project app --reset), "another long pass\n")

    assert out =~ "updated, owner of org default, project app"
    assert length(Repo.all(Ket.Tenancy.Environment)) == 2

    assert {1, _, err} = cli(~w(admin create q@ket.dev --project Bad_Slug), "long enough pass\n")
    assert err =~ "slug"
    refute Repo.get_by(Member, email: "q@ket.dev")
  end

  test "bad input: short password, bad email, no password, unknown flag" do
    assert {1, _, err} = cli(~w(admin create c@ket.dev), "short\n")
    assert err =~ "12..1024 characters"
    assert {1, _, err} = cli(~w(admin create not-an-email), "long enough pass\n")
    assert err =~ "expected an email address"
    assert {1, _, err} = cli(~w(admin create c@ket.dev), "")
    assert err =~ "no password given"
    assert {2, _, _} = cli(~w(admin create c@ket.dev --wat), "")
    refute Repo.exists?(Member)
  end

  test "schema status lists the app DB as up to date" do
    # the test repo already runs; a set URL makes the command report the app DB
    boot = [app_db_url: "file:/unused.db"]
    me = self()

    out =
      capture_io(fn -> send(me, {:code, Ket.CLI.run(~w(schema status), @io ++ [boot: boot])}) end)

    assert_received {:code, 0}
    assert out =~ "✔ app_db: up to date"
  end
end
