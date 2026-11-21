defmodule Ket.RegistriesTest do
  use Ket.RepoCase, async: false

  alias Ket.{Actor, Ops, Tenancy}
  alias Ket.Audit.Entry
  alias Ket.Tenancy.{Member, ProjectGrant}

  setup do
    {:ok, org} = Tenancy.create_org(%{slug: "acme", name: "Acme"})
    {:ok, p} = Tenancy.create_project(%{org_id: org.id, slug: "app", name: "App"})
    admin = Repo.insert!(%Member{email: "a@b.c"})
    viewer = Repo.insert!(%Member{email: "v@b.c"})
    Repo.insert!(%ProjectGrant{project_id: p.id, member_id: admin.id, role: "project_admin"})
    Repo.insert!(%ProjectGrant{project_id: p.id, member_id: viewer.id, role: "viewer"})

    actor = fn m -> %Actor{kind: :member, id: m.id, org_id: org.id, request_id: "r"} end
    %{p: p, admin: actor.(admin), viewer: actor.(viewer)}
  end

  defp keys(p, kind),
    do: p.id |> Tenancy.list_registries(kind) |> Enum.map(& &1.key) |> Enum.sort()

  defp upsert(c, params, actor \\ nil),
    do:
      Ops.run(
        "registries.upsert",
        actor || c.admin,
        Map.merge(
          %{"project_id" => c.p.id, "kind" => "platform", "key" => "smart_tv", "label" => "TV"},
          params
        )
      )

  test "built-in defaults are seeded per project", c do
    assert keys(c.p, :platform) == ~w(android desktop ios other server web)
    assert keys(c.p, :device_type) == ~w(bot desktop mobile other server tablet)
    assert keys(c.p, :feedback_source) == ~w(api crash_dialog email estimated survey widget)
    assert Enum.all?(Tenancy.list_registries(c.p.id), & &1.builtin)
    web = Enum.find(Tenancy.list_registries(c.p.id, :platform), &(&1.key == "web"))
    assert {web.label, web.category} == {"Web", "client"}
  end

  test "custom entry: add, update, archive, restore", c do
    assert {:ok, e} = upsert(c, %{"category" => "client", "icon" => "tv"})
    assert {e.builtin, e.category, e.archived_at} == {false, "client", nil}
    assert {:ok, %{label: "Smart TV"}} = upsert(c, %{"label" => "Smart TV"})

    assert {:ok, %{archived_at: %DateTime{}}} =
             Ops.run("registries.archive", c.admin, %{
               "project_id" => c.p.id,
               "kind" => "platform",
               "key" => "smart_tv"
             })

    assert {:ok, %{archived_at: nil}} = upsert(c, %{})
    # a custom platform defaults to `other`
    assert {:ok, %{category: "other"}} = upsert(c, %{"key" => "kiosk"})
    # device types have no category rule
    assert {:ok, %{kind: :device_type}} = upsert(c, %{"kind" => "device_type", "key" => "watch"})
  end

  test "built-ins: label editable, never archived", c do
    assert {:ok, %{label: "Browser", builtin: true}} =
             upsert(c, %{"key" => "web", "label" => "Browser"})

    assert {:error, %Ket.Error{code: :invalid_input, status: 400}} =
             Ops.run("registries.archive", c.admin, %{
               "project_id" => c.p.id,
               "kind" => "device_type",
               "key" => "bot"
             })

    assert [%{archived_at: nil}] =
             Enum.filter(Tenancy.list_registries(c.p.id, :device_type), &(&1.key == "bot"))
  end

  test "validation rejects bad input", c do
    for params <- [
          %{"key" => "Bad Key"},
          %{"key" => "1abc"},
          %{"label" => String.duplicate("x", 41)},
          %{"icon" => String.duplicate("x", 17)},
          %{"category" => "nope"},
          %{"kind" => "nope"},
          %{"extra" => 1}
        ] do
      assert {:error, %Ket.Error{code: :invalid_input}} = upsert(c, params)
    end

    assert {:error, %Ecto.Changeset{}} =
             Tenancy.upsert_registry(c.p.id, %{kind: "nope", key: "x", label: "X"})

    assert {:error, %Ket.Error{code: :not_found}} =
             Ops.run("registries.archive", c.admin, %{
               "project_id" => c.p.id,
               "kind" => "platform",
               "key" => "missing"
             })
  end

  test "at most 64 entries per kind", c do
    for i <- 1..58, do: {:ok, _} = upsert(c, %{"kind" => "device_type", "key" => "d#{i}"})
    assert length(Tenancy.list_registries(c.p.id, :device_type)) == 64

    assert {:error, %Ket.Error{code: :invalid_input}} =
             upsert(c, %{"kind" => "device_type", "key" => "one_more"})
  end

  test "ops: list, authz and audit", c do
    assert {:ok, %{entries: list, next: nil}} =
             Ops.run("registries.list", c.admin, %{"project_id" => c.p.id})

    assert length(list) == 18

    assert {:ok, %{entries: first, next: next}} =
             Ops.run("registries.list", c.admin, %{"project_id" => c.p.id, "limit" => 10})

    assert {:ok, %{entries: rest, next: nil}} =
             Ops.run("registries.list", c.admin, %{"project_id" => c.p.id, "after" => next})

    assert first ++ rest == list

    assert {:ok, %{entries: ^list}} =
             Ops.run("registries.list", c.viewer, %{"project_id" => c.p.id})

    assert {:error, %Ket.Error{code: :forbidden}} =
             Ops.run("registries.archive", c.viewer, %{
               "project_id" => c.p.id,
               "kind" => "platform",
               "key" => "web"
             })

    assert {:error, %Ket.Error{code: :forbidden}} = upsert(c, %{}, c.viewer)
    assert Repo.all(Entry) == []

    assert {:ok, _} = upsert(c, %{})
    assert [%{op: "registries.upsert", resource_type: "registries"}] = Repo.all(Entry)
  end
end
