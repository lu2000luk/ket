defmodule Ket.EnvBehaviourTest do
  # Environment behaviour switches: kind defaults, explicit values through environments.create / update (audited),
  # and the gates that read them (Ops confirmation, PII secret lock).
  use Ket.RepoCase, async: false

  alias Ket.{Actor, Error, Ops, Tenancy}
  alias Ket.Audit.Entry
  alias Ket.Compliance.PII.Policy
  alias Ket.Tenancy.{EnvBehaviour, Member, Membership}

  setup do
    {:ok, org} = Tenancy.create_org(%{slug: "acme", name: "Acme"})
    {:ok, prj} = Tenancy.create_project(%{org_id: org.id, slug: "app", name: "App"})
    m = Repo.insert!(%Member{email: "o@b.c"})
    Repo.insert!(%Membership{org_id: org.id, member_id: m.id, role: "owner"})
    %{prj: prj, owner: %Actor{kind: :member, id: m.id, org_id: org.id}}
  end

  test "kinds imply the switches; stored ones win; merge validates" do
    assert %{"confirm_changes" => true, "agent_auto_mode" => false} =
             EnvBehaviour.defaults(:production)

    assert %{"confirm_changes" => false, "agent_auto_mode" => true} =
             EnvBehaviour.defaults(:custom)

    env = %{kind: :development, behaviour: %{"confirm_changes" => true, "junk" => 1}}
    assert Tenancy.env_behaviour?(env, "confirm_changes")
    refute Map.has_key?(Tenancy.env_behaviour(env), "junk")

    refute Tenancy.env_behaviour?(
             %{kind: :production, behaviour: %{"agent_auto_mode" => false}},
             "agent_auto_mode"
           )

    assert {:ok, %{"bridge_read_only" => true}} =
             EnvBehaviour.merge(%{"confirm_changes" => true}, %{
               confirm_changes: nil,
               bridge_read_only: true
             })

    assert {:error, "behaviour.nope" <> _} = EnvBehaviour.merge(%{}, %{"nope" => true})

    assert {:error, "behaviour.bridge_read_only must be" <> _} =
             EnvBehaviour.merge(%{}, %{"bridge_read_only" => 1})
  end

  test "a custom environment stores explicit switches; update changes and resets them, audited",
       c do
    switches = Map.new(EnvBehaviour.keys(), &{&1, true})

    assert {:ok, %{id: id, kind: :custom, behaviour: b}} =
             Ops.run("environments.create", c.owner, %{
               "project_id" => c.prj.id,
               "slug" => "qa",
               "name" => "QA",
               "kind" => "custom",
               "behaviour" => switches
             })

    assert b == switches
    assert Repo.get!(Tenancy.Environment, id).behaviour == switches

    assert {:ok, %{behaviour: b}} =
             Ops.run("environments.update", c.owner, %{
               "env_id" => id,
               "behaviour" => %{"agent_auto_mode" => false, "confirm_changes" => nil}
             })

    # confirm_changes falls back to the custom kind's default
    assert %{"agent_auto_mode" => false, "confirm_changes" => false, "bridge_read_only" => true} =
             b

    refute Map.has_key?(Repo.get!(Tenancy.Environment, id).behaviour, "confirm_changes")

    assert Repo.exists?(from(e in Entry, where: e.op == "environments.update"))

    assert {:error, %Error{code: :invalid_input}} =
             Ops.run("environments.update", c.owner, %{
               "env_id" => id,
               "behaviour" => %{"x" => true}
             })
  end

  test "the PII secret lock and the Ops confirmation follow the switches", c do
    {:ok, dev} =
      Tenancy.create_environment(%{
        project_id: c.prj.id,
        slug: "dev",
        name: "Dev",
        kind: :development
      })

    assert Policy.lock_kind(dev) == :custom
    assert Policy.lock_kind(%{dev | behaviour: %{"lock_secret_redaction" => true}}) == :production

    {:ok, prod} =
      Tenancy.create_environment(%{
        project_id: c.prj.id,
        slug: "prod",
        name: "Prod",
        kind: :production,
        behaviour: %{"confirm_changes" => false}
      })

    mcp = %{c.owner | kind: :mcp, on_behalf_of: c.owner.id}

    gate = fn env ->
      Ops.run("feedback.update", mcp, %{
        "env_id" => env.id,
        "id" => Ket.ID.generate("fbk"),
        "status" => "closed"
      })
    end

    # past the gate the Op answers not_found (no such row); a production kind with confirm_changes off is not gated,
    # a development env with it on is
    assert {:error, %Error{code: :not_found}} = gate.(prod)
    {:ok, dev} = Tenancy.update_environment(dev, %{behaviour: %{"confirm_changes" => true}})
    assert {:error, %Error{code: :confirmation_required}} = gate.(dev)
  end
end
