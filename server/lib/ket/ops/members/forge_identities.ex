defmodule Ket.Ops.Members.ForgeIdentities do
  @moduledoc false
  # shared by members.forge_identities_* (14 §7.5): everybody manages their own accounts, `members:manage` everybody's
  alias Ket.{Authz, Error}
  alias Ket.Forges.Identities
  alias Ket.Ops.Members.Rules
  alias OpenApiSpex.Schema

  def account,
    do: %Schema{
      type: :object,
      properties: %{
        host: %Schema{type: :string, description: "the forge's host, e.g. `github.com`"},
        user_id: %Schema{
          type: :string,
          description: "the account's id there; it outlives a rename"
        },
        login: %Schema{type: :string, description: "its name when it was linked"},
        created_by: %Schema{type: :string, description: "who linked it"},
        created_at: %Schema{type: :string, format: :"date-time", description: "when"}
      }
    }

  def output(title),
    do: %{
      title: title,
      type: :object,
      properties: %{
        accounts: %Schema{type: :array, items: account(), description: "the linked accounts"}
      }
    }

  def example,
    do: %{
      host: "github.com",
      user_id: "583231",
      login: "ada",
      created_by: "mem_01h455vb4pex5vsknk084sn02q",
      created_at: "2026-11-20T10:00:00.000000Z"
    }

  def allowed(actor, t, member_id, permission) do
    own? = actor.kind == :member and actor.id == member_id

    with :ok <-
           if(own? or Authz.can?(actor, permission, t),
             do: :ok,
             else:
               {:error,
                Error.new(
                  :forbidden,
                  "these are another member's forge accounts: that needs #{permission}",
                  %{permission: permission}
                )}
           ),
         {:ok, _} <- Rules.target(t.org_id, member_id),
         do: :ok
  end

  def render(org_id, member_id) do
    for i <- Identities.list(org_id, member_id),
        do: %{
          host: i.host,
          user_id: i.user_id,
          login: i.login,
          created_by: i.created_by,
          created_at: i.inserted_at
        }
  end
end

