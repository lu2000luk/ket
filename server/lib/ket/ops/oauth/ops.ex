defmodule Ket.Ops.OAuthGrants.Output do
  @moduledoc false
  # one connected app (`Ket.OAuth.render/1`)
  require OpenApiSpex
  alias OpenApiSpex.Schema

  OpenApiSpex.schema(%{
    title: "OAuthGrant",
    type: :object,
    properties: %{
      id: %Schema{type: :string, description: "`aut_` id of the grant (its refresh-token family)"},
      member_id: %Schema{type: :string},
      client: %Schema{
        type: :object,
        properties: %{
          id: %Schema{type: :string, description: "`oac_` id"},
          client_id: %Schema{type: :string, description: "CIMD URL, registered id or ket-cli"},
          name: %Schema{type: :string},
          host: %Schema{type: :string, nullable: true},
          kind: %Schema{type: :string, enum: ["cimd", "dcr", "preregistered"]},
          logo_uri: %Schema{type: :string, nullable: true},
          client_uri: %Schema{type: :string, nullable: true}
        }
      },
      scopes: %Schema{type: :array, items: %Schema{type: :string}},
      restrictions: %Schema{
        type: :object,
        properties: %{
          project_ids: %Schema{type: :array, items: %Schema{type: :string}},
          env_ids: %Schema{type: :array, items: %Schema{type: :string}},
          read_only: %Schema{type: :boolean}
        }
      },
      last_used_at: %Schema{type: :string, format: :"date-time", nullable: true},
      expires_at: %Schema{type: :string, format: :"date-time"},
      created_at: %Schema{type: :string, format: :"date-time"}
    }
  })

  @doc false
  def example,
    do: %{
      id: "aut_01h455vb4pex5vsknk084sn02q",
      member_id: "mem_01h455vb4pex5vsknk084sn02q",
      client: %{
        id: "oac_01h455vb4pex5vsknk084sn02q",
        client_id: "https://editor.example.com/oauth/client.json",
        name: "Example Editor",
        host: "editor.example.com",
        kind: "cimd",
        logo_uri: nil,
        client_uri: "https://editor.example.com"
      },
      scopes: ["mcp:connect", "projects:read", "analytics:read"],
      restrictions: %{project_ids: [], env_ids: [], read_only: true},
      last_used_at: "2026-11-30T10:00:00.000000Z",
      expires_at: "2026-12-30T10:00:00.000000Z",
      created_at: "2026-11-30T09:00:00.000000Z"
    }
end

defmodule Ket.Ops.OAuthGrants.Access do
  @moduledoc false
  # a member manages their own connected apps; `mcp:admin` reaches everyone's (07 §4.10)
  def admin?(actor, target), do: Ket.Authz.can?(actor, "mcp:admin", target)

  def member(%Ket.Actor{id: id}), do: id
end

