defmodule Ket.Flags.CompletenessTest do
  # The flag features beyond the first pass: per-user overrides, copy between envs, revisions (list, diff,
  # restore), dry runs, large target sets, value_schema, revision ids, explain traces and the snapshot's toggle
  # patch, per-flag rows and anti-entropy recheck. Shares the node's flag snapshot: not async.
  use Ket.RepoCase, async: false

  alias Ket.{Actor, Error, Ops, Repo, Tenancy, UserKV}
  alias Ket.Audit.Entry
  alias Ket.Flags.{EnvState, Revision, Snapshot, Store, TargetSet}
  alias Ket.Scripts.HookUser
  alias Ket.Tenancy.{Member, ProjectGrant}

  @sys %Actor{kind: :system}

  setup do
    {:ok, org} = Tenancy.create_org(%{slug: "acme", name: "Acme"})
    {:ok, p} = Tenancy.create_project(%{org_id: org.id, slug: "app", name: "App"})

    {:ok, prod} =
      Tenancy.create_environment(%{project_id: p.id, slug: "prod", name: "P", kind: :production})

    {:ok, stg} =
      Tenancy.create_environment(%{project_id: p.id, slug: "stg", name: "S", kind: :staging})

    mem = Repo.insert!(%Member{email: "a#{System.unique_integer([:positive])}@b.c"})
    Repo.insert!(%ProjectGrant{project_id: p.id, member_id: mem.id, role: "project_admin"})
    admin = %Actor{kind: :member, id: mem.id, org_id: org.id, request_id: "req-1"}
    %{org: org, p: p, prod: prod.id, stg: stg.id, admin: admin}
  end

  defp create!(c, key \\ "f", attrs \\ %{}) do
    {:ok, f} =
      Store.create(c.p.id, Map.merge(%{key: key, name: key, value_type: "boolean"}, attrs), @sys)

    f
  end

  defp op(c, name, params), do: Ops.run(name, c.admin, params)

  # an Op holds the (sandbox) connection, so the user's shard owner must not need the DB meanwhile
  defp warm(env, app), do: UserKV.get(env, Ket.ID.derive_user(env, :app_user, app), "$flags.f")

  defp variant(_c, env, ctx, key \\ "f") do
    {:ok, _, %{^key => r}} = Snapshot.evaluate_all(env, ctx, keys: [key])
    r
  end

  # loads the env's snapshot, runs `fun` and waits for the snapshot version it causes
  defp reloaded(env_id, fun) do
    {:ok, _} = Snapshot.payload(env_id)
    Phoenix.PubSub.subscribe(Ket.PubSub, Snapshot.topic(env_id))
    fun.()
    assert_receive {:flags_snapshot, ^env_id, version}, 2000
    Phoenix.PubSub.unsubscribe(Ket.PubSub, Snapshot.topic(env_id))
    version
  end

  describe "per-user overrides (05 §10.4)" do
    test "set, list, clear: audited, evaluated only while the flag allows them", c do
      create!(c)
      {:ok, _} = Store.toggle(c.prod, "f", true, @sys)
      warm(c.prod, "u1")

      assert {:ok,
              %{
                variant: "on",
                source: "member:" <> _,
                user_id: "usr_" <> _ = usr,
                id: "flg_" <> _
              }} =
               op(c, "flags.set_user_override", %{
                 "env_id" => c.prod,
                 "key" => "f",
                 "app_user_id" => "u1",
                 "variant" => "on",
                 "ttl_ms" => 60_000
               })

      assert {:ok, %{value: %{"variant" => "on", "expiresAt" => exp}}} =
               UserKV.get(c.prod, usr, "$flags.f")

      assert is_integer(exp)

      assert {:ok, %{user_id: ^usr, overrides: [%{flag_key: "f", variant: "on", ignored: true}]}} =
               op(c, "flags.list_user_overrides", %{"env_id" => c.prod, "app_user_id" => "u1"})

      ctx = %{"user" => %{"appId" => "u1"}}
      assert %{variant: "off"} = variant(c, c.prod, ctx)

      reloaded(c.prod, fn ->
        {:ok, _} = Store.update(c.prod, "f", %{allow_user_overrides: true}, @sys)
      end)

      assert %{variant: "on", reason_detail: "OVERRIDE"} = variant(c, c.prod, ctx)

      assert {:ok, %{overrides: [%{ignored: false}]}} =
               op(c, "flags.list_user_overrides", %{"env_id" => c.prod, "user_id" => usr})

      assert {:ok, %{variant: nil}} =
               op(c, "flags.clear_user_override", %{
                 "env_id" => c.prod,
                 "key" => "f",
                 "app_user_id" => "u1"
               })

      assert %{variant: "off"} = variant(c, c.prod, ctx)

      audits =
        Repo.all(
          from e in Entry,
            where: e.op in ["flags.set_user_override", "flags.clear_user_override"],
            order_by: e.id
        )

      assert [%{changes: %{"variant" => [nil, "on"]}}, %{changes: %{"variant" => ["on", nil]}}] =
               audits

      assert Enum.all?(audits, &(&1.resource_type == "flags" and &1.env_id == c.prod))
    end

    test "unknown variant, archived flag, bad user and viewers are refused", c do
      create!(c)
      warm(c.prod, "u1")
      base = %{"env_id" => c.prod, "key" => "f", "app_user_id" => "u1"}

      assert {:error, %Error{code: :invalid_input}} =
               op(c, "flags.set_user_override", Map.put(base, "variant", "nope"))

      assert {:error, %Error{code: :invalid_input}} =
               op(c, "flags.set_user_override", %{
                 "env_id" => c.prod,
                 "key" => "f",
                 "variant" => "on"
               })

      viewer = Repo.insert!(%Member{email: "v@b.c"})
      Repo.insert!(%ProjectGrant{project_id: c.p.id, member_id: viewer.id, role: "viewer"})
      va = %Actor{kind: :member, id: viewer.id, org_id: c.org.id, request_id: "r"}

      assert {:error, %Error{code: :forbidden}} =
               Ops.run("flags.set_user_override", va, Map.put(base, "variant", "on"))

      assert {:ok, %{overrides: []}} =
               Ops.run("flags.list_user_overrides", va, %{
                 "env_id" => c.prod,
                 "app_user_id" => "u1"
               })

      {:ok, _} = Store.archive(c.p.id, "f", @sys)

      assert {:error, %Error{code: :conflict}} =
               op(c, "flags.set_user_override", Map.put(base, "variant", "on"))

      assert {:error, %Error{code: :invalid_input}} =
               op(c, "flags.list_override_history", %{"env_id" => c.prod, "after" => "nope"})
    end

    test "the user page view: reasons, available flags, can_write, paging; scripts see edits",
         c do
      create!(c, "a")
      create!(c, "b")
      create!(c, "c")
      {:ok, _} = Store.update(c.prod, "a", %{allow_user_overrides: true}, @sys)
      {:ok, _} = Store.toggle(c.prod, "a", true, @sys)
      {:ok, _} = Store.update(c.prod, "b", %{allow_user_overrides: true}, @sys)
      usr = Ket.ID.derive_user(c.prod, :app_user, "u1")
      warm(c.prod, "u1")
      base = %{"env_id" => c.prod, "app_user_id" => "u1", "variant" => "on"}

      for k <- ~w(a b c), do: {:ok, _} = op(c, "flags.set_user_override", Map.put(base, "key", k))

      assert {:ok,
              %{
                user_id: ^usr,
                can_write: true,
                available_flags: [
                  %{flag_key: "a", variants: ["off", "on"], enabled: true},
                  %{flag_key: "b", enabled: false}
                ],
                overrides: [
                  %{flag_key: "a", ignored: false, ignored_reason: nil, variants: ["off", "on"]},
                  %{flag_key: "b", ignored: true, ignored_reason: "flag_disabled"}
                ],
                next: next
              }} =
               op(c, "flags.list_user_overrides", %{
                 "env_id" => c.prod,
                 "app_user_id" => "u1",
                 "limit" => 2
               })

      assert {:ok,
              %{
                overrides: [
                  %{
                    flag_key: "c",
                    ignored_reason: "overrides_disabled",
                    allow_user_overrides: false
                  }
                ],
                next: nil
              }} =
               op(c, "flags.list_user_overrides", %{
                 "env_id" => c.prod,
                 "user_id" => usr,
                 "after" => next
               })

      # scripts read the same User Store entries (ctx.user.flags)
      assert %{flags: %{"a" => "on", "b" => "on", "c" => "on"}} =
               HookUser.verified(c.prod, "u1")

      # change the variant and TTL, then clear: each step is audited old -> new
      {:ok, %{variant: "off", expires_at: exp}} =
        op(
          c,
          "flags.set_user_override",
          Map.merge(base, %{"key" => "a", "variant" => "off", "ttl_ms" => 1000})
        )

      assert is_integer(exp)
      assert %{flags: %{"a" => "off"}} = HookUser.verified(c.prod, "u1")

      {:ok, _} =
        op(c, "flags.clear_user_override", Map.drop(Map.put(base, "key", "a"), ["variant"]))

      assert %{flags: flags} = HookUser.verified(c.prod, "u1")
      refute Map.has_key?(flags, "a")

      assert {:error, %Error{code: :invalid_input}} =
               op(
                 c,
                 "flags.set_user_override",
                 Map.merge(base, %{"key" => "a", "ttl_ms" => 366 * 86_400_000})
               )

      assert {:ok, %{changes: [cleared, changed, set], next: nil}} =
               op(c, "flags.list_override_history", %{
                 "env_id" => c.prod,
                 "key" => "a",
                 "app_user_id" => "u1"
               })

      assert %{op: "flags.clear_user_override", variant: ["off", nil], expires_at: [^exp, nil]} =
               cleared

      assert %{variant: ["on", "off"], expires_at: [nil, ^exp], user_id: ^usr} = changed

      assert %{variant: [nil, "on"], actor_kind: "member", flag_key: "a", id: "aud_" <> _} = set

      # every flag's history, one per page
      assert {:ok, %{changes: [_], next: n1}} =
               op(c, "flags.list_override_history", %{"env_id" => c.prod, "limit" => 1})

      assert {:ok, %{changes: [second], next: _}} =
               op(c, "flags.list_override_history", %{
                 "env_id" => c.prod,
                 "limit" => 1,
                 "after" => n1
               })

      assert second.op == "flags.set_user_override"

      assert {:ok, %{changes: []}} =
               op(c, "flags.list_override_history", %{"env_id" => c.prod, "key" => "missing"})
    end

    test "no-op writes are not audited, a typo key is not_found, a held variant cannot be removed",
         c do
      create!(c)
      warm(c.prod, "u1")
      base = %{"env_id" => c.prod, "key" => "f", "app_user_id" => "u1"}
      set = Map.put(base, "variant", "on")

      assert {:ok, %{variant: nil}} = op(c, "flags.clear_user_override", base)

      assert {:error, %Error{code: :not_found}} =
               op(c, "flags.clear_user_override", Map.put(base, "key", "nope"))

      {:ok, _} = op(c, "flags.set_user_override", set)
      {:ok, _} = op(c, "flags.set_user_override", set)

      assert [%{changes: %{"variant" => [nil, "on"]}}] =
               Repo.all(
                 from e in Entry,
                   where: e.op in ["flags.set_user_override", "flags.clear_user_override"]
               )

      usr = Ket.ID.derive_user(c.prod, :app_user, "u1")
      UserKV.sync(c.prod, usr)

      assert {:error, %Error{code: :conflict, details: %{users: [^usr]}}} =
               Store.update_definition(
                 c.p.id,
                 "f",
                 %{variants: [%{"key" => "off", "value" => false}]},
                 @sys
               )

      {:ok, _} = op(c, "flags.clear_user_override", base)
      UserKV.sync(c.prod, usr)

      assert {:ok, _} =
               Store.update_definition(
                 c.p.id,
                 "f",
                 %{variants: [%{"key" => "off", "value" => false}]},
                 @sys
               )
    end

    test "a flag's overriding users: list and clear all, audited", c do
      create!(c)
      {:ok, _} = Store.update(c.prod, "f", %{allow_user_overrides: true}, @sys)
      users = for u <- ~w(u1 u2 u3), do: {u, Ket.ID.derive_user(c.prod, :app_user, u)}

      for {app, usr} <- users do
        warm(c.prod, app)

        {:ok, _} =
          op(c, "flags.set_user_override", %{
            "env_id" => c.prod,
            "key" => "f",
            "app_user_id" => app,
            "variant" => "on"
          })

        UserKV.sync(c.prod, usr)
      end

      ids = users |> Enum.map(&elem(&1, 1)) |> Enum.sort()

      assert {:ok, %{allow_user_overrides: true, overrides: page1, next: next}} =
               op(c, "flags.list_flag_overrides", %{
                 "env_id" => c.prod,
                 "key" => "f",
                 "limit" => 2
               })

      assert {:ok, %{overrides: page2, next: nil}} =
               op(c, "flags.list_flag_overrides", %{
                 "env_id" => c.prod,
                 "key" => "f",
                 "after" => next
               })

      assert Enum.map(page1 ++ page2, & &1.user_id) == ids
      assert Enum.all?(page1 ++ page2, &match?(%{variant: "on", source: "member:" <> _}, &1))

      assert {:error, %Error{code: :not_found}} =
               op(c, "flags.list_flag_overrides", %{"env_id" => c.prod, "key" => "nope"})

      assert {:ok, %{cleared: first, more: true}} =
               op(c, "flags.clear_flag_overrides", %{
                 "env_id" => c.prod,
                 "key" => "f",
                 "limit" => 2
               })

      assert {:ok, %{cleared: rest, more: false}} =
               op(c, "flags.clear_flag_overrides", %{"env_id" => c.prod, "key" => "f"})

      assert first ++ rest == ids

      assert {:ok, %{overrides: []}} =
               op(c, "flags.list_flag_overrides", %{"env_id" => c.prod, "key" => "f"})

      for {_, usr} <- users, do: assert({:ok, nil} = UserKV.get(c.prod, usr, "$flags.f"))

      # the bulk clear is in each cleared user's history
      [{_, last} | _] = Enum.reverse(users)

      assert {:ok, %{changes: [%{op: "flags.clear_flag_overrides", cleared: [_ | _]} | _]}} =
               op(c, "flags.list_override_history", %{"env_id" => c.prod, "user_id" => last})
    end
  end

  describe "copy, revisions, diff, restore, dry run" do
    test "copy_state copies the whole state (and its target sets) into another env", c do
      create!(c)

      {:ok, _} =
        Store.update(
          c.stg,
          "f",
          %{rules: [%{"expr" => ~s(user.appId == "a"), "serve" => "on"}]},
          @sys
        )

      {:ok, _} = Store.toggle(c.stg, "f", true, @sys)

      {:ok, _} =
        op(c, "flags.upload_targets", %{
          "env_id" => c.stg,
          "key" => "f",
          "variant" => "on",
          "ids" => ["t1", "t2"]
        })

      assert {:ok,
              %{
                enabled: true,
                rules: [%{"expr" => ~s(user.appId == "a")}],
                targets: %{"on" => %{"set" => set}}
              }} =
               op(c, "flags.copy_state", %{
                 "env_id" => c.prod,
                 "from_env_id" => c.stg,
                 "key" => "f"
               })

      {:ok, stg} = Store.get(c.stg, "f")
      assert set != stg.targets["on"]["set"]

      assert Repo.aggregate(
               from(t in TargetSet, where: t.set_id == ^set and t.env_id == ^c.prod),
               :count
             ) == 2

      assert %{variant: "on", reason_detail: "TARGET"} =
               variant(c, c.prod, %{"user" => %{"appId" => "t2"}})

      assert {:ok, %{changes: changes}} =
               op(c, "flags.diff", %{"env_id" => c.prod, "key" => "f", "other_env_id" => c.stg})

      assert Map.keys(changes) == [:targets]

      # another project's env is not found
      {:ok, p2} = Tenancy.create_project(%{org_id: c.org.id, slug: "two", name: "Two"})

      {:ok, e2} =
        Tenancy.create_environment(%{project_id: p2.id, slug: "x", name: "X", kind: :staging})

      assert {:error, %Error{code: :not_found}} =
               op(c, "flags.copy_state", %{
                 "env_id" => c.prod,
                 "from_env_id" => e2.id,
                 "key" => "f"
               })
    end

    test "list_revisions, diff between versions, restore_revision as a new version", c do
      create!(c)
      {:ok, _} = Store.update(c.prod, "f", %{default_serve: %{"variant" => "on"}}, @sys)
      {:ok, _} = Store.toggle(c.prod, "f", true, @sys)

      assert {:ok, %{revisions: [%{version: 3}, %{version: 2}, %{version: 1, state: nil}]}} =
               op(c, "flags.list_revisions", %{"env_id" => c.prod, "key" => "f"})

      assert {:ok, %{revisions: [%{version: 1, env_id: nil}]}} =
               op(c, "flags.list_revisions", %{
                 "env_id" => c.prod,
                 "key" => "f",
                 "definition" => true
               })

      assert {:ok, %{from: %{version: 2}, to: %{version: 3}, changes: %{enabled: [false, true]}}} =
               op(c, "flags.diff", %{"env_id" => c.prod, "key" => "f"})

      assert {:ok, %{changes: %{enabled: [false, true], default_serve: _}}} =
               op(c, "flags.diff", %{"env_id" => c.prod, "key" => "f", "from_version" => 1})

      assert {:ok, %{version: 4, enabled: false, default_serve: %{"variant" => "off"}}} =
               op(c, "flags.restore_revision", %{"env_id" => c.prod, "key" => "f", "version" => 1})

      assert {:error, %Error{code: :not_found}} =
               op(c, "flags.restore_revision", %{
                 "env_id" => c.prod,
                 "key" => "f",
                 "version" => 99
               })

      # revision ids have no public prefix (05 §2.1); the rows load as plain UUIDs
      assert Enum.all?(Repo.all(Revision), &match?(<<_::binary-size(36)>>, &1.id))
    end

    test "dry_run evaluates samples against the proposed state and stores nothing", c do
      create!(c)
      {:ok, _} = Store.toggle(c.prod, "f", true, @sys)
      version = Tenancy.get_environment(c.prod).config_version
      before = Repo.aggregate(Revision, :count)

      assert {:ok, %{changes: %{rules: _}, changed: 1, samples: [a, b], proposed: %{version: 3}}} =
               op(c, "flags.dry_run", %{
                 "env_id" => c.prod,
                 "key" => "f",
                 "changes" => %{"rules" => [%{"expr" => ~s(user.appId == "u1"), "serve" => "on"}]},
                 "app_user_ids" => ["u1", "u2"]
               })

      assert %{
               app_user_id: "u1",
               changed: true,
               before: %{"variant" => "off"},
               after: %{"variant" => "on"}
             } = a

      assert %{changed: false} = b
      assert Tenancy.get_environment(c.prod).config_version == version
      assert Repo.aggregate(Revision, :count) == before
      assert {:ok, %{version: 2, rules: []}} = Store.get(c.prod, "f")

      assert {:ok, %{changes: %{enabled: [true, false]}}} =
               op(c, "flags.dry_run", %{
                 "env_id" => c.prod,
                 "key" => "f",
                 "revision" => 1,
                 "contexts" => [%{}]
               })

      assert {:error, %Error{code: :invalid_input}} =
               op(c, "flags.dry_run", %{
                 "env_id" => c.prod,
                 "key" => "f",
                 "revision" => 1,
                 "from_env_id" => c.stg
               })

      # the real change's validation errors
      assert {:error,
              %Error{code: :invalid_input, details: %{errors: [%{path: "rules[0].expr"}]}}} =
               op(c, "flags.dry_run", %{
                 "env_id" => c.prod,
                 "key" => "f",
                 "changes" => %{"rules" => [%{"expr" => "nope ==", "serve" => "on"}]}
               })
    end
  end

  describe "large target sets (05 §2.1)" do
    test "chunked upload, commit, add mode, payload expansion; foreign set refs refused", c do
      create!(c)
      {:ok, _} = Store.toggle(c.prod, "f", true, @sys)
      ids = Enum.map(1..2500, &"u#{&1}")

      assert {:ok, %{upload_id: up, count: 1500, committed: false}} =
               op(c, "flags.upload_targets", %{
                 "env_id" => c.prod,
                 "key" => "f",
                 "variant" => "on",
                 "ids" => Enum.take(ids, 1500),
                 "commit" => false
               })

      csv = "id\n" <> (ids |> Enum.drop(1500) |> Enum.map_join("\n", &~s("#{&1}"))) <> "\n\n"

      assert {:ok,
              %{
                upload_id: ^up,
                count: 2500,
                committed: true,
                flag: %{targets: %{"on" => %{"set" => ^up, "count" => 2500}}}
              }} =
               op(c, "flags.upload_targets", %{
                 "env_id" => c.prod,
                 "key" => "f",
                 "variant" => "on",
                 "upload_id" => up,
                 "csv" => csv,
                 "header" => true
               })

      [p] = Store.list_for_payload(c.prod)
      assert length(p.targets["on"]) == 2500

      assert %{variant: "on", reason_detail: "TARGET"} =
               variant(c, c.prod, %{"user" => %{"appId" => "u2400"}})

      # a committed upload cannot be reopened; add mode keeps what the variant had
      assert {:error, %Error{code: :not_found}} =
               op(c, "flags.upload_targets", %{
                 "env_id" => c.prod,
                 "key" => "f",
                 "variant" => "on",
                 "upload_id" => up,
                 "ids" => ["x"]
               })

      assert {:ok, %{count: 2501}} =
               op(c, "flags.upload_targets", %{
                 "env_id" => c.prod,
                 "key" => "f",
                 "variant" => "on",
                 "ids" => ["extra"],
                 "mode" => "add"
               })

      # a state may only name its own committed sets
      create!(c, "g")
      {:ok, f} = Store.get(c.prod, "f")

      assert {:error, %Error{code: :invalid_input, details: %{errors: [%{path: "targets"}]}}} =
               Store.update(c.prod, "g", %{targets: %{"on" => f.targets["on"]}}, @sys)

      assert {:error, %Error{code: :invalid_input}} =
               Store.update(
                 c.prod,
                 "g",
                 %{targets: %{"on" => %{"set" => Ecto.UUID.generate()}}},
                 @sys
               )

      assert {:error, %Error{code: :invalid_input}} =
               op(c, "flags.upload_targets", %{
                 "env_id" => c.prod,
                 "key" => "f",
                 "variant" => "nope",
                 "ids" => ["a"]
               })

      # round-tripping the stored state through flags.update keeps the set
      assert {:ok, %{targets: %{"on" => %{"set" => _}}}} =
               Store.update(c.prod, "f", %{targets: f.targets}, @sys)
    end
  end

  test "value_schema (05 §9) is enforced on json variants at save", c do
    schema = %{
      "type" => "object",
      "required" => ["limit"],
      "properties" => %{"limit" => %{"type" => "integer"}}
    }

    attrs = %{
      value_type: "json",
      value_schema: schema,
      variants: [%{key: "a", value: %{"limit" => 1}}]
    }

    assert %{value_schema: ^schema} = create!(c, "cfg", attrs)

    assert {:error, %Error{details: %{errors: [%{path: "variants[1].value/limit"}]}}} =
             Store.update_definition(
               c.p.id,
               "cfg",
               %{
                 variants: [
                   %{key: "a", value: %{"limit" => 1}},
                   %{key: "b", value: %{"limit" => "x"}}
                 ]
               },
               @sys
             )

    assert {:error, %Error{details: %{errors: [%{path: "value_schema/$ref"}]}}} =
             Store.update_definition(c.p.id, "cfg", %{value_schema: %{"$ref" => "#"}}, @sys)

    assert {:error, %Error{details: %{errors: [%{path: "variants[0].value"}]}}} =
             Store.update_definition(c.p.id, "cfg", %{value_schema: %{"type" => "array"}}, @sys)
  end

  test "flags.explain returns the step trace", c do
    create!(c)
    {:ok, _} = Store.toggle(c.prod, "f", true, @sys)

    assert {:ok,
            %{
              reason: "DEFAULT",
              steps: [
                %{step: "enabled"},
                %{step: "override"},
                %{step: "default", outcome: "match"}
              ]
            }} =
             op(c, "flags.explain", %{"env_id" => c.prod, "key" => "f", "app_user_id" => "u1"})

    assert {:ok, %{error_code: "FLAG_NOT_FOUND", steps: [%{outcome: "not_found"}]}} =
             op(c, "flags.explain", %{"env_id" => c.prod, "key" => "nope"})
  end

  # a state change the snapshot never hears of: only a rebuild picks it up
  defp silent_change(c, key) do
    {:ok, f} = Store.get_definition(c.p.id, key)

    Repo.update_all(from(s in EnvState, where: s.env_id == ^c.prod and s.flag_id == ^f.id),
      set: [default_serve: %{"variant" => "on"}]
    )
  end

  defp sdk_flag(env, key) do
    {:ok, %{payload: p}} = Snapshot.payload(env)
    Enum.find(p["flags"], &(&1["key"] == key))
  end

  describe "snapshot (05 §6.1)" do
    test "a toggle patches one flag in place; the cfg_changed after it rebuilds nothing", c do
      create!(c)
      create!(c, "g")
      {:ok, %{etag: etag, version: v0}} = Snapshot.payload(c.prod)
      silent_change(c, "g")

      v = reloaded(c.prod, fn -> {:ok, _} = Store.toggle(c.prod, "f", true, @sys) end)
      assert v == v0 + 1
      assert %{"enabled" => true, "fv" => 2} = sdk_flag(c.prod, "f")
      assert %{"default" => %{"serve" => "off"}} = sdk_flag(c.prod, "g")
      assert {:ok, %{etag: etag2, version: ^v}} = Snapshot.payload(c.prod)
      assert etag2 != etag
      assert {:ok, ^v, %{enabled: true, fv: 2}} = Snapshot.flag(c.prod, "f")

      Phoenix.PubSub.subscribe(Ket.PubSub, Snapshot.topic(c.prod))
      refute_receive {:flags_snapshot, _, _}, 100
      assert %{"default" => %{"serve" => "off"}} = sdk_flag(c.prod, "g")

      # any other change rebuilds the env
      reloaded(c.prod, fn ->
        {:ok, _} = Store.update(c.prod, "f", %{track_exposures: false}, @sys)
      end)

      assert %{"default" => %{"serve" => "on"}} = sdk_flag(c.prod, "g")
    end

    test "recheck reloads an env whose config_version moved without a broadcast", c do
      create!(c)
      {:ok, %{version: v0}} = Snapshot.payload(c.prod)
      silent_change(c, "f")
      assert c.prod not in Snapshot.recheck()

      Tenancy.bump_config_version(c.prod)
      assert c.prod in Snapshot.recheck()
      assert {:ok, %{version: v1}} = Snapshot.payload(c.prod)
      assert v1 == v0 + 1
      assert %{"default" => %{"serve" => "on"}} = sdk_flag(c.prod, "f")
    end

    test "one row per flag: a single-flag evaluation reads it and its prerequisites", c do
      create!(c, "parent")
      create!(c, "child")
      {:ok, _} = Store.toggle(c.prod, "parent", true, @sys)
      {:ok, _} = Store.update(c.prod, "parent", %{default_serve: %{"variant" => "on"}}, @sys)
      {:ok, _} = Store.toggle(c.prod, "child", true, @sys)

      {:ok, _} =
        Store.update(
          c.prod,
          "child",
          %{
            prerequisites: [%{"flag" => "parent", "variants" => ["on"]}],
            default_serve: %{"variant" => "on"}
          },
          @sys
        )

      assert %{variant: "on", reason: "DEFAULT"} = variant(c, c.prod, %{}, "child")

      assert {:ok, _, %{key: "child", prereq: [{"parent", ["on"]}]}} =
               Snapshot.flag(c.prod, "child")

      assert {:ok, _, nil} = Snapshot.flag(c.prod, "nope")

      {:ok, _, l} = Snapshot.loaded(c.prod)
      assert Map.keys(l.flags) == ["child", "parent"]

      # an archived flag keeps its row for 30 days, served with reason STATIC (OD-49)
      reloaded(c.prod, fn -> {:ok, _} = Store.archive(c.p.id, "child", @sys) end)
      assert {:ok, _, %{archived: true}} = Snapshot.flag(c.prod, "child")
      assert %{variant: "on", reason: "STATIC"} = variant(c, c.prod, %{}, "child")
    end
  end
end
