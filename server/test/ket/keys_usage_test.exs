defmodule Ket.KeysUsageTest do
  # #146: `keys.usage` (calls by Op, surface and IP), `keys.audit`, `keys.list` by member. Keys and the usage
  # counters live in the node's ETS tables: not async.
  use Ket.RepoCase, async: false

  alias Ket.{Actor, Keys, Ops, Tenancy}
  alias Ket.Keys.Cache
  alias Ket.Tenancy.{Member, Membership}

  setup do
    # counts other tests left behind must not land in this test's rows
    Cache.flush_usage()
    {:ok, org} = Tenancy.create_org(%{slug: "acme", name: "Acme"})
    {:ok, p} = Tenancy.create_project(%{org_id: org.id, slug: "app", name: "App"})

    {:ok, stg} =
      Tenancy.create_environment(%{project_id: p.id, slug: "stg", name: "S", kind: :staging})

    m = Repo.insert!(%Member{email: "o#{System.unique_integer([:positive])}@b.c"})
    Repo.insert!(%Membership{org_id: org.id, member_id: m.id, role: "owner"})
    owner = %Actor{kind: :member, id: m.id, org_id: org.id}
    %{org: org, p: p, stg: stg.id, owner: owner}
  end

  defp create(c, attrs) do
    {:ok, key} = Ops.run("keys.create", c.owner, Map.merge(%{"org_id" => c.org.id}, attrs))
    key
  end

  defp usage(c, key_id, extra \\ %{}) do
    {:ok, u} =
      Ops.run(
        "keys.usage",
        c.owner,
        Map.merge(%{"org_id" => c.org.id, "key_id" => key_id}, extra)
      )

    u
  end

  test "Op calls count by Op, surface and IP; errors too; the rotation family adds up", c do
    k =
      create(c, %{
        "kind" => "sat",
        "name" => "ci",
        "grants" => [%{"perm" => "flags:read", "envs" => [c.stg]}]
      })

    {:ok, bot} = Keys.authenticate(k.token, "rest", "203.0.113.7")

    for _ <- 1..3,
        do: {:ok, _} = Ops.run("flags.list", bot, %{"env_id" => c.stg}, ip: "203.0.113.7")

    {:ok, _} = Ops.run("flags.list", bot, %{"env_id" => c.stg}, ip: "198.51.100.1")
    # denied: counted as an error
    {:error, %{code: :forbidden}} =
      Ops.run(
        "flags.create",
        bot,
        %{"project_id" => c.p.id, "key" => "x", "name" => "x", "value_type" => "boolean"},
        ip: "203.0.113.7"
      )

    # a member without a key is not counted
    {:ok, _} = Ops.run("flags.list", c.owner, %{"env_id" => c.stg})
    assert Cache.flush_usage() == 3

    u = usage(c, k.id)
    assert u.summary.total == %{calls: 5, errors: 1}

    assert [%{op: "flags.list", calls: 4, errors: 0}, %{op: "flags.create", calls: 1, errors: 1}] =
             u.summary.ops

    assert [%{calls: 5, errors: 1, hour: %DateTime{}}] = u.summary.series

    assert [
             %{op: "flags.list", surface: "rest", ip: "203.0.113.7", calls: 3},
             %{op: "flags.create", surface: "rest", ip: "203.0.113.7", calls: 1, errors: 1},
             %{op: "flags.list", ip: "198.51.100.1", calls: 1, last_at: %DateTime{}}
           ] = u.rows

    # paged, filtered
    p1 = usage(c, k.id, %{"limit" => 2})
    assert length(p1.rows) == 2 and is_binary(p1.next)
    p2 = usage(c, k.id, %{"limit" => 2, "after" => p1.next})
    assert [%{ip: "198.51.100.1"}] = p2.rows
    assert p2.next == nil
    assert %{summary: %{total: %{calls: 1}}} = usage(c, k.id, %{"ip" => "198.51.100.1"})
    assert %{summary: %{total: %{calls: 0}}, rows: []} = usage(c, k.id, %{"surface" => "git"})

    # a second flush adds to the same hourly rows
    {:ok, _} = Ops.run("flags.list", bot, %{"env_id" => c.stg}, ip: "203.0.113.7")
    assert Cache.flush_usage() == 1
    assert %{summary: %{total: %{calls: 6}}} = usage(c, k.id)

    # the rotated key's calls count for the family; family: false shows one key
    {:ok, new} =
      Ops.run("keys.rotate", c.owner, %{"org_id" => c.org.id, "key_id" => k.id, "grace_s" => 0})

    {:ok, bot2} = Keys.authenticate(new.token, "rest", "203.0.113.7")
    {:ok, _} = Ops.run("flags.list", bot2, %{"env_id" => c.stg}, ip: "203.0.113.7")
    Cache.flush_usage()
    assert %{summary: %{total: %{calls: 7}}} = usage(c, new.id)
    assert %{summary: %{total: %{calls: 7}}} = usage(c, k.id)
    assert %{summary: %{total: %{calls: 1}}} = usage(c, new.id, %{"family" => false})
  end

  test "git and edge requests count per authentication; public keys keep no IP", c do
    sat =
      create(c, %{
        "kind" => "sat",
        "name" => "git",
        "grants" => [%{"role" => "developer", "envs" => "*"}]
      })

    {:ok, _} = Keys.authenticate(sat.token, "git", "10.0.0.1")
    {:ok, _} = Keys.authenticate(sat.token, "git", "10.0.0.1")
    pk = create(c, %{"kind" => "pk", "name" => "web", "env_id" => c.stg})
    {:ok, _} = Keys.authenticate_public(pk.token, "192.0.2.50")
    Cache.flush_usage()

    assert %{rows: [%{op: "git", surface: "git", ip: "10.0.0.1", calls: 2}]} = usage(c, sat.id)
    assert %{rows: [%{op: "sdk", surface: "sdk", ip: nil, calls: 1}]} = usage(c, pk.id)
  end

  test "the window: since is capped at 90 days; old rows are dropped on flush", c do
    k =
      create(c, %{
        "kind" => "sat",
        "name" => "old",
        "grants" => [%{"perm" => "flags:read", "envs" => "*"}]
      })

    old = DateTime.add(DateTime.utc_now(), -100 * 86_400, :second)
    hour = DateTime.add(DateTime.utc_now(), -3 * 86_400, :second)

    Repo.insert_all(Ket.Keys.Usage, [
      %{
        key_id: k.id,
        hour: old,
        op: "a",
        surface: "rest",
        ip: "",
        calls: 9,
        errors: 0,
        last_at: old
      },
      %{
        key_id: k.id,
        hour: hour,
        op: "b",
        surface: "rest",
        ip: "",
        calls: 2,
        errors: 0,
        last_at: hour
      }
    ])

    year_ago = DateTime.utc_now() |> DateTime.add(-365 * 86_400, :second) |> DateTime.to_iso8601()

    assert %{summary: %{total: %{calls: 2}}, since: since} =
             usage(c, k.id, %{"since" => year_ago})

    assert DateTime.diff(DateTime.utc_now(), since, :day) == 90
    # default window: 7 days
    assert %{summary: %{total: %{calls: 2}}} = usage(c, k.id)

    assert %{summary: %{total: %{calls: 0}}} =
             usage(c, k.id, %{"since" => DateTime.to_iso8601(DateTime.utc_now())})

    Cache.flush_usage()
    assert Repo.aggregate(Ket.Keys.Usage, :count) == 1
  end

  test "keys.audit: the key's own changes and the audited calls it made", c do
    k =
      create(c, %{
        "kind" => "sat",
        "name" => "ci",
        "grants" => [%{"perm" => "flags:write", "envs" => [c.stg]}]
      })

    {:ok, bot} = Keys.authenticate(k.token, "rest", "203.0.113.7")

    {:ok, _} =
      Ops.run(
        "flags.create",
        bot,
        %{"project_id" => c.p.id, "key" => "f1", "name" => "F", "value_type" => "boolean"},
        ip: "203.0.113.7"
      )

    {:ok, _} =
      Ops.run("keys.update", c.owner, %{"org_id" => c.org.id, "key_id" => k.id, "name" => "ci2"})

    {:ok, %{entries: entries, next: nil}} =
      Ops.run("keys.audit", c.owner, %{"org_id" => c.org.id, "key_id" => k.id})

    assert [
             %{op: "keys.update", actor_kind: "member", resource_id: id},
             %{op: "flags.create", key_id: kid, via: "rest", ip: "203.0.113.7", at: %DateTime{}},
             %{op: "keys.create", resource_id: id}
           ] = entries

    assert id == k.id and kid == k.id

    {:ok, %{entries: [_], next: next}} =
      Ops.run("keys.audit", c.owner, %{"org_id" => c.org.id, "key_id" => k.id, "limit" => 1})

    assert is_binary(next)
  end

  test "keys.list by member: a member's personal tokens", c do
    expires = DateTime.utc_now() |> DateTime.add(86_400, :second) |> DateTime.to_iso8601()
    pat = create(c, %{"kind" => "pat", "name" => "mine", "expires_at" => expires})

    create(c, %{
      "kind" => "sat",
      "name" => "bot",
      "grants" => [%{"perm" => "flags:read", "envs" => "*"}]
    })

    {:ok, %{keys: [only]}} =
      Ops.run("keys.list", c.owner, %{"org_id" => c.org.id, "member_id" => c.owner.id})

    assert only.id == pat.id and only.member_id == c.owner.id

    assert {:ok, %{keys: []}} =
             Ops.run("keys.list", c.owner, %{"org_id" => c.org.id, "member_id" => "garbage"})
  end
end
