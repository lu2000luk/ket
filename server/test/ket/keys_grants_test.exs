defmodule Ket.KeysGrantsTest do
  # R-19 fine-grained keys (01 §4.3-§4.5, roadmap #145): grants, creator ceiling, expiry, IP allowlist, surfaces.
  # Keys live in the node's ETS cache: not async.
  use Ket.RepoCase, async: false

  alias Ket.{Actor, Authz, Keys, Ops, Tenancy}
  alias Ket.Audit.Entry
  alias Ket.Keys.Grants
  alias Ket.Tenancy.{Member, Membership, ProjectGrant}

  @sys %Actor{kind: :system, id: "system"}

  setup do
    {:ok, org} = Tenancy.create_org(%{slug: "acme", name: "Acme"})
    {:ok, p} = Tenancy.create_project(%{org_id: org.id, slug: "app", name: "App"})

    {:ok, prod} =
      Tenancy.create_environment(%{project_id: p.id, slug: "prod", name: "P", kind: :production})

    {:ok, stg} =
      Tenancy.create_environment(%{project_id: p.id, slug: "stg", name: "S", kind: :staging})

    for key <- ["checkout-v2", "pricing"] do
      {:ok, _} =
        Ops.run("flags.create", %{@sys | org_id: org.id}, %{
          "project_id" => p.id,
          "key" => key,
          "name" => key,
          "value_type" => "boolean"
        })
    end

    %{org: org, p: p, prod: prod.id, stg: stg.id}
  end

  defp member(c, org_role, project_role \\ nil) do
    m = Repo.insert!(%Member{email: "m#{System.unique_integer([:positive])}@b.c"})
    Repo.insert!(%Membership{org_id: c.org.id, member_id: m.id, role: org_role})

    if project_role,
      do: Repo.insert!(%ProjectGrant{project_id: c.p.id, member_id: m.id, role: project_role})

    %Actor{kind: :member, id: m.id, org_id: c.org.id}
  end

  defp sat(c, grants, extra \\ %{}) do
    {:ok, token, key} =
      Keys.issue(Map.merge(%{kind: :sat, org_id: c.org.id, name: "bot", grants: grants}, extra))

    {:ok, actor} = Keys.authenticate(token, "rest", "127.0.0.1")
    {token, key, actor}
  end

  defp toggle(actor, env, key),
    do: Ops.run("flags.toggle", actor, %{"env_id" => env, "key" => key, "enabled" => true})

  describe "grants" do
    test "legacy scopes keys behave unchanged", c do
      {:ok, token, _} =
        Keys.issue(%{
          kind: :sk,
          org_id: c.org.id,
          env_id: c.stg,
          name: "k",
          scopes: ["flags:read"]
        })

      {:ok, sk} = Keys.authenticate(token, "rest", "127.0.0.1")
      assert sk.grants == :all and sk.scopes == ["flags:read"] and sk.env_ids == [c.stg]
      assert Authz.can?(sk, "flags:read", %{org_id: c.org.id, env_id: c.stg})
      refute Authz.can?(sk, "flags:write", %{org_id: c.org.id, env_id: c.stg})
      refute Authz.can?(sk, "flags:read", %{org_id: c.org.id, env_id: c.prod})

      {:ok, all, _} = Keys.issue(%{kind: :sk, org_id: c.org.id, env_id: c.stg, name: "k"})
      {:ok, all} = Keys.authenticate(all, "sdk", nil)
      assert all.scopes == :all and all.grants == :all
      assert {:ok, _} = toggle(all, c.stg, "pricing")
      assert {:error, %{code: :forbidden}} = toggle(all, c.prod, "pricing")
    end

    test "a sat with flags:write on staging only is denied on production", c do
      {_, _, bot} = sat(c, [%{perm: "flags:write", envs: [c.stg]}])
      assert bot.kind == :service_account

      assert {:ok, _} = toggle(bot, c.stg, "pricing")
      assert {:error, %{code: :forbidden}} = toggle(bot, c.prod, "pricing")
      # write covers read; nothing else
      assert {:ok, _} = Ops.run("flags.get", bot, %{"env_id" => c.stg, "key" => "pricing"})
      refute Authz.can?(bot, "scripts:read", %{org_id: c.org.id, env_id: c.stg})
      # an env grant reaches project-level resources of its project (flags.create)
      assert Authz.can?(bot, "flags:write", %{org_id: c.org.id, project_id: c.p.id})
    end

    test "match.flag narrows flags.update and filters flags.list", c do
      {_, _, bot} =
        sat(c, [%{perm: "flags:write", projects: [c.p.id], match: %{flag: "checkout-*"}}])

      assert {:ok, _} =
               Ops.run("flags.update", bot, %{
                 "env_id" => c.prod,
                 "key" => "checkout-v2",
                 "targets" => %{"on" => ["u1"]}
               })

      assert {:error, %{code: :forbidden}} =
               Ops.run("flags.update", bot, %{
                 "env_id" => c.prod,
                 "key" => "pricing",
                 "targets" => %{"on" => ["u1"]}
               })

      assert {:ok, %{flags: flags}} = Ops.run("flags.list", bot, %{"env_id" => c.prod})
      assert Enum.map(flags, & &1.key) == ["checkout-v2"]

      assert {:ok, %{flags: evals}} = Ops.run("flags.evaluate", bot, %{"env_id" => c.prod})
      assert Map.keys(evals) == ["checkout-v2"]

      # a matched grant never covers an Op without a resource_key (fail closed)
      refute Authz.can?(bot, "flags:read", %{org_id: c.org.id, env_id: c.prod})

      assert Authz.can?(bot, "flags:read", %{
               org_id: c.org.id,
               env_id: c.prod,
               key: {"flag", :any}
             })

      refute Authz.can?(bot, "flags:read", %{
               org_id: c.org.id,
               env_id: c.prod,
               key: {"script", :any}
             })
    end

    test "role grants, flags:* and specials", c do
      {_, _, bot} =
        sat(c, [%{role: "developer", envs: [c.stg]}, %{perm: "pii:read", projects: "*"}])

      assert Authz.can?(bot, "scripts:deploy", %{org_id: c.org.id, env_id: c.stg})
      refute Authz.can?(bot, "scripts:deploy", %{org_id: c.org.id, env_id: c.prod})
      refute Authz.can?(bot, "secrets:read", %{org_id: c.org.id, env_id: c.stg})
      assert Authz.can?(bot, "pii:read", %{org_id: c.org.id, env_id: c.prod})

      {_, _, star} = sat(c, [%{perm: "flags:*", envs: "*"}])
      assert Authz.can?(star, "flags:delete", %{org_id: c.org.id, env_id: c.prod})
      refute Authz.can?(star, "cohorts:read", %{org_id: c.org.id, env_id: c.prod})
    end

    test "a pat is its member's roles ∩ its grants", c do
      dev = member(c, "member", "developer")

      {:ok, token, _} =
        Keys.issue(%{
          kind: :pat,
          org_id: c.org.id,
          member_id: dev.id,
          name: "p",
          expires_at: DateTime.add(DateTime.utc_now(), 3600),
          grants: [%{perm: "flags:admin", envs: [c.stg]}]
        })

      {:ok, pat} = Keys.authenticate(token, "rest", nil)
      assert Authz.can?(pat, "flags:write", %{org_id: c.org.id, env_id: c.stg})
      # the grant names flags:admin, the developer role has no delete
      refute Authz.can?(pat, "flags:delete", %{org_id: c.org.id, env_id: c.stg})
      refute Authz.can?(pat, "flags:write", %{org_id: c.org.id, env_id: c.prod})
    end

    test "a malformed stored grant list loads as no permission", c do
      {_, key, _} = sat(c, [%{perm: "flags:read", envs: "*"}])
      ref = :telemetry_test.attach_event_handlers(self(), [[:ket, :keys, :invalid_grants]])

      Repo.update_all(from(k in Ket.Keys.Key, where: k.id == ^key.id),
        set: [grants: [%{"perm" => "flags:read"}]]
      )

      [row] = Keys.load(key.id)
      actor = elem(row, 1)
      assert actor.grants == %{}
      refute Authz.can?(actor, "flags:read", %{org_id: c.org.id, env_id: c.stg})
      assert_received {[:ket, :keys, :invalid_grants], ^ref, %{count: 1}, _}
    end

    test "audit rows carry the key and the surface", c do
      {_, key, bot} = sat(c, [%{perm: "flags:write", envs: [c.stg]}])
      assert bot.via == :rest and bot.key_id == key.id
      assert {:ok, _} = toggle(bot, c.stg, "pricing")

      e = Repo.one!(from(e in Entry, where: e.op == "flags.toggle"))
      assert e.key_id == key.id and e.via == "rest" and e.actor_kind == "service_account"
    end
  end

  describe "restrictions" do
    test "the IP allowlist: CIDRs, bare addresses, IPv6, mapped IPv4; nil fails a non-empty list",
         c do
      {token, _, _} =
        sat(c, [%{perm: "flags:read", envs: "*"}], %{
          ip_allow: ["10.0.0.0/8", "192.0.2.7", "2001:db8::/32", "127.0.0.1"]
        })

      for ip <- ["10.1.2.3", "192.0.2.7", "2001:db8::1", "::ffff:10.0.0.1", "127.0.0.1"],
          do: assert({:ok, _} = Keys.authenticate(token, "rest", ip), ip)

      for ip <- ["11.0.0.1", "192.0.2.8", "2001:db9::1", "nope", nil],
          do: assert(Keys.authenticate(token, "rest", ip) == :error, inspect(ip))

      assert {:error, cs} =
               Keys.issue(%{
                 kind: :sat,
                 org_id: c.org.id,
                 name: "x",
                 grants: [%{perm: "flags:read", envs: "*"}],
                 ip_allow: ["10.0.0.0/33"]
               })

      assert {:ip_allow, _} = hd(cs.errors)
    end

    test "surfaces: rest, mcp, git, sdk", c do
      {token, _, _} =
        sat(c, [%{perm: "mcp:connect", projects: "*"}], %{surfaces: ["rest", "mcp"]})

      assert {:ok, %{via: :mcp} = a} = Keys.authenticate(token, "mcp", nil)
      assert Authz.any_grant?(a, "mcp:connect")
      refute Authz.any_grant?(a, "flags:read")
      assert Keys.authenticate(token, "git", nil) == :error

      {:ok, sk, _} =
        Keys.issue(%{kind: :sk, org_id: c.org.id, env_id: c.stg, name: "k", surfaces: ["rest"]})

      assert Keys.authenticate_public(sk, nil) == :error
      assert {:ok, _} = Keys.authenticate(sk, "rest", nil)

      # pk ignores surfaces and the allowlist
      {:ok, pk, _} =
        Keys.issue(%{kind: :pk, org_id: c.org.id, env_id: c.stg, name: "p", surfaces: ["rest"]})

      assert {:ok, %{kind: :pk}} = Keys.authenticate_public(pk, "203.0.113.1")
    end

    test "a non-expiring sat; rotation keeps the family and expires the old token after the grace",
         c do
      admin = member(c, "owner")

      assert {:ok, %{token: t1, id: id1, expires_at: nil}} =
               Ops.run("keys.create", admin, %{
                 "org_id" => c.org.id,
                 "kind" => "sat",
                 "name" => "ci",
                 "grants" => [%{"perm" => "flags:write", "envs" => [c.stg]}]
               })

      {:ok, a1} = Keys.authenticate(t1, "rest", nil)

      assert {:ok, %{token: t2, id: id2, family_id: ^id1, rotated_from: ^id1}} =
               Ops.run("keys.rotate", admin, %{
                 "org_id" => c.org.id,
                 "key_id" => id1,
                 "grace_s" => 0
               })

      assert id2 != id1
      assert Keys.authenticate(t1, "rest", nil) == :error
      assert {:ok, a2} = Keys.authenticate(t2, "rest", nil)
      # audit identity is the family
      assert a1.id == id1 and a2.id == id1
      assert {:ok, _} = toggle(a2, c.stg, "pricing")
      # what the key created (a linked git remote) acts as the family's live key
      assert {:ok, %{key_id: ^id2}} = Keys.family_actor(c.org.id, id1)
      :ok = Keys.revoke(id2)
      assert Keys.family_actor(c.org.id, id1) == :error

      # a pat must expire, within a year
      assert {:error, %{code: :invalid_input}} =
               Ops.run("keys.create", admin, %{
                 "org_id" => c.org.id,
                 "kind" => "pat",
                 "name" => "p"
               })
    end
  end

  describe "keys.* Ops" do
    test "issuing a grant beyond the creator's permissions fails", c do
      dev = member(c, "member", "developer")
      admin = member(c, "admin")
      owner = member(c, "owner")

      create = fn actor, grants ->
        Ops.run("keys.create", actor, %{
          "org_id" => c.org.id,
          "kind" => "sat",
          "name" => "x",
          "grants" => grants
        })
      end

      # keys:write itself is org owner/admin (project_admin on an env's keys)
      assert {:error, %{code: :forbidden}} =
               create.(dev, [%{"perm" => "flags:read", "envs" => [c.stg]}])

      assert {:ok, _} = create.(admin, [%{"perm" => "flags:write", "envs" => [c.stg]}])
      # members / instance / audit grants need the org owner
      assert {:error, %{code: :forbidden}} =
               create.(admin, [%{"perm" => "members:read", "projects" => "*"}])

      assert {:ok, _} = create.(owner, [%{"perm" => "members:read", "projects" => "*"}])

      assert {:error, %{code: :invalid_input}} =
               create.(owner, [%{"perm" => "bogus:read", "envs" => "*"}])

      assert {:error, %{code: :invalid_input}} = create.(owner, [%{"perm" => "flags:read"}])

      # a key-holder can only pass on what its grants give
      {_, _, bot} =
        sat(c, [
          %{perm: "keys:write", projects: "*"},
          %{perm: "flags:read", envs: [c.stg]},
          %{perm: "scripts:write", projects: [c.p.id], match: %{script: "checkout-*"}}
        ])

      assert {:error, %{code: :forbidden, details: %{violations: [_ | _]}}} =
               create.(bot, [%{"perm" => "flags:write", "envs" => [c.stg]}])

      assert {:error, %{code: :forbidden}} =
               create.(bot, [%{"perm" => "flags:read", "envs" => [c.prod]}])

      assert {:ok, _} = create.(bot, [%{"perm" => "flags:read", "envs" => [c.stg]}])

      assert {:ok, _} =
               create.(bot, [
                 %{
                   "perm" => "scripts:read",
                   "projects" => [c.p.id],
                   "match" => %{"script" => "checkout-v*"}
                 }
               ])

      assert {:error, %{code: :forbidden}} =
               create.(bot, [
                 %{
                   "perm" => "scripts:read",
                   "projects" => [c.p.id],
                   "match" => %{"script" => "*"}
                 }
               ])

      # never an unrestricted key from a restricted one
      assert {:error, %{code: :forbidden}} =
               Ops.run("keys.create", bot, %{
                 "org_id" => c.org.id,
                 "kind" => "sk",
                 "env_id" => c.stg,
                 "name" => "x"
               })
    end

    test "list, get, update (grants only shrink), check, revoke; exceeds_creator after a demotion",
         c do
      owner = member(c, "owner")
      mem = Repo.get_by!(Membership, member_id: owner.id)

      {:ok, %{id: id, token: token}} =
        Ops.run("keys.create", owner, %{
          "org_id" => c.org.id,
          "kind" => "sat",
          "name" => "ci",
          "grants" => [%{"perm" => "flags:write", "projects" => [c.p.id]}]
        })

      assert {:ok, %{keys: [%{id: ^id, exceeds_creator: false, display_prefix: "ket_sat_" <> _}]}} =
               Ops.run("keys.list", owner, %{"org_id" => c.org.id, "kind" => "sat"})

      # a demoted creator does not shrink the key, it is flagged
      Repo.update_all(from(m in Membership, where: m.member_id == ^mem.member_id),
        set: [role: "viewer"]
      )

      assert {:ok, %{exceeds_creator: true}} =
               Ops.run("keys.get", @sys |> Map.put(:org_id, c.org.id), %{
                 "org_id" => c.org.id,
                 "key_id" => id
               })

      Repo.update_all(from(m in Membership, where: m.member_id == ^mem.member_id),
        set: [role: "owner"]
      )

      upd = &Ops.run("keys.update", owner, Map.merge(%{"org_id" => c.org.id, "key_id" => id}, &1))

      assert {:error, %{code: :forbidden}} =
               upd.(%{"grants" => [%{"perm" => "flags:admin", "projects" => [c.p.id]}]})

      assert {:error, %{code: :forbidden}} =
               upd.(%{"grants" => [%{"perm" => "flags:read", "projects" => "*"}]})

      assert {:ok,
              %{grants: [%{"perm" => "flags:read", "envs" => [_]}], ip_allow: ["10.0.0.0/8"]}} =
               upd.(%{
                 "grants" => [%{"perm" => "flags:read", "envs" => [c.stg]}],
                 "ip_allow" => ["10.0.0.0/8"]
               })

      # the cache follows the update
      assert Keys.authenticate(token, "rest", "127.0.0.1") == :error
      assert {:ok, bot} = Keys.authenticate(token, "rest", "10.0.0.1")
      refute Authz.can?(bot, "flags:write", %{org_id: c.org.id, env_id: c.stg})

      check = fn params ->
        Ops.run("keys.check", owner, Map.merge(%{"org_id" => c.org.id, "key_id" => id}, params))
      end

      assert {:ok, %{allowed: true, permission: "flags:read"}} =
               check.(%{
                 "op" => "flags.get",
                 "target_env_id" => c.stg,
                 "name" => "pricing",
                 "ip" => "10.2.3.4"
               })

      assert {:ok, %{allowed: false, reason: "the key's grants" <> _}} =
               check.(%{"op" => "flags.get", "target_env_id" => c.prod, "name" => "pricing"})

      assert {:ok, %{allowed: false, reason: "127.0.0.1 is outside" <> _}} =
               check.(%{"op" => "flags.get", "target_env_id" => c.stg, "ip" => "127.0.0.1"})

      assert {:error, %{code: :invalid_input}} = check.(%{"op" => "nope.nope"})

      assert {:ok, %{revoked_at: %DateTime{}}} =
               Ops.run("keys.revoke", owner, %{"org_id" => c.org.id, "key_id" => id})

      assert Keys.authenticate(token, "rest", "10.0.0.1") == :error

      assert {:ok, %{keys: []}} =
               Ops.run("keys.list", owner, %{"org_id" => c.org.id, "kind" => "sat"})

      assert {:error, %{code: :conflict}} =
               Ops.run("keys.revoke", owner, %{"org_id" => c.org.id, "key_id" => id})
    end

    test "env keys: a project admin manages its environment's keys; pat for the caller only", c do
      padmin = member(c, "member", "project_admin")

      assert {:ok, %{kind: "sk", env_id: env, token: "ket_sk_" <> _}} =
               Ops.run("keys.create", padmin, %{
                 "org_id" => c.org.id,
                 "env_id" => c.stg,
                 "kind" => "sk",
                 "name" => "backend",
                 "grants" => [%{"perm" => "flags:read", "envs" => [c.stg]}]
               })

      assert env == c.stg

      assert {:error, %{code: :forbidden}} =
               Ops.run("keys.list", padmin, %{"org_id" => c.org.id})

      assert {:ok, %{keys: [%{kind: "sk"}]}} =
               Ops.run("keys.list", padmin, %{"org_id" => c.org.id, "env_id" => c.stg})

      assert {:error, %{code: :invalid_input}} =
               Ops.run("keys.create", padmin, %{
                 "org_id" => c.org.id,
                 "env_id" => c.stg,
                 "kind" => "sat",
                 "name" => "x",
                 "grants" => []
               })

      owner = member(c, "owner")

      assert {:ok, %{kind: "pat", member_id: mid}} =
               Ops.run("keys.create", owner, %{
                 "org_id" => c.org.id,
                 "kind" => "pat",
                 "name" => "laptop",
                 "expires_at" =>
                   DateTime.utc_now() |> DateTime.add(86_400) |> DateTime.to_iso8601()
               })

      assert mid == owner.id
    end
  end

  describe "review fixes" do
    test "an env-scoped creator grant never mints a project-wide key; the check count is capped",
         c do
      {_, _, bot} =
        sat(c, [%{perm: "keys:write", projects: "*"}, %{perm: "flags:write", envs: [c.stg]}])

      create = fn actor, grants ->
        Ops.run("keys.create", actor, %{
          "org_id" => c.org.id,
          "kind" => "sat",
          "name" => "x",
          "grants" => grants
        })
      end

      assert {:error, %{code: :forbidden, details: %{violations: [_ | _]}}} =
               create.(bot, [%{"perm" => "flags:write", "projects" => [c.p.id]}])

      assert {:ok, _} = create.(bot, [%{"perm" => "flags:write", "envs" => [c.stg]}])

      owner = member(c, "owner")
      assert {:ok, _} = create.(owner, [%{"perm" => "flags:write", "projects" => [c.p.id]}])

      pats = for i <- 1..20, do: "p#{i}-*"
      match = Map.new(Grants.matchers(), &{&1, pats})
      heavy = for _ <- 1..11, do: %{"perm" => "flags:read", "envs" => [c.stg], "match" => match}

      assert {:error, %{code: :forbidden, details: %{violations: ["grants name 1100 " <> _]}}} =
               create.(owner, heavy)
    end

    test "keys.rotate applies the creator ceiling; a pat only by its member or the owner", c do
      owner = member(c, "owner")
      admin = member(c, "admin")
      rotate = &Ops.run("keys.rotate", &1, %{"org_id" => c.org.id, "key_id" => &2})

      {:ok, %{id: audit_key}} =
        Ops.run("keys.create", owner, %{
          "org_id" => c.org.id,
          "kind" => "sat",
          "name" => "auditor",
          "grants" => [%{"perm" => "members:read", "projects" => "*"}]
        })

      assert {:error, %{code: :forbidden}} = rotate.(admin, audit_key)
      assert {:ok, %{token: _, id: audit2}} = rotate.(owner, audit_key)

      {:ok, %{id: pat}} =
        Ops.run("keys.create", owner, %{
          "org_id" => c.org.id,
          "kind" => "pat",
          "name" => "laptop",
          "expires_at" => DateTime.utc_now() |> DateTime.add(86_400) |> DateTime.to_iso8601()
        })

      assert {:error, %{code: :forbidden}} = rotate.(admin, pat)
      assert {:ok, _} = rotate.(owner, pat)

      # a restricted key-holder rotates neither a broader key nor a key without grants
      {_, _, bot} =
        sat(c, [%{perm: "keys:write", projects: "*"}, %{perm: "flags:read", envs: [c.stg]}])

      {:ok, _, sk} = Keys.issue(%{kind: :sk, org_id: c.org.id, env_id: c.stg, name: "k"})
      assert {:error, %{code: :forbidden}} = rotate.(bot, sk.id)
      assert {:error, %{code: :forbidden}} = rotate.(bot, audit2)

      {:ok, %{id: narrow}} =
        Ops.run("keys.create", owner, %{
          "org_id" => c.org.id,
          "kind" => "sat",
          "name" => "narrow",
          "grants" => [%{"perm" => "flags:read", "envs" => [c.stg]}]
        })

      assert {:ok, _} = rotate.(bot, narrow)
    end

    test "keys.update never widens a legacy-scopes key", c do
      owner = member(c, "owner")

      {:ok, _, sk} =
        Keys.issue(%{
          kind: :sk,
          org_id: c.org.id,
          env_id: c.stg,
          name: "k",
          scopes: ["flags:read"]
        })

      upd =
        &Ops.run("keys.update", owner, %{"org_id" => c.org.id, "key_id" => sk.id, "grants" => &1})

      assert {:error, %{code: :forbidden}} = upd.([%{"perm" => "scripts:admin", "envs" => "*"}])
      assert {:ok, _} = upd.([%{"perm" => "flags:read", "envs" => [c.stg]}])
    end

    test "an sk never holds keys:*", c do
      {:ok, token, _} = Keys.issue(%{kind: :sk, org_id: c.org.id, env_id: c.stg, name: "k"})
      {:ok, sk} = Keys.authenticate(token, "rest", nil)
      refute Authz.can?(sk, "keys:write", %{org_id: c.org.id, env_id: c.stg})

      assert {:error, %{code: :forbidden}} =
               Ops.run("keys.create", sk, %{
                 "org_id" => c.org.id,
                 "env_id" => c.stg,
                 "kind" => "sk",
                 "name" => "x"
               })
    end

    test "a match.flag key reads another env's flag in flags.diff", c do
      {_, _, bot} =
        sat(c, [%{perm: "flags:read", projects: [c.p.id], match: %{flag: "checkout-*"}}])

      diff =
        &Ops.run("flags.diff", bot, %{"env_id" => c.prod, "key" => &1, "other_env_id" => c.stg})

      assert {:ok, %{to: %{env_id: stg}}} = diff.("checkout-v2")
      assert stg == c.stg
      assert {:error, %{code: :forbidden}} = diff.("pricing")
    end
  end

  describe "self-service personal tokens (#146)" do
    test "a member without keys:* manages its own pats only", c do
      dev = member(c, "member", "developer")
      other = member(c, "member", "developer")
      exp = DateTime.utc_now() |> DateTime.add(86_400) |> DateTime.to_iso8601()
      # a dashboard session: no org on the actor, `Ket.Ops` puts the target's
      session = %{dev | org_id: nil}

      create = fn actor, extra ->
        Ops.run(
          "keys.create",
          actor,
          Map.merge(
            %{"org_id" => c.org.id, "kind" => "pat", "name" => "laptop", "expires_at" => exp},
            extra
          )
        )
      end

      refute Authz.can?(dev, "keys:read", %{org_id: c.org.id})
      assert {:ok, %{id: id, member_id: mid, token: "ket_pat_" <> _}} = create.(session, %{})
      assert mid == dev.id
      {:ok, %{id: theirs}} = create.(other, %{})

      # the creator ceiling still applies, and only pats
      assert {:error, %{code: :forbidden}} =
               create.(dev, %{"grants" => [%{"perm" => "keys:write", "projects" => "*"}]})

      assert {:error, %{code: :forbidden}} =
               create.(dev, %{"kind" => "sat", "grants" => []})

      assert {:ok, _} =
               create.(dev, %{"grants" => [%{"perm" => "flags:write", "envs" => [c.stg]}]})

      list = &Ops.run("keys.list", dev, Map.merge(%{"org_id" => c.org.id}, &1))
      assert {:ok, %{keys: mine}} = list.(%{"kind" => "pat", "member_id" => dev.id})
      assert length(mine) == 2 and Enum.all?(mine, &(&1.member_id == dev.id))
      assert {:error, %{code: :forbidden}} = list.(%{"kind" => "pat", "member_id" => other.id})
      assert {:error, %{code: :forbidden}} = list.(%{"member_id" => dev.id})
      assert {:error, %{code: :forbidden}} = list.(%{})

      on = &Ops.run(&1, dev, Map.merge(%{"org_id" => c.org.id, "key_id" => &2}, &3))

      for {op, extra} <- [
            {"keys.get", %{}},
            {"keys.usage", %{}},
            {"keys.audit", %{}},
            {"keys.check", %{"op" => "flags.get"}},
            {"keys.update", %{"name" => "renamed"}}
          ] do
        assert {:ok, _} = on.(op, id, extra), op
        assert {:error, %{code: :forbidden}} = on.(op, theirs, extra), op
      end

      assert {:ok, %{id: new_id}} = on.("keys.rotate", id, %{})
      assert {:error, %{code: :forbidden}} = on.("keys.revoke", theirs, %{})
      assert {:ok, _} = on.("keys.revoke", new_id, %{})

      # a token never self-serves (review f145: narrow pat -> sibling pat, child pat outliving its parent)
      {:ok, %{id: sibling}} = create.(session, %{})
      as_pat = %{dev | key_id: id, grants: %{}}
      assert {:error, %{code: :forbidden}} = create.(as_pat, %{})

      assert {:error, %{code: :forbidden}} =
               Ops.run("keys.rotate", as_pat, %{"org_id" => c.org.id, "key_id" => sibling})

      # an actor bound to another org does not self-serve here (review f145: cross-org pat)
      assert {:error, %{code: :forbidden}} = create.(%{dev | org_id: Ecto.UUID.generate()}, %{})

      # someone outside the org gets nothing
      stranger = %Actor{kind: :member, id: Repo.insert!(%Member{email: "x@y.z"}).id, org_id: nil}

      assert {:error, %{code: :forbidden}} =
               Ops.run("keys.create", stranger, %{
                 "org_id" => c.org.id,
                 "kind" => "pat",
                 "name" => "x",
                 "expires_at" => exp
               })
    end
  end

  describe "Ket.Keys.Grants" do
    test "globs" do
      g = &Grants.glob?(String.split(&1, "*"), &2)
      assert g.("checkout-*", "checkout-v2")
      refute g.("checkout-*", "pricing")
      assert g.("*", "")
      assert g.("a*b*c", "aXbYc")
      refute g.("a*b*c", "aXcYb")
      assert g.("env/*", "env/production")
      refute g.("a*a", "a")
      assert g.("exact", "exact")
      refute g.("exact", "exactly")
      assert g.("**x", "yx")
    end

    test "validation" do
      assert {:ok, [%{"perm" => "flags:write", "envs" => "*", "match" => %{"flag" => ["a-*"]}}]} =
               Grants.validate([%{perm: "flags:write", envs: "*", match: %{flag: "a-*"}}])

      for bad <- [
            [%{perm: "flags:write"}],
            [%{perm: "flags:write", role: "viewer", envs: "*"}],
            [%{perm: "flags:write", envs: "*", projects: "*"}],
            [%{perm: "flags:write", envs: ["prj_x"]}],
            [%{perm: "flags:write", envs: "*", match: %{nope: "x"}}],
            [%{perm: "flags:write", envs: "*", match: %{flag: "a b"}}],
            [%{perm: "flags:write", envs: "*", extra: 1}],
            List.duplicate(%{perm: "flags:read", envs: "*"}, 51),
            "all"
          ],
          do: assert({:error, _} = Grants.validate(bad), inspect(bad))
    end
  end
end
