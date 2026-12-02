defmodule Ket.GroupsTest do
  # The group type registry, the ingest step to group columns and group_properties rows, and the
  # `groups.list_types` / `groups.get` Ops reading those rows back from ClickHouse.
  use Ket.AnalyticsCase, repo: true

  alias Ket.{Actor, Error, Groups, Ops, Tenancy}
  alias Ket.Ingest.Rows
  alias Ket.QueryFixture, as: F
  alias Ket.Tenancy.{Member, ProjectGrant}

  @host System.get_env("KET_DEPS_HOST", "127.0.0.1")
  @ts 1_793_000_000_000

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

  setup %{fx: fx} do
    {:ok, org} = Tenancy.create_org(%{slug: "acme", name: "Acme"})
    {:ok, p} = Tenancy.create_project(%{org_id: org.id, slug: "app", name: "App"})

    env = fn slug ->
      {:ok, e} =
        Tenancy.create_environment(%{project_id: p.id, slug: slug, name: slug, kind: :custom})

      e
    end

    member = Repo.insert!(%Member{email: "m@b.c"})
    Repo.insert!(%ProjectGrant{project_id: p.id, member_id: member.id, role: "viewer"})
    actor = %Actor{kind: :member, id: member.id, org_id: org.id, request_id: "req-1"}
    %{fx: fx, project: p, env: env.("prod"), other: env.("dev"), actor: actor}
  end

  defp ev(name, groups, opts \\ []) do
    {name, @ts, "anon-1", nil, nil, nil, 0, :crypto.strong_rand_bytes(16),
     Keyword.get(opts, :props, "{}"), opts[:set], nil, [], groups,
     Keyword.get(opts, :verified, true)}
  end

  defp column(row, name), do: Enum.at(row, Enum.find_index(Rows.columns(:events), &(&1 == name)))

  test "register: lowest free index, idempotent, at most 5 per project", %{project: p} do
    for {name, i} <- Enum.with_index(~w(a b c d e)),
        do: assert({:ok, ^i} = Groups.register(p.id, name))

    assert {:ok, 0} = Groups.register(p.id, "a")

    assert {:error, %Error{code: :invalid_input, details: %{reason: "group_type_limit"}}} =
             Groups.register(p.id, "f")

    assert Groups.type_indexes(p.id) == %{"a" => 0, "b" => 1, "c" => 2, "d" => 3, "e" => 4}
  end

  test "enrich: groups to group_<i> columns, a sixth type is a warning, plain events untouched",
       c do
    plain = ev("view", [])
    assert {[^plain], %{}} = Groups.enrich(c.env.id, [plain])

    {[{_, cols}], ws} =
      Groups.enrich(c.env.id, [ev("view", [{"company", "acme"}, {"team", "core"}])])

    assert ws == %{}
    assert cols == %{group_0: "acme", group_1: "core"}

    for t <- ~w(t3 t4 t5), do: Groups.register(c.project.id, t)
    {[{e, cols}], ws} = Groups.enrich(c.env.id, [ev("view", [{"company", "acme"}, {"t6", "x"}])])
    assert ws == %{group_type_limit: 1}
    assert cols == %{group_0: "acme"}

    [row] = Rows.rows(:events, c.env.id, {e, cols})
    assert {column(row, "group_0"), column(row, "group_1")} == {"acme", nil}
  end

  test "enrich: an unverified (public-key) event uses existing types only", c do
    {:ok, 0} = Groups.register(c.project.id, "company")

    {[{_, cols}], ws} =
      Groups.enrich(c.env.id, [ev("view", [{"company", "acme"}, {"junk", "x"}], verified: false)])

    assert cols == %{group_0: "acme"}
    assert ws == %{group_type_unknown: 1}
    assert Groups.type_indexes(c.project.id) == %{"company" => 0}

    # a trusted event registers it
    {[{_, cols}], %{}} = Groups.enrich(c.env.id, [ev("view", [{"junk", "x"}])])
    assert cols == %{group_1: "x"}
  end

  test "$groupidentify writes group_properties; the Ops read them per env", c do
    props = ~s({"$group_type":"company","$group_key":"acme"})
    set = ~s({"plan":"pro","seats":12,"tags":["a"],"gone":null})

    {[enriched], %{}} =
      Groups.enrich(c.env.id, [ev("$groupidentify", [], props: props, set: set)])

    assert {_, %{group_0: "acme", group_type_index: 0, group_key: "acme"}} = enriched
    assert Rows.table(enriched) == :events

    {n, data} = Rows.encode(:group_properties, c.env.id, [enriched, ev("view", [])])
    assert n == 4

    :ok =
      Ket.Analytics.insert_encoded(
        "#{c.fx.db}.group_properties",
        data,
        columns: Rows.columns(:group_properties),
        conn: c.fx.w
      )

    assert {:ok, %{group_types: [%{name: "company", index: 0}]}} =
             Ops.run("groups.list_types", c.actor, %{"env_id" => c.env.id})

    get = fn env, type, key ->
      Ops.run(
        "groups.get",
        c.actor,
        %{"env_id" => env.id, "group_type" => type, "group_key" => key},
        conn: c.fx.r
      )
    end

    assert {:ok, %{group_key: "acme", group_type_index: 0, properties: p}} =
             get.(c.env, "company", "acme")

    assert p == %{"plan" => "pro", "seats" => 12, "tags" => ["a"], "gone" => nil}
    assert {:error, %Error{code: :not_found}} = get.(c.other, "company", "acme")
    assert {:error, %Error{code: :not_found}} = get.(c.env, "team", "acme")
  end
end
