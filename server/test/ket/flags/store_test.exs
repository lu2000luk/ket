defmodule Ket.Flags.StoreTest do
  use Ket.RepoCase, async: true

  alias Ket.{Actor, Error, Tenancy}
  alias Ket.Flags.{EnvFlag, EnvState, Revision, Store}

  @sys %Actor{kind: :system}

  setup do
    {:ok, org} = Tenancy.create_org(%{slug: "acme", name: "Acme"})
    {:ok, p} = Tenancy.create_project(%{org_id: org.id, slug: "app", name: "App"})

    {:ok, prod} =
      Tenancy.create_environment(%{project_id: p.id, slug: "prod", name: "P", kind: :production})

    {:ok, stg} =
      Tenancy.create_environment(%{project_id: p.id, slug: "stg", name: "S", kind: :staging})

    {:ok, p2} = Tenancy.create_project(%{org_id: org.id, slug: "other", name: "Other"})

    {:ok, env2} =
      Tenancy.create_environment(%{project_id: p2.id, slug: "prod", name: "P", kind: :production})

    %{p: p, prod: prod.id, stg: stg.id, p2: p2, env2: env2.id}
  end

  defp create(c, attrs \\ %{}),
    do:
      Store.create(c.p.id, Map.merge(%{key: "f", name: "F", value_type: "boolean"}, attrs), @sys)

  defp create!(c, attrs \\ %{}) do
    {:ok, f} = create(c, attrs)
    f
  end

  defp put(c, attrs, key \\ "f"), do: Store.update(c.prod, key, attrs, @sys)

  defp invalid(result) do
    assert {:error, %Error{code: :invalid_input, details: %{errors: [e]}}} = result
    e.path
  end

  defp config_version(env_id), do: Tenancy.get_environment(env_id).config_version

  defp localities(env_id), do: Map.new(Store.list(env_id), &{&1.key, &1.locality})

  describe "create" do
    test "boolean defaults; a version-1 state and revision per env; config_version bumped", c do
      f = create!(c)
      assert f.id =~ ~r/^flg_/
      assert byte_size(f.salt) == 8

      assert f.variants == [
               %{"key" => "off", "value" => false},
               %{"key" => "on", "value" => true}
             ]

      for env <- [c.prod, c.stg] do
        assert {:ok, %EnvFlag{} = e} = Store.get(env, "f")

        assert %{
                 version: 1,
                 enabled: false,
                 off_variant: "off",
                 locality: :local,
                 bucket_by: "user"
               } =
                 e

        assert e.default_serve == %{"variant" => "off"}
        assert config_version(env) == 1
      end

      assert config_version(c.env2) == 0
      # one definition revision + one per env
      assert Repo.aggregate(Revision, :count) == 3
    end

    test "key is unique per project, not across projects", c do
      create!(c)
      assert {:error, %Error{code: :conflict}} = create(c)
      assert {:ok, _} = Store.create(c.p2.id, %{key: "f", name: "F", value_type: "boolean"}, @sys)
    end

    test "json flags do not track exposures by default (05 §9)", c do
      create!(c, %{value_type: "json", variants: [%{key: "cfg", value: %{"a" => 1}}]})
      assert {:ok, %{track_exposures: false, value_type: :json}} = Store.get(c.prod, "f")
    end
  end

  describe "definition validation" do
    test "key, name and type", c do
      assert invalid(create(c, %{key: "Bad Key"})) == "key"
      assert invalid(create(c, %{key: String.duplicate("a", 101)})) == "key"
      assert {:ok, _} = create(c, %{key: "a" <> String.duplicate("b", 99)})
      assert invalid(create(c, %{key: "g", name: ""})) == "name"
      assert invalid(create(c, %{key: "g", value_type: "branch"})) == "value_type"
      assert invalid(create(c, %{key: "g", value_type: nil})) == "value_type"
      assert invalid(create(c, %{key: "g", lifecycle: "forever"})) == "lifecycle"
      assert invalid(create(c, %{key: "g", tags: List.duplicate("t", 21)})) == "tags"
      assert invalid(create(c, %{key: "g", expires_on: "soon"})) == "expires_on"

      assert {:ok, %{expires_on: ~D[2027-01-31]}} =
               create(c, %{key: "h", expires_on: "2027-01-31"})
    end

    test "variants: count, keys, fields", c do
      many = for i <- 1..21, do: %{key: "v#{i}", value: true}
      assert invalid(create(c, %{variants: many})) == "variants"
      assert invalid(create(c, %{variants: []})) == "variants"
      dup = [%{key: "a", value: true}, %{key: "a", value: false}]
      assert invalid(create(c, %{variants: dup})) == "variants[1].key"
      assert invalid(create(c, %{variants: [%{key: "a b", value: true}]})) == "variants[0].key"
      assert invalid(create(c, %{variants: [%{key: "a"}]})) == "variants[0].value"
      assert invalid(create(c, %{variants: [%{key: "a", value: true, x: 1}]})) == "variants[0]"
      assert invalid(create(c, %{value_type: "string"})) == "variants"
    end

    test "every variant value matches the type", c do
      v = &[%{key: "a", value: &1}]
      assert invalid(create(c, %{variants: v.("yes")})) == "variants[0].value"
      assert invalid(create(c, %{value_type: "string", variants: v.(1)})) == "variants[0].value"
      assert invalid(create(c, %{value_type: "number", variants: v.("1")})) == "variants[0].value"
      assert {:ok, _} = create(c, %{key: "n", value_type: "number", variants: v.(1.5)})
      assert {:ok, _} = create(c, %{key: "s", value_type: "string", variants: v.("x")})
    end

    test "integer: whole numbers in the JS-safe range (R-14)", c do
      v = &[%{key: "a", value: &1}]
      max = 9_007_199_254_740_991
      assert {:ok, _} = create(c, %{key: "i1", value_type: "integer", variants: v.(max)})
      assert {:ok, _} = create(c, %{key: "i2", value_type: "integer", variants: v.(-max)})
      assert {:ok, f} = create(c, %{key: "i3", value_type: "integer", variants: v.(3.0)})
      assert [%{"value" => 3}] = f.variants

      assert invalid(create(c, %{value_type: "integer", variants: v.(max + 1)})) ==
               "variants[0].value"

      assert invalid(create(c, %{value_type: "integer", variants: v.(1.5)})) ==
               "variants[0].value"

      assert invalid(create(c, %{value_type: "integer", variants: v.("1")})) ==
               "variants[0].value"
    end

    test "enum: members non-empty, unique, well-formed; variants are members (R-14)", c do
      e = fn members, value ->
        create(c, %{
          value_type: "enum",
          enum_values: members,
          variants: [%{key: "a", value: value}]
        })
      end

      assert invalid(e.(nil, "s")) == "enum_values"
      assert invalid(e.([], "s")) == "enum_values"
      assert invalid(e.(["s", "s"], "s")) == "enum_values"
      assert invalid(e.(["s m"], "s m")) == "enum_values[0]"
      assert invalid(e.(for(i <- 0..50, do: "m#{i}"), "m0")) == "enum_values"
      assert invalid(e.(["s", "m"], "l")) == "variants[0].value"
      assert {:ok, %{enum_values: ["s", "m"]}} = e.(["s", "m"], "m")
      # enum_values only on enum flags
      assert invalid(create(c, %{key: "b", enum_values: ["x"]})) == "enum_values"
    end

    test "enum members in use cannot be removed", c do
      create!(c, %{
        value_type: "enum",
        enum_values: ["s", "m"],
        variants: [%{key: "a", value: "m"}]
      })

      assert invalid(Store.update_definition(c.p.id, "f", %{enum_values: ["s"]}, @sys)) ==
               "variants[0].value"

      assert {:ok, _} = Store.update_definition(c.p.id, "f", %{enum_values: ["m", "l"]}, @sys)
    end

    test "json: any value up to 32 KB; value_schema only on json flags", c do
      big = String.duplicate("x", 32_768)
      j = &create(c, %{key: &1, value_type: "json", variants: [%{key: "a", value: &2}]})
      assert {:ok, _} = j.("j1", %{"a" => [1, nil, "x"]})
      assert {:ok, _} = j.("j2", nil)
      assert invalid(j.("j3", big)) == "variants[0].value"

      assert invalid(create(c, %{key: "b", value_schema: %{"type" => "object"}})) ==
               "value_schema"
    end

    test "json values are at most 512 KB per project", c do
      val = String.duplicate("x", 30_000)
      vs = for i <- 1..8, do: %{key: "v#{i}", value: val}
      for k <- ~w(a b), do: {:ok, _} = create(c, %{key: k, value_type: "json", variants: vs})

      assert {:error, %Error{code: :invalid_input}} =
               create(c, %{key: "c", value_type: "json", variants: vs})
    end

    test "value_type cannot change", c do
      create!(c)

      assert invalid(Store.update_definition(c.p.id, "f", %{value_type: "string"}, @sys)) ==
               "value_type"
    end
  end

  describe "state validation" do
    setup c do
      create!(c, %{variants: [%{key: "off", value: false}, %{key: "on", value: true}]})
      :ok
    end

    test "rules compile KEX to KIR at save", c do
      assert {:ok, e} =
               put(c, %{
                 rules: [
                   %{"expr" => ~s(user.props.plan == "pro"), "serve" => "on"},
                   %{"id" => "r1", "rollout" => 25_000, "split" => [["on", 100_000]]}
                 ]
               })

      assert [
               %{
                 "id" => "r2",
                 "kir" => ["==", ["v", "user.props.plan"], "pro"],
                 "locality" => "local"
               },
               r1
             ] =
               e.rules

      assert %{"id" => "r1", "expr" => "true", "kir" => true} = r1
      assert e.locality == :local
    end

    test "an invalid expression fails with its position", c do
      assert {:error, %Error{code: :invalid_input, details: %{errors: [e]}}} =
               put(c, %{
                 rules: [%{"serve" => "on"}, %{"expr" => "user.props.plan ==", "serve" => "on"}]
               })

      assert %{path: "rules[1].expr", line: 1, col: col} = e
      assert is_integer(col) and col > 1
      assert {:ok, %{version: 1, rules: []}} = Store.get(c.prod, "f")
    end

    test "server-only data makes the flag server locality", c do
      assert {:ok, %{locality: :server}} =
               put(c, %{rules: [%{"expr" => ~s(geo.country == "DE"), "serve" => "on"}]})

      assert {:ok, %{locality: :local}} = put(c, %{rules: []})
      assert {:ok, %{locality: :server}} = put(c, %{allow_user_overrides: true})
    end

    test "a server-locality prerequisite makes the dependent server locality on read", c do
      create!(c, %{key: "g"})
      create!(c, %{key: "h"})
      on = fn p -> %{prerequisites: [%{"flag" => p, "variants" => ["on"]}]} end
      assert {:ok, %{locality: :local}} = put(c, on.("f"), "g")
      assert {:ok, %{locality: :local}} = put(c, on.("g"), "h")
      {:ok, _} = put(c, %{bucket_by: "usr"})
      assert {:ok, %{locality: :server}} = Store.get(c.prod, "h")
      assert %{"f" => :server, "g" => :server, "h" => :server} == localities(c.prod)
      # stored as computed from the flag's own settings
      assert Repo.aggregate(from(s in EnvState, where: s.locality == ^:server), :count) == 1
      {:ok, _} = put(c, %{bucket_by: "user"})
      assert %{"f" => :local, "g" => :local, "h" => :local} == localities(c.prod)
    end

    test "serve, rollout and split", c do
      r = &put(c, %{rules: [&1]})
      assert invalid(r.(%{"serve" => "maybe"})) == "rules[0].serve"
      assert invalid(r.(%{})) == "rules[0]"
      assert invalid(r.(%{"serve" => "on", "split" => [["on", 100_000]]})) == "rules[0]"

      assert invalid(r.(%{"rollout" => 100_001, "split" => [["on", 100_000]]})) ==
               "rules[0].rollout"

      assert invalid(r.(%{"rollout" => 5000})) == "rules[0]"
      assert invalid(r.(%{"split" => [["on", 50_000], ["off", 49_999]]})) == "rules[0].split"
      assert invalid(r.(%{"split" => [["on", 50_000], ["on", 50_000]]})) == "rules[0].split"
      assert invalid(r.(%{"split" => [["x", 100_000]]})) == "rules[0].split"
      assert invalid(r.(%{"split" => [["on", 1.5e5]]})) == "rules[0].split"
      assert invalid(r.(%{"serve" => "on", "policy" => %{}})) == "rules[0]"

      assert invalid(
               put(c, %{rules: [%{"id" => "a", "serve" => "on"}, %{"id" => "a", "serve" => "on"}]})
             ) == "rules[1].id"

      assert {:ok, _} = r.(%{"split" => [["on", 50_000], ["off", 50_000]]})
    end

    test "default_serve, off_variant, targets", c do
      assert invalid(put(c, %{default_serve: %{"variant" => "x"}})) == "default_serve.variant"
      assert invalid(put(c, %{default_serve: %{"serve" => "on"}})) == "default_serve"

      assert {:ok, %{default_serve: %{"rollout" => 10_000}}} =
               put(c, %{default_serve: %{"rollout" => 10_000, "split" => [["on", 100_000]]}})

      assert invalid(put(c, %{off_variant: "x"})) == "off_variant"
      assert invalid(put(c, %{targets: %{"x" => ["u1"]}})) == "targets"
      assert invalid(put(c, %{targets: %{"on" => [1]}})) == "targets"
      ids = for i <- 1..1001, do: "u#{i}"
      assert invalid(put(c, %{targets: %{"on" => ids}})) == "targets"
      assert {:ok, %{targets: %{"on" => ["u1"]}}} = put(c, %{targets: %{"on" => ["u1"]}})
    end

    test "bucket_by", c do
      for b <- ["user", "anonymous", "attr:group.company.id", "attr:user.props.team"],
          do: assert({:ok, %{locality: :local}} = put(c, %{bucket_by: b}))

      assert {:ok, %{locality: :server}} = put(c, %{bucket_by: "usr"})
      assert {:ok, %{locality: :server}} = put(c, %{bucket_by: "attr:geo.country"})

      for b <- ["device", "attr:", "attr:nope.x", "attr:user.props.a||true"],
          do: assert(invalid(put(c, %{bucket_by: b})) == "bucket_by")
    end

    test "prerequisites: live flags of the project, known variants, no cycles, depth ≤ 5", c do
      for k <- ~w(a b c d e g), do: create!(c, %{key: k})

      pre = fn key, on ->
        put(c, %{prerequisites: [%{"flag" => on, "variants" => ["on"]}]}, key)
      end

      assert invalid(pre.("f", "f")) == "prerequisites[0].flag"
      assert invalid(pre.("f", "nope")) == "prerequisites[0].flag"

      assert invalid(put(c, %{prerequisites: [%{"flag" => "a", "variants" => ["x"]}]})) ==
               "prerequisites[0].variants"

      assert {:ok, _} = pre.("a", "b")
      assert {:ok, _} = pre.("b", "c")
      assert invalid(pre.("c", "a")) == "prerequisites"
      # f -> a -> b -> c -> d -> e -> g is 6 deep
      for {k, on} <- [{"c", "d"}, {"d", "e"}], do: {:ok, _} = pre.(k, on)
      assert {:ok, _} = pre.("f", "a")
      assert invalid(pre.("e", "g")) == "prerequisites"
    end
  end

  describe "versions, revisions, notifications" do
    test "every change bumps the state version, writes a revision and config_version", c do
      create!(c)
      assert {:ok, %{version: 2}} = put(c, %{targets: %{"on" => ["u1"]}})
      assert {:ok, %{version: 3, enabled: true}} = Store.toggle(c.prod, "f", true, @sys)
      assert {:ok, %{version: 1}} = Store.get(c.stg, "f")
      assert config_version(c.prod) == 3
      assert config_version(c.stg) == 1

      # a definition change touches every env
      assert {:ok, _} = Store.update_definition(c.p.id, "f", %{name: "G"}, @sys)

      assert {:ok, %{version: 4, enabled: true, targets: %{"on" => ["u1"]}}} =
               Store.get(c.prod, "f")

      assert {:ok, %{version: 2}} = Store.get(c.stg, "f")

      versions =
        from(r in Revision, where: r.env_id == ^c.prod, order_by: r.version, select: r.version)
        |> Repo.all()

      assert versions == [1, 2, 3, 4]

      assert [1, 2] ==
               Repo.all(
                 from r in Revision,
                   where: is_nil(r.env_id),
                   order_by: r.version,
                   select: r.version
               )
    end

    test "toggle keeps the compiled rules", c do
      create!(c)

      {:ok, %{rules: rules}} =
        put(c, %{rules: [%{"expr" => ~s(user.appId == "x"), "serve" => "on"}]})

      assert {:ok, %{rules: ^rules}} = Store.toggle(c.prod, "f", true, @sys)
    end

    test "{:cfg_changed, :flags, config_version} is broadcast on cfg:<env_id> after the commit, never on rollback",
         c do
      create!(c)
      assert Store.topic(c.prod) == "cfg:" <> c.prod
      Phoenix.PubSub.subscribe(Ket.PubSub, Store.topic(c.prod))

      assert {:ok, nil} =
               Repo.transact_write(fn ->
                 {:ok, _} = Store.toggle(c.prod, "f", true, @sys)
                 refute_received {:cfg_changed, _, _}
                 {:ok, nil}
               end)

      assert_received {:cfg_changed, :flags, 2}

      assert {:error, :nope} =
               Repo.transact_write(fn ->
                 {:ok, _} = Store.toggle(c.prod, "f", false, @sys)
                 {:error, :nope}
               end)

      refute_received {:cfg_changed, _, _}
      assert {:ok, %{enabled: true, version: 2}} = Store.get(c.prod, "f")
    end

    test "an environment created after the flag sees the default state at version 1", c do
      create!(c)

      {:ok, dev} =
        Tenancy.create_environment(%{
          project_id: c.p.id,
          slug: "dev",
          name: "D",
          kind: :development
        })

      assert {:ok, %{version: 1, enabled: false}} = Store.get(dev.id, "f")
      assert {:ok, %{version: 2, enabled: true}} = Store.toggle(dev.id, "f", true, @sys)
      assert [%{version: 2}] = Store.list_for_payload(dev.id)
    end
  end

  describe "isolation" do
    test "a flag's state in one env is never visible from another", c do
      create!(c)
      {:ok, _} = put(c, %{targets: %{"on" => ["u1"]}})
      assert {:ok, %{targets: %{}}} = Store.get(c.stg, "f")
      assert [%{targets: %{}}] = Store.list_for_payload(c.stg)
      # other project
      assert {:error, %Error{code: :not_found}} = Store.get(c.env2, "f")
      assert Store.list_for_payload(c.env2) == []

      assert {:error, %Error{code: :not_found}} =
               Store.update(c.env2, "f", %{off_variant: "on"}, @sys)
    end
  end

  describe "archive, rename, variant removal" do
    test "archived flags stay in the payload (30 d, OD-49) and refuse changes; restore brings them back",
         c do
      create!(c)
      create!(c, %{key: "g"})
      assert {:ok, %{archived_at: %DateTime{}}} = Store.archive(c.p.id, "f", @sys)
      assert [%{key: "f", archived_at: %DateTime{}}, %{key: "g"}] = Store.list_for_payload(c.prod)
      assert Enum.map(Store.list(c.prod), & &1.key) == ["g"]
      assert Enum.map(Store.list(c.prod, archived: true), & &1.key) == ["f", "g"]
      assert {:ok, %{archived_at: %DateTime{}}} = Store.get(c.prod, "f")
      assert {:error, %Error{code: :conflict}} = Store.toggle(c.prod, "f", true, @sys)
      assert {:ok, %{archived_at: nil}} = Store.restore(c.p.id, "f", @sys)
      assert {:error, %Error{code: :conflict}} = Store.restore(c.p.id, "f", @sys)
      assert length(Store.list_for_payload(c.prod)) == 2
    end

    test "a prerequisite cannot be archived, renamed or lose a required variant", c do
      create!(c)
      create!(c, %{key: "g"})
      {:ok, _} = put(c, %{prerequisites: [%{"flag" => "g", "variants" => ["on"]}]})

      assert {:error, %Error{code: :conflict}} = Store.archive(c.p.id, "g", @sys)

      assert {:error, %Error{code: :conflict}} =
               Store.update_definition(c.p.id, "g", %{key: "h"}, @sys)

      assert {:error, %Error{code: :conflict}} =
               Store.update_definition(
                 c.p.id,
                 "g",
                 %{variants: [%{"key" => "off", "value" => false}]},
                 @sys
               )

      assert {:ok, %{key: "f2"}} = Store.update_definition(c.p.id, "f", %{key: "f2"}, @sys)
    end

    test "a variant still served in an env cannot be removed", c do
      create!(c)
      {:ok, _} = Store.update(c.stg, "f", %{targets: %{"on" => ["u1"]}}, @sys)

      assert {:error, %Error{code: :invalid_input, message: "environment stg: targets" <> _}} =
               Store.update_definition(
                 c.p.id,
                 "f",
                 %{variants: [%{"key" => "off", "value" => false}]},
                 @sys
               )
    end
  end

  test "list_for_payload: maps with the §2.1 column names", c do
    create!(c, %{value_type: "enum", enum_values: ["s", "m"], variants: [%{key: "a", value: "s"}]})

    assert [e] = Store.list_for_payload(c.prod)
    refute Map.has_key?(e, :__struct__)

    assert %{
             key: "f",
             value_type: "enum",
             enum_values: ["s", "m"],
             variants: [%{"key" => "a", "value" => "s"}],
             env_id: env_id,
             version: 1,
             enabled: false,
             off_variant: "a",
             rules: [],
             prerequisites: [],
             locality: "local",
             track_exposures: true
           } = e

    assert env_id == c.prod
    assert is_binary(e.salt) and e.id =~ ~r/^flg_/
    assert Repo.aggregate(EnvState, :count) == 2
  end
end