defmodule Ket.Ops.OAuthGrants.List do
  @moduledoc "Op `oauth_grants.list` (07 §4.10): connected MCP apps (OAuth grants)."
  alias Ket.OAuth
  alias Ket.Ops.OAuthGrants.{Access, Output}
  alias Ket.Ops.Page
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Page

    OpenApiSpex.schema(%{
      title: "OAuthGrantsListInput",
      type: :object,
      properties:
        Map.merge(Page.input(), %{
          org_id: %Schema{type: :string, description: "Org id (`org_...`)"},
          all: %Schema{type: :boolean, description: "every member's grants (needs mcp:admin)"}
        }),
      required: [:org_id],
      additionalProperties: false
    })
  end

  defmodule ListOutput do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.OAuthGrants.Output
    alias Ket.Ops.Page

    OpenApiSpex.schema(%{
      title: "OAuthGrantsListOutput",
      type: :object,
      properties: %{
        grants: %Schema{type: :array, items: Output},
        next: Page.next()
      }
    })
  end

  use Ket.Op,
    name: "oauth_grants.list",
    summary: "List connected MCP apps",
    description: """
    Lists the live OAuth grants (MCP clients a member connected through the consent screen), newest first, paged
    with `limit`/`after`: the client (name, host, CIMD/registered/built-in), granted scopes, the project or
    environment restriction and read-only switch, last use and expiry. Your own by default; `all` lists every
    member's (mcp:admin).
    """,
    permission: "mcp:connect",
    scope: :org,
    input: Input,
    output: ListOutput,
    http: {:get, "/api/v1/orgs/:org_id/oauth-grants"},
    risk: :read,
    exposure: [:rest],
    toolset: :keys,
    examples: [
      %{
        input: %{org_id: "org_01h455vb4pex5vsknk084sn02q"},
        output: %{grants: [Output.example()], next: nil},
        note: "your connected apps"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    t = opts[:target]

    member =
      if input.all == true and Access.admin?(actor, t), do: nil, else: Access.member(actor)

    with {:ok, {rows, next}} <- OAuth.grants(t.org_id, [member_id: member] ++ Page.opts(input)),
         do: {:ok, %{grants: Enum.map(rows, &OAuth.render/1), next: next}}
  end
end

defmodule Ket.Ops.OAuthGrants.Revoke do
  @moduledoc "Op `oauth_grants.revoke` (07 §4.10): disconnects an MCP app."
  alias Ket.{Error, OAuth}
  alias Ket.Ops.OAuthGrants.{Access, Output}
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "OAuthGrantsRevokeInput",
      type: :object,
      properties: %{
        org_id: %Schema{type: :string, description: "Org id (`org_...`)"},
        id: %Schema{type: :string, description: "`aut_` grant id"}
      },
      required: [:org_id, :id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "oauth_grants.revoke",
    summary: "Disconnect an MCP app",
    description: """
    Revokes an OAuth grant: its refresh token and every access token minted from it stop working on every node at
    once; the client must ask for consent again. Members revoke their own grants; mcp:admin revokes anyone's.
    """,
    permission: "mcp:connect",
    scope: :org,
    input: Input,
    output: Output,
    http: {:post, "/api/v1/orgs/:org_id/oauth-grants/:id/revoke"},
    risk: :write,
    exposure: [:rest],
    toolset: :keys,
    examples: [
      %{
        input: %{org_id: "org_01h455vb4pex5vsknk084sn02q", id: "aut_01h455vb4pex5vsknk084sn02q"},
        output: Output.example(),
        note: "the editor loses access"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    t = opts[:target]

    with {:ok, g} <- OAuth.grant(t.org_id, input.id),
         :ok <- mine(actor, t, g) do
      OAuth.revoke_family(g.family_id)
      {:ok, OAuth.render(g), %{revoked: [nil, g.family_id], client: [nil, g.client.client_id]}}
    end
  end

  defp mine(actor, t, g) do
    if g.member_id == Access.member(actor) or Access.admin?(actor, t),
      do: :ok,
      else: {:error, Error.new(:not_found, "no such connected app")}
  end
end

defmodule Ket.Ops.MCPSettings.Output do
  @moduledoc false
  require OpenApiSpex
  alias OpenApiSpex.Schema

  OpenApiSpex.schema(%{
    title: "MCPSettings",
    type: :object,
    properties: %{
      confirmation: %Schema{
        type: :string,
        enum: ["standard", "strict"],
        description:
          "standard: the 07 §4.7 matrix; strict: every form confirmation becomes a URL approval"
      },
      allowed_client_hosts: %Schema{
        type: :array,
        items: %Schema{type: :string},
        description: "hosts of the MCP clients members may connect (empty: any)"
      }
    }
  })

  @doc false
  def of(org) do
    mcp = (org.settings || %{})["mcp"] || %{}

    %{
      confirmation: if(mcp["confirmation"] == "strict", do: "strict", else: "standard"),
      allowed_client_hosts: List.wrap(mcp["allowed_client_hosts"])
    }
  end
end

defmodule Ket.Ops.MCPSettings.Get do
  @moduledoc "Op `mcp_settings.get` (07 §4.7, §4.10)."
  alias Ket.Ops.MCPSettings.Output
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "MCPSettingsGetInput",
      type: :object,
      properties: %{org_id: %Schema{type: :string, description: "Org id (`org_...`)"}},
      required: [:org_id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "mcp_settings.get",
    summary: "Get the org's MCP settings",
    description: """
    The org's MCP settings: the confirmation mode (standard = form confirmations for reversible changes and URL
    approvals for egress and irreversible ones; strict = URL approvals for everything) and the allowlist of MCP
    client hosts members may connect (empty = any).
    """,
    permission: "mcp:read",
    scope: :org,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/orgs/:org_id/mcp-settings"},
    risk: :read,
    toolset: :keys,
    examples: [
      %{
        input: %{org_id: "org_01h455vb4pex5vsknk084sn02q"},
        output: %{confirmation: "standard", allowed_client_hosts: []},
        note: "the defaults"
      }
    ]

  @impl true
  def run(_actor, _input, opts), do: {:ok, Output.of(Ket.Tenancy.get_org(opts[:target].org_id))}
end

defmodule Ket.Ops.MCPSettings.Update do
  @moduledoc "Op `mcp_settings.update` (07 §4.7, §4.10)."
  alias Ket.Error
  alias Ket.Ops.MCPSettings.Output
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "MCPSettingsUpdateInput",
      type: :object,
      properties: %{
        org_id: %Schema{type: :string, description: "Org id (`org_...`)"},
        confirmation: %Schema{type: :string, enum: ["standard", "strict"]},
        allowed_client_hosts: %Schema{
          type: :array,
          maxItems: 100,
          items: %Schema{type: :string, pattern: ~S"^[A-Za-z0-9.\-]{1,253}$"}
        }
      },
      required: [:org_id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "mcp_settings.update",
    summary: "Update the org's MCP settings",
    description: """
    Sets the confirmation mode (standard or strict: strict turns every form confirmation into a URL approval on
    Ket's own page, for MCP clients that auto-accept forms) and the allowlist of MCP client hosts (a CIMD client's
    URL host or a registered client's redirect host; empty = any). Existing connections keep working until revoked.
    """,
    permission: "mcp:admin",
    scope: :org,
    input: Input,
    output: Output,
    http: {:patch, "/api/v1/orgs/:org_id/mcp-settings"},
    risk: :write,
    exposure: [:rest],
    toolset: :keys,
    examples: [
      %{
        input: %{
          org_id: "org_01h455vb4pex5vsknk084sn02q",
          confirmation: "strict",
          allowed_client_hosts: ["claude.ai"]
        },
        output: %{confirmation: "strict", allowed_client_hosts: ["claude.ai"]},
        note: "URL approvals only, one client host"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    org = Ket.Tenancy.get_org(opts[:target].org_id)
    before = Output.of(org)

    mcp =
      ((org.settings || %{})["mcp"] || %{})
      |> put("confirmation", input.confirmation)
      |> put(
        "allowed_client_hosts",
        input.allowed_client_hosts && Enum.map(input.allowed_client_hosts, &String.downcase/1)
      )

    case Ket.Tenancy.update_org(org, %{settings: Map.put(org.settings || %{}, "mcp", mcp)}) do
      {:ok, org} ->
        now = Output.of(org)
        {:ok, now, Map.new(now, fn {k, v} -> {k, [before[k], v]} end)}

      {:error, cs} ->
        {:error, Error.from_changeset(cs)}
    end
  end

  defp put(map, _k, nil), do: map
  defp put(map, k, v), do: Map.put(map, k, v)
end
