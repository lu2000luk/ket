defmodule Ket.Ops.Members.Member do
  @moduledoc false
  require OpenApiSpex
  alias OpenApiSpex.Schema

  OpenApiSpex.schema(%{
    title: "OrgMember",
    type: :object,
    properties: %{
      id: %Schema{type: :string, description: "`mem_` id"},
      email: %Schema{type: :string},
      name: %Schema{type: :string, nullable: true},
      role: %Schema{type: :string, description: "org role: owner, admin, member, viewer"},
      disabled: %Schema{type: :boolean},
      two_factor: %Schema{
        type: :boolean,
        description: "the member signs in with a second factor (TOTP)"
      },
      grants: %Schema{
        type: :array,
        description: "project roles: project_admin, developer, analyst, viewer",
        items: %Schema{
          type: :object,
          properties: %{
            project_id: %Schema{type: :string},
            role: %Schema{type: :string}
          }
        }
      },
      created_at: %Schema{type: :string, format: :"date-time"}
    }
  })

  @doc false
  def example(extra \\ %{}),
    do:
      Map.merge(
        %{
          id: "mem_01h455vb4pex5vsknk084sn02q",
          email: "ada@example.com",
          name: "Ada",
          role: "member",
          disabled: false,
          two_factor: true,
          grants: [%{project_id: "prj_01h455vb4pex5vsknk084sn02q", role: "developer"}],
          created_at: "2026-03-01T10:00:00.000Z"
        },
        extra
      )
end

defmodule Ket.Ops.Members.List do
  @moduledoc "Op `members.list` (08 §2.5 `/:org/settings/members`)."
  alias Ket.Ops.Members.Member
  alias Ket.Ops.Page
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "MembersListInput",
      type: :object,
      properties:
        Map.merge(Page.search_input("name or email"), %{
          org_id: %Schema{type: :string, description: "Org id (`org_...`)"},
          role: %Schema{
            type: :string,
            enum: ~w(owner admin member viewer),
            description: "only members with this org role"
          }
        }),
      required: [:org_id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "MembersListOutput",
      type: :object,
      properties: %{
        members: %Schema{
          type: :array,
          items: Ket.Ops.Members.Member
        },
        next: Page.next(),
        total: Page.total()
      }
    })
  end

  use Ket.Op,
    name: "members.list",
    summary: "List the members of an organization",
    description: """
    The organization's members with their org role (owner, admin, member, viewer) and their project roles
    (project_admin, developer, analyst, viewer). Disabled members are listed with `disabled: true`. Needs org owner
    or admin. Paged with `limit`/`after`; `q` searches name and email, `role` narrows to one org role, `total` counts
    the matches.
    """,
    permission: "members:read",
    scope: :org,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/orgs/:org_id/members"},
    risk: :read,
    toolset: :projects,
    examples: [
      %{
        input: %{org_id: "org_01h455vb4pex5vsknk084sn02q"},
        output: %{
          members: [Member.example()],
          next: nil,
          total: 1
        },
        note: "one developer"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    rows =
      for r <- Ket.Tenancy.list_org_members(opts[:target].org_id),
          input.role in [nil, to_string(r.role)],
          Ket.Repo.Page.matches?(input.q, [r.member.name, r.member.email]),
          do: r

    with {:ok, {page, next}} <-
           Ket.Repo.Page.list(
             rows,
             &(&1.member.email <> " " <> &1.member.id),
             input.limit,
             input.after
           ),
         do: {:ok, %{members: Enum.map(page, &render/1), next: next, total: length(rows)}}
  end

  @doc false
  def render(%{member: m, role: role, grants: grants}),
    do: %{
      id: m.id,
      email: m.email,
      name: m.name,
      role: role,
      disabled: m.disabled_at != nil,
      two_factor: m.totp_secret != nil,
      grants: for({p, r} <- grants, do: %{project_id: p, role: r}),
      created_at: m.inserted_at
    }
end