defmodule Ket.Ops.Members.ForgeIdentitiesGet do
  @moduledoc "Op `members.forge_identities_get` (14 §7.5)."
  alias Ket.Ops.Members.ForgeIdentities
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "MembersForgeIdentitiesGetInput",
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
    alias Ket.Ops.Members.ForgeIdentities
    OpenApiSpex.schema(ForgeIdentities.output("MembersForgeIdentitiesGetOutput"))
  end

  use Ket.Op,
    name: "members.forge_identities_get",
    summary: "Get a member's forge accounts",
    description: """
    The accounts on GitHub, GitLab, Bitbucket, Gitea or Forgejo linked to a member of the organization. An approval,
    merge or push by one of them on a project's forge repository counts as that member's. Accounts without a link are
    matched by email as the git source's match_email says and are not listed. Your own, or members:read.
    """,
    permission: "projects:read",
    scope: :org,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/orgs/:org_id/members/:member_id/forge-identities"},
    risk: :read,
    toolset: :projects,
    examples: [
      %{
        input: %{
          org_id: "org_01h455vb4pex5vsknk084sn02q",
          member_id: "mem_01h455vb4pex5vsknk084sn02q"
        },
        output: %{accounts: [ForgeIdentities.example()]},
        note: "one GitHub account"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    t = opts[:target]

    with :ok <- ForgeIdentities.allowed(actor, t, input.member_id, "members:read"),
         do: {:ok, %{accounts: ForgeIdentities.render(t.org_id, input.member_id)}}
  end
end

defmodule Ket.Ops.Members.ForgeIdentitiesUpdate do
  @moduledoc """
  Op `members.forge_identities_update` (14 §7.5). The forge is asked for the accounts in `prepare/3`, outside the
  transaction.
  """
  alias Ket.{Error, Tenancy}
  alias Ket.Forges.Identities
  alias Ket.Ops.Members.ForgeIdentities
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "MembersForgeIdentitiesUpdateInput",
      type: :object,
      properties: %{
        org_id: %Schema{type: :string, description: "Org id (`org_...`)"},
        member_id: %Schema{type: :string, description: "Member id (`mem_...`)"},
        project_id: %Schema{
          type: :string,
          description:
            "look for the integration in this project too, not only in the organization"
        },
        link: %Schema{
          type: :array,
          maxItems: 20,
          description: "accounts to link; the forge is asked for their ids",
          items: %Schema{
            type: :object,
            properties: %{
              integration: %Schema{
                type: :string,
                maxLength: 200,
                description: "a forge install (`int_` id or name) on that forge"
              },
              login: %Schema{
                type: :string,
                minLength: 1,
                maxLength: 200,
                description:
                  "the account's name; Bitbucket Cloud: its account id (`557058:...`) or uuid (`{...}`)"
              }
            },
            required: [:integration, :login],
            additionalProperties: false
          }
        },
        unlink: %Schema{
          type: :array,
          maxItems: 20,
          description: "accounts to unlink",
          items: %Schema{
            type: :object,
            properties: %{
              host: %Schema{type: :string, maxLength: 300, description: "the forge's host"},
              user_id: %Schema{
                type: :string,
                maxLength: 200,
                description: "the account's id there"
              }
            },
            required: [:host, :user_id],
            additionalProperties: false
          }
        }
      },
      required: [:org_id, :member_id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Members.ForgeIdentities

    OpenApiSpex.schema(ForgeIdentities.output("MembersForgeIdentitiesUpdateOutput"))
  end

  use Ket.Op,
    name: "members.forge_identities_update",
    summary: "Link or unlink a member's forge accounts",
    description: """
    Says which accounts on a forge are a member's, so that their approvals, merges and pushes there count as that
    member's in Ket. `link` names a forge integration and the account; Ket asks the forge for its id, so a rename
    changes nothing. An account belongs to one member: 409 when it is another's. Your own, or members:manage.
    """,
    permission: "projects:read",
    scope: :org,
    input: Input,
    output: Output,
    http: {:patch, "/api/v1/orgs/:org_id/members/:member_id/forge-identities"},
    risk: :egress,
    confirm: :always,
    toolset: :projects,
    examples: [
      %{
        input: %{
          org_id: "org_01h455vb4pex5vsknk084sn02q",
          member_id: "mem_01h455vb4pex5vsknk084sn02q",
          link: [%{integration: "github", login: "ada"}]
        },
        output: %{accounts: [ForgeIdentities.example()]},
        note: "ada on GitHub is this member"
      }
    ]

  @impl true
  def prepare(actor, input, opts) do
    with {:ok, found} <- found(actor, input, opts[:target]),
         do: {:ok, Keyword.put(opts, :found, found)}
  end

  @impl true
  def run(actor, input, opts) do
    t = opts[:target]
    before = logins(t, input)

    with {:ok, accounts} <-
           if(opts[:found], do: {:ok, opts[:found]}, else: found(actor, input, t)),
         :ok <- Identities.unlink(t.org_id, input.member_id, plain(input.unlink)),
         :ok <- Identities.link(t.org_id, input.member_id, accounts, actor.id) do
      {:ok, %{accounts: ForgeIdentities.render(t.org_id, input.member_id)},
       %{forge_identities: [before, logins(t, input)]}}
    end
  end

  defp logins(t, input),
    do: for(i <- Identities.list(t.org_id, input.member_id), do: "#{i.login}@#{i.host}")

  defp found(actor, input, t) do
    with :ok <- ForgeIdentities.allowed(actor, t, input.member_id, "members:manage"),
         {:ok, t} <- target(t, input.project_id),
         do: Enum.reduce_while(plain(input.link), {:ok, []}, &find(t, &1, &2))
  end

  defp find(t, a, {:ok, acc}) do
    case Identities.find(t, a.integration, a.login) do
      {:ok, account} -> {:cont, {:ok, acc ++ [account]}}
      error -> {:halt, error}
    end
  end

  defp target(t, nil), do: {:ok, t}

  defp target(t, project_id) do
    case Tenancy.get_project(project_id) do
      %{org_id: org} = p when org == t.org_id -> {:ok, Map.put(t, :project_id, p.id)}
      _ -> {:error, Error.new(:not_found, "no such project in this organization")}
    end
  end

  # nested objects of an input arrive with string or atom keys
  defp plain(list),
    do:
      for(m <- list || [], do: Map.new(m, fn {k, v} -> {String.to_existing_atom("#{k}"), v} end))
end
