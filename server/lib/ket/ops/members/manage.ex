defmodule Ket.Ops.Members.Rules do
  @moduledoc false
  # Shared checks of `members.update` / `members.remove` (08 §2.5 `/:org/settings/members`): the member must be in
  # the org; only an owner gives, takes or touches the owner role; the org always keeps one owner.

  def target(org_id, member_id) do
    case Ket.Tenancy.membership(org_id, member_id) do
      nil -> {:error, Ket.Error.new(:not_found, "no such member in this organization")}
      ms -> {:ok, ms}
    end
  end

  def owner_ok(actor, org_id, old_role, new_role) do
    touches_owner = old_role == "owner" or new_role == "owner"

    if touches_owner and actor_role(actor, org_id) != "owner",
      do:
        {:error,
         Ket.Error.new(:forbidden, "only an owner can give, change or remove the owner role")},
      else: :ok
  end

  def keeps_owner(org_id, "owner", new_role) when new_role != "owner" do
    if Ket.Tenancy.owner_count(org_id) <= 1,
      do: {:error, Ket.Error.new(:conflict, "an organization keeps at least one owner")},
      else: :ok
  end

  def keeps_owner(_org_id, _old, _new), do: :ok

  defp actor_role(%{kind: :member, id: id}, org_id) do
    case Ket.Tenancy.membership(org_id, id) do
      %{role: role} -> role
      nil -> nil
    end
  end

  defp actor_role(_actor, _org_id), do: nil
end

defmodule Ket.Ops.Members.Update do
  @moduledoc "Op `members.update` (08 §2.5 `/:org/settings/members`): org role and project roles."
  alias Ket.Ops.Members.List, as: MembersList
  alias Ket.Ops.Members.{Member, Rules}
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "MembersUpdateInput",
      type: :object,
      properties: %{
        org_id: %Schema{type: :string, description: "Org id (`org_...`)"},
        member_id: %Schema{type: :string, description: "Member id (`mem_...`)"},
        role: %Schema{
          type: :string,
          enum: ~w(owner admin member viewer),
          description: "new org role"
        },
        grants: %Schema{
          type: :array,
          maxItems: 500,
          description:
            "replaces every project role of the member in this org; [] removes them all",
          items: %Schema{
            type: :object,
            properties: %{
              project_id: %Schema{type: :string},
              role: %Schema{type: :string, enum: ~w(project_admin developer analyst viewer)}
            },
            required: [:project_id, :role]
          }
        }
      },
      required: [:org_id, :member_id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "members.update",
    summary: "Change a member's org role or project roles",
    description: """
    Sets the member's org role (owner, admin, member, viewer) and/or replaces its project roles (project_admin,
    developer, analyst, viewer) in this organization's projects. Only an owner gives, changes or removes the owner
    role, and the organization always keeps one owner. Needs org owner or admin. Audited with the old and new roles.
    """,
    permission: "members:write",
    scope: :org,
    input: Input,
    output: Member,
    http: {:patch, "/api/v1/orgs/:org_id/members/:member_id"},
    risk: :write,
    confirm: :always,
    toolset: :projects,
    examples: [
      %{
        input: %{
          org_id: "org_01h455vb4pex5vsknk084sn02q",
          member_id: "mem_01h455vb4pex5vsknk084sn02q",
          role: "member",
          grants: [%{project_id: "prj_01h455vb4pex5vsknk084sn02q", role: "analyst"}]
        },
        output:
          Member.example(%{
            grants: [%{project_id: "prj_01h455vb4pex5vsknk084sn02q", role: "analyst"}]
          }),
        note: "make a member an analyst of one project"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    org_id = opts[:target].org_id
    member_id = input.member_id
    role = Map.get(input, :role)
    grants = input |> Map.get(:grants) |> grant_map()

    with {:ok, old} <- Rules.target(org_id, member_id),
         :ok <- Rules.owner_ok(actor, org_id, old.role, role || old.role),
         :ok <- Rules.keeps_owner(org_id, old.role, role || old.role),
         :ok <- projects_ok(org_id, grants),
         :ok <- Ket.Tenancy.set_membership(org_id, member_id, role, grants) do
      new = Ket.Tenancy.membership(org_id, member_id)
      row = Enum.find(Ket.Tenancy.list_org_members(org_id), &(&1.member.id == member_id))
      {:ok, MembersList.render(row), changes(old, new)}
    end
  end

  defp grant_map(nil), do: nil

  defp grant_map(grants),
    do: Map.new(grants, fn g -> {g[:project_id] || g["project_id"], g[:role] || g["role"]} end)

  defp projects_ok(_org_id, nil), do: :ok

  defp projects_ok(org_id, grants) do
    ours = org_id |> Ket.Tenancy.list_projects() |> MapSet.new(& &1.id)

    if Enum.all?(Map.keys(grants), &MapSet.member?(ours, &1)),
      do: :ok,
      else:
        {:error,
         Ket.Error.new(:invalid_input, "a grant names a project outside this organization")}
  end

  defp changes(old, new) do
    %{role: [old.role, new.role], grants: [old.grants, new.grants]}
    |> Map.filter(fn {_k, [a, b]} -> a != b end)
  end
end

defmodule Ket.Ops.Members.Remove do
  @moduledoc "Op `members.remove` (08 §2.5 `/:org/settings/members`)."
  alias Ket.Ops.Members.Rules
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "MembersRemoveInput",
      type: :object,
      properties: %{
        org_id: %Schema{type: :string, description: "Org id (`org_...`)"},
        member_id: %Schema{type: :string, description: "Member id (`mem_...`)"}
      },
      required: [:org_id, :member_id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "MembersRemoveOutput",
      type: :object,
      properties: %{
        member_id: %Schema{type: :string},
        removed: %Schema{type: :boolean}
      }
    })
  end

  use Ket.Op,
    name: "members.remove",
    summary: "Remove a member from an organization",
    description: """
    Removes the member's org membership and its project roles in this organization; the member's account and its
    other organizations stay. Its personal access tokens for this org stop working because the member no longer has
    roles here. Only an owner removes an owner, and the organization always keeps one owner. Needs org owner or
    admin.
    """,
    permission: "members:delete",
    scope: :org,
    input: Input,
    output: Output,
    http: {:delete, "/api/v1/orgs/:org_id/members/:member_id"},
    risk: :destructive,
    confirm: :always,
    toolset: :projects,
    examples: [
      %{
        input: %{
          org_id: "org_01h455vb4pex5vsknk084sn02q",
          member_id: "mem_01h455vb4pex5vsknk084sn02q"
        },
        output: %{member_id: "mem_01h455vb4pex5vsknk084sn02q", removed: true},
        note: "remove a member"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    org_id = opts[:target].org_id

    with {:ok, old} <- Rules.target(org_id, input.member_id),
         :ok <- Rules.owner_ok(actor, org_id, old.role, nil),
         :ok <- Rules.keeps_owner(org_id, old.role, nil) do
      :ok = Ket.Tenancy.remove_membership(org_id, input.member_id)

      {:ok, %{member_id: input.member_id, removed: true},
       %{role: [old.role, nil], grants: [old.grants, %{}]}}
    end
  end
end
