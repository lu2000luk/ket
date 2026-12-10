defmodule Ket.Ops.SSO.Schemas do
  @moduledoc false
  require OpenApiSpex
  alias OpenApiSpex.Schema

  @org "org_01h455vb4pex5vsknk084sn02q"
  @conn "sso_01h455vb4pex5vsknk084sn02q"
  @dom "dom_01h455vb4pex5vsknk084sn02q"

  def org, do: @org
  def conn_id, do: @conn
  def dom_id, do: @dom
  def org_id, do: %Schema{type: :string, description: "Org id (`org_...`)"}

  def role_map,
    do: %Schema{
      type: :object,
      additionalProperties: %Schema{type: :string, enum: ["admin", "member", "viewer"]},
      description:
        "IdP group → org role, applied on every SSO sign-in (the highest wins; owners keep their role)"
    }

  @doc "The writable connection fields (create and update)."
  def fields,
    do: %{
      name: %Schema{type: :string, minLength: 1, maxLength: 100},
      issuer: %Schema{
        type: :string,
        maxLength: 500,
        description:
          "the IdP's issuer URL; `<issuer>/.well-known/openid-configuration` must answer"
      },
      client_id: %Schema{type: :string, minLength: 1, maxLength: 500},
      client_secret: %Schema{
        type: :string,
        minLength: 1,
        maxLength: 2048,
        description: "write-only"
      },
      scopes: %Schema{
        type: :string,
        maxLength: 500,
        description: "default `openid email profile`"
      },
      token_auth: %Schema{type: :string, enum: ["client_secret_basic", "client_secret_post"]},
      email_claim: %Schema{type: :string, maxLength: 100, description: "default `email`"},
      name_claim: %Schema{type: :string, maxLength: 100, description: "default `name`"},
      groups_claim: %Schema{type: :string, maxLength: 100, description: "default `groups`"},
      role_map: role_map(),
      require_email_verified: %Schema{
        type: :boolean,
        description: "refuse emails the IdP has not verified (`email_verified`); default true"
      },
      allowed_domains: %Schema{
        type: :array,
        maxItems: 100,
        items: %Schema{type: :string, maxLength: 253},
        description: "email domains that may sign in (empty: any)"
      },
      jit_enabled: %Schema{type: :boolean, description: "create unknown members on first sign-in"},
      default_role: %Schema{type: :string, enum: ["admin", "member", "viewer"]},
      enforced: %Schema{
        type: :boolean,
        description:
          "members must sign in through SSO; password sign-in and password sessions are refused (owners exempt)"
      },
      enabled: %Schema{type: :boolean}
    }

  OpenApiSpex.schema(%{
    title: "SSOConnection",
    type: :object,
    properties: %{
      id: %Schema{type: :string, description: "`sso_` id"},
      name: %Schema{type: :string},
      protocol: %Schema{type: :string, enum: ["oidc", "saml"]},
      issuer: %Schema{type: :string},
      client_id: %Schema{type: :string},
      has_client_secret: %Schema{type: :boolean},
      scopes: %Schema{type: :string},
      token_auth: %Schema{type: :string},
      email_claim: %Schema{type: :string},
      name_claim: %Schema{type: :string},
      groups_claim: %Schema{type: :string},
      role_map: %Schema{type: :object},
      require_email_verified: %Schema{type: :boolean},
      allowed_domains: %Schema{type: :array, items: %Schema{type: :string}},
      jit_enabled: %Schema{type: :boolean},
      default_role: %Schema{type: :string},
      enforced: %Schema{type: :boolean},
      enabled: %Schema{type: :boolean},
      redirect_uri: %Schema{type: :string, description: "the callback URL to register at the IdP"},
      sign_in_path: %Schema{
        type: :string,
        description: "the path that starts a sign-in with this org's SSO"
      },
      last_login_at: %Schema{type: :string, format: :"date-time", nullable: true},
      created_at: %Schema{type: :string, format: :"date-time"},
      updated_at: %Schema{type: :string, format: :"date-time"}
    }
  })

  @defaults %{
    "scopes" => "openid email profile",
    "token_auth" => "client_secret_basic",
    "email_claim" => "email",
    "name_claim" => "name",
    "groups_claim" => "groups",
    "role_map" => %{},
    "require_email_verified" => true,
    "allowed_domains" => []
  }

  def render(c, slug) do
    cfg = Map.merge(@defaults, c.config || %{})

    %{
      id: c.id,
      name: c.name,
      protocol: to_string(c.protocol),
      issuer: cfg["issuer"],
      client_id: cfg["client_id"],
      has_client_secret: c.secret_enc != nil,
      scopes: cfg["scopes"],
      token_auth: cfg["token_auth"],
      email_claim: cfg["email_claim"],
      name_claim: cfg["name_claim"],
      groups_claim: cfg["groups_claim"],
      role_map: cfg["role_map"],
      require_email_verified: cfg["require_email_verified"] != false,
      allowed_domains: cfg["allowed_domains"],
      jit_enabled: c.jit_enabled,
      default_role: c.default_role,
      enforced: c.enforced,
      enabled: c.enabled,
      redirect_uri: base() <> "/oauth/oidc/callback",
      sign_in_path: "/api/v1/session/sso/" <> (slug || ""),
      last_login_at: c.last_login_at,
      created_at: c.inserted_at,
      updated_at: c.updated_at
    }
  end

  defp base,
    do:
      String.trim_trailing(
        Application.get_env(:ket, :boot, [])[:public_url] || "http://localhost:8080",
        "/"
      )

  def slug(org_id), do: (Ket.Tenancy.get_org(org_id) || %{slug: nil}).slug

  def example(extra \\ %{}),
    do:
      Map.merge(
        %{
          id: @conn,
          name: "Okta",
          protocol: "oidc",
          issuer: "https://acme.okta.com",
          client_id: "0oa1b2c3d4",
          has_client_secret: true,
          scopes: "openid email profile",
          token_auth: "client_secret_basic",
          email_claim: "email",
          name_claim: "name",
          groups_claim: "groups",
          role_map: %{"ket-admins" => "admin"},
          require_email_verified: true,
          allowed_domains: ["acme.com"],
          jit_enabled: true,
          default_role: "member",
          enforced: false,
          enabled: true,
          redirect_uri: "https://ket.acme.com/oauth/oidc/callback",
          sign_in_path: "/api/v1/session/sso/acme",
          last_login_at: nil,
          created_at: "2026-03-01T10:00:00.000Z",
          updated_at: "2026-03-01T10:00:00.000Z"
        },
        extra
      )
end

defmodule Ket.Ops.SSO.Domain do
  @moduledoc false
  require OpenApiSpex
  alias Ket.Accounts.SSO
  alias Ket.Ops.SSO.Schemas
  alias OpenApiSpex.Schema

  OpenApiSpex.schema(%{
    title: "VerifiedDomain",
    type: :object,
    properties: %{
      id: %Schema{type: :string, description: "`dom_` id"},
      domain: %Schema{type: :string},
      txt_record: %Schema{
        type: :string,
        description: "the DNS TXT value to publish on the domain"
      },
      verified: %Schema{type: :boolean},
      verified_at: %Schema{type: :string, format: :"date-time", nullable: true},
      checked_at: %Schema{type: :string, format: :"date-time", nullable: true},
      created_at: %Schema{type: :string, format: :"date-time"}
    }
  })

  def render(d),
    do: %{
      id: d.id,
      domain: d.domain,
      txt_record: SSO.txt_record(d),
      verified: d.verified_at != nil,
      verified_at: d.verified_at,
      checked_at: d.checked_at,
      created_at: d.inserted_at
    }

  def example(extra \\ %{}),
    do:
      Map.merge(
        %{
          id: Schemas.dom_id(),
          domain: "acme.com",
          txt_record: "ket-verification=Zm9vYmFyYmF6cXV4cXV1eA",
          verified: true,
          verified_at: "2026-03-01T10:05:00.000Z",
          checked_at: "2026-03-01T10:05:00.000Z",
          created_at: "2026-03-01T10:00:00.000Z"
        },
        extra
      )
end

defmodule Ket.Ops.SSO.OrgSecurity do
  @moduledoc false
  require OpenApiSpex
  alias Ket.Accounts.{SSO, TwoFactor}
  alias OpenApiSpex.Schema

  OpenApiSpex.schema(%{
    title: "OrgSecurity",
    type: :object,
    properties: %{
      require_2fa: %Schema{
        type: :boolean,
        description:
          "members must have two-factor sign-in to act in the org (SSO sessions count as the IdP's)"
      },
      sso_enforced: %Schema{type: :boolean, description: "an enabled SSO connection enforces SSO"},
      members: %Schema{type: :integer},
      members_without_2fa: %Schema{type: :integer}
    }
  })

  def of(org) do
    rows = Ket.Tenancy.list_org_members(org.id)

    %{
      require_2fa: TwoFactor.require_2fa?(org),
      sso_enforced: SSO.enforced?(org.id),
      members: length(rows),
      members_without_2fa: Enum.count(rows, &(&1.member.totp_secret == nil))
    }
  end
end

defmodule Ket.Ops.OrgSecurity.Get do
  @moduledoc "Op `org_security.get` (08 §2.5 `/:org/settings/security`)."
  alias Ket.Ops.SSO.{OrgSecurity, Schemas}

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "OrgSecurityGetInput",
      type: :object,
      properties: %{org_id: Schemas.org_id()},
      required: [:org_id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "org_security.get",
    summary: "Get the org's sign-in rules",
    description: """
    The org's sign-in rules: whether members need two-factor sign-in, whether an SSO connection enforces SSO, and
    how many members have no second factor yet.
    """,
    permission: "members:read",
    scope: :org,
    input: Input,
    output: OrgSecurity,
    http: {:get, "/api/v1/orgs/:org_id/security"},
    risk: :read,
    toolset: :projects,
    examples: [
      %{
        input: %{org_id: Schemas.org()},
        output: %{require_2fa: true, sso_enforced: false, members: 12, members_without_2fa: 2},
        note: "2FA required, two members still without it"
      }
    ]

  @impl true
  def run(_actor, _input, opts),
    do: {:ok, OrgSecurity.of(Ket.Tenancy.get_org(opts[:target].org_id))}
end

defmodule Ket.Ops.OrgSecurity.Update do
  @moduledoc "Op `org_security.update` (08 §2.5 `/:org/settings/security`)."
  alias Ket.Accounts.TwoFactor
  alias Ket.Error
  alias Ket.Ops.SSO.{OrgSecurity, Schemas}
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "OrgSecurityUpdateInput",
      type: :object,
      properties: %{org_id: Schemas.org_id(), require_2fa: %Schema{type: :boolean}},
      required: [:org_id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "org_security.update",
    summary: "Require two-factor sign-in in the org",
    description: """
    Turns the org's two-factor requirement on or off. While it is on, dashboard sessions of members without a
    second factor are refused in the org (`403 two_factor_required`) until they turn it on in their account
    security settings; SSO sessions pass (the IdP owns the factors). API keys and tokens are not affected.
    """,
    permission: "members:admin",
    scope: :org,
    input: Input,
    output: OrgSecurity,
    http: {:patch, "/api/v1/orgs/:org_id/security"},
    risk: :write,
    sensitive: true,
    confirm: :always,
    exposure: [:rest],
    toolset: :projects,
    examples: [
      %{
        input: %{org_id: Schemas.org(), require_2fa: true},
        output: %{require_2fa: true, sso_enforced: false, members: 12, members_without_2fa: 2},
        note: "require 2FA"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    org = Ket.Tenancy.get_org(opts[:target].org_id)
    before = TwoFactor.require_2fa?(org)
    settings = org.settings || %{}

    security =
      if is_boolean(input.require_2fa),
        do: Map.put(settings["security"] || %{}, "require_2fa", input.require_2fa),
        else: settings["security"] || %{}

    case Ket.Tenancy.update_org(org, %{settings: Map.put(settings, "security", security)}) do
      {:ok, org} ->
        out = OrgSecurity.of(org)
        {:ok, out, %{require_2fa: [before, out.require_2fa]}}

      {:error, cs} ->
        {:error, Error.from_changeset(cs)}
    end
  end
end

defmodule Ket.Ops.SSOConnections.List do
  @moduledoc "Op `sso_connections.list` (08 §9.3)."
  alias Ket.Accounts.SSO
  alias Ket.Ops.Page
  alias Ket.Ops.SSO.Schemas
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "SSOConnectionsListInput",
      type: :object,
      properties: Map.merge(%{org_id: Schemas.org_id()}, Page.input()),
      required: [:org_id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "SSOConnectionsListOutput",
      type: :object,
      properties: %{connections: %Schema{type: :array, items: Schemas}, next: Page.next()}
    })
  end

  use Ket.Op,
    name: "sso_connections.list",
    summary: "List SSO connections",
    description: """
    The org's single sign-on connections (OpenID Connect), oldest first, paged with limit/after: issuer, client id,
    claim mapping, JIT provisioning, enforcement, and the redirect URI to register at the IdP. Client secrets are
    never returned.
    """,
    permission: "members:read",
    scope: :org,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/orgs/:org_id/sso/connections"},
    risk: :read,
    toolset: :projects,
    examples: [
      %{
        input: %{org_id: Schemas.org()},
        output: %{connections: [Schemas.example()], next: nil},
        note: "one Okta connection"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    org_id = opts[:target].org_id
    slug = Schemas.slug(org_id)

    with {:ok, {rows, next}} <- SSO.list(org_id, input.limit, input.after),
         do: {:ok, %{connections: Enum.map(rows, &Schemas.render(&1, slug)), next: next}}
  end
end

defmodule Ket.Ops.SSOConnections.Get do
  @moduledoc "Op `sso_connections.get` (08 §9.3)."
  alias Ket.Accounts.SSO
  alias Ket.Ops.SSO.Schemas
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "SSOConnectionsGetInput",
      type: :object,
      properties: %{
        org_id: Schemas.org_id(),
        id: %Schema{type: :string, description: "`sso_` id"}
      },
      required: [:org_id, :id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "sso_connections.get",
    summary: "Get an SSO connection",
    description: "One SSO connection of the org. The client secret is never returned.",
    permission: "members:read",
    scope: :org,
    input: Input,
    output: Schemas,
    http: {:get, "/api/v1/orgs/:org_id/sso/connections/:id"},
    risk: :read,
    toolset: :projects,
    examples: [
      %{
        input: %{org_id: Schemas.org(), id: Schemas.conn_id()},
        output: Schemas.example(),
        note: "one"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    org_id = opts[:target].org_id
    with {:ok, c} <- SSO.get(org_id, input.id), do: {:ok, Schemas.render(c, Schemas.slug(org_id))}
  end
end

defmodule Ket.Ops.SSOConnections.Create do
  @moduledoc "Op `sso_connections.create` (08 §9.3)."
  alias Ket.Accounts.SSO
  alias Ket.Ops.SSO.Schemas

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "SSOConnectionsCreateInput",
      type: :object,
      properties: Map.merge(%{org_id: Schemas.org_id()}, Schemas.fields()),
      required: [:org_id, :issuer, :client_id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "sso_connections.create",
    summary: "Create an SSO connection",
    description: """
    Connects an OpenID Connect identity provider (Okta, Entra ID, Google Workspace, Keycloak, Authentik, ...) to the
    org: members sign in at the IdP (authorization code + PKCE, ID token checked against the IdP's keys). Register
    the answered `redirect_uri` at the IdP. `jit_enabled` creates members on first sign-in with `default_role`;
    `role_map` maps IdP groups to org roles; `enforced` refuses password sign-in for the org's members (owners
    exempt as break-glass). Verify the members' email domain (verified_domains) so the login page can find the IdP
    from an email.
    """,
    permission: "members:admin",
    scope: :org,
    input: Input,
    output: Schemas,
    http: {:post, "/api/v1/orgs/:org_id/sso/connections"},
    risk: :write,
    sensitive: true,
    sensitive_inputs: [:client_secret],
    confirm: :always,
    toolset: :projects,
    examples: [
      %{
        input: %{
          org_id: Schemas.org(),
          name: "Okta",
          issuer: "https://acme.okta.com",
          client_id: "0oa1b2c3d4",
          client_secret: "a-client-secret",
          role_map: %{"ket-admins" => "admin"},
          allowed_domains: ["acme.com"]
        },
        output: Schemas.example(),
        note: "Okta with JIT provisioning"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    org_id = opts[:target].org_id
    attrs = input |> Map.from_struct() |> Map.drop([:org_id])

    with {:ok, c} <- SSO.create(org_id, attrs), do: {:ok, Schemas.render(c, Schemas.slug(org_id))}
  end
end

defmodule Ket.Ops.SSOConnections.Update do
  @moduledoc "Op `sso_connections.update` (08 §9.3)."
  alias Ket.Accounts.SSO
  alias Ket.Ops.SSO.Schemas
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "SSOConnectionsUpdateInput",
      type: :object,
      properties:
        Map.merge(
          %{org_id: Schemas.org_id(), id: %Schema{type: :string, description: "`sso_` id"}},
          Schemas.fields()
        ),
      required: [:org_id, :id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "sso_connections.update",
    summary: "Update an SSO connection",
    description: """
    Changes an SSO connection: issuer, client, claims, role mapping, JIT, enforcement, or turns it off (enabled
    false). A given client_secret replaces the stored one. Enforcing SSO ends nothing at once: password sessions are
    refused in the org from their next call.
    """,
    permission: "members:admin",
    scope: :org,
    input: Input,
    output: Schemas,
    http: {:patch, "/api/v1/orgs/:org_id/sso/connections/:id"},
    risk: :write,
    sensitive: true,
    sensitive_inputs: [:client_secret],
    confirm: :always,
    toolset: :projects,
    examples: [
      %{
        input: %{org_id: Schemas.org(), id: Schemas.conn_id(), enforced: true},
        output: Schemas.example(%{enforced: true}),
        note: "enforce SSO"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    org_id = opts[:target].org_id
    attrs = input |> Map.from_struct() |> Map.drop([:org_id, :id])

    with {:ok, {old, new}} <- SSO.update(org_id, input.id, attrs) do
      slug = Schemas.slug(org_id)
      {a, b} = {Schemas.render(old, slug), Schemas.render(new, slug)}

      changes =
        for {k, v} <- b,
            k not in [:updated_at, :has_client_secret],
            a[k] != v,
            into: %{},
            do: {k, [a[k], v]}

      changes =
        if input.client_secret,
          do: Map.put(changes, :client_secret, [nil, "[redacted]"]),
          else: changes

      {:ok, b, changes}
    end
  end
end

defmodule Ket.Ops.SSOConnections.Delete do
  @moduledoc "Op `sso_connections.delete` (08 §9.3)."
  alias Ket.Accounts.SSO
  alias Ket.Ops.SSO.Schemas
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "SSOConnectionsDeleteInput",
      type: :object,
      properties: %{
        org_id: Schemas.org_id(),
        id: %Schema{type: :string, description: "`sso_` id"}
      },
      required: [:org_id, :id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "sso_connections.delete",
    summary: "Delete an SSO connection",
    description: """
    Deletes an SSO connection. Members it created keep their accounts and can sign in another way (an owner can
    reset a password with `ket admin create --reset`); enforcement through it ends.
    """,
    permission: "members:admin",
    scope: :org,
    input: Input,
    output: Schemas,
    http: {:delete, "/api/v1/orgs/:org_id/sso/connections/:id"},
    risk: :destructive,
    sensitive: true,
    toolset: :projects,
    examples: [
      %{
        input: %{org_id: Schemas.org(), id: Schemas.conn_id()},
        output: Schemas.example(),
        note: "delete"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    org_id = opts[:target].org_id

    with {:ok, c} <- SSO.delete(org_id, input.id),
         do: {:ok, Schemas.render(c, Schemas.slug(org_id)), %{deleted: [false, true]}}
  end
end

defmodule Ket.Ops.SSOConnections.Test do
  @moduledoc "Op `sso_connections.test` (08 §9.3)."
  alias Ket.Accounts.SSO
  alias Ket.Ops.SSO.Schemas
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "SSOConnectionsTestInput",
      type: :object,
      properties: %{
        org_id: Schemas.org_id(),
        id: %Schema{type: :string, description: "`sso_` id"}
      },
      required: [:org_id, :id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex
    @nstr %Schema{type: :string, nullable: true}

    OpenApiSpex.schema(%{
      title: "SSOConnectionsTestOutput",
      type: :object,
      properties: %{
        ok: %Schema{type: :boolean},
        error: @nstr,
        issuer: @nstr,
        authorization_endpoint: @nstr,
        token_endpoint: @nstr,
        jwks_uri: @nstr
      }
    })
  end

  use Ket.Op,
    name: "sso_connections.test",
    summary: "Test an SSO connection",
    description: """
    Fetches the IdP's OpenID discovery document and checks it names the configured issuer and the authorization,
    token and JWKS endpoints. A sign-in through the connection is the full test.
    """,
    permission: "members:admin",
    scope: :org,
    input: Input,
    output: Output,
    http: {:post, "/api/v1/orgs/:org_id/sso/connections/:id/test"},
    risk: :egress,
    exposure: [:rest],
    toolset: :projects,
    examples: [
      %{
        input: %{org_id: Schemas.org(), id: Schemas.conn_id()},
        output: %{
          ok: true,
          error: nil,
          issuer: "https://acme.okta.com",
          authorization_endpoint: "https://acme.okta.com/oauth2/v1/authorize",
          token_endpoint: "https://acme.okta.com/oauth2/v1/token",
          jwks_uri: "https://acme.okta.com/oauth2/v1/keys"
        },
        note: "the IdP answers"
      }
    ]

  @impl true
  def run(_actor, input, opts), do: SSO.test(opts[:target].org_id, input.id)
end

defmodule Ket.Ops.VerifiedDomains.List do
  @moduledoc "Op `verified_domains.list` (08 §9.3)."
  alias Ket.Accounts.SSO
  alias Ket.Ops.SSO.{Domain, Schemas}
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "VerifiedDomainsListInput",
      type: :object,
      properties: %{org_id: Schemas.org_id()},
      required: [:org_id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "VerifiedDomainsListOutput",
      type: :object,
      properties: %{domains: %Schema{type: :array, items: Domain}}
    })
  end

  use Ket.Op,
    name: "verified_domains.list",
    summary: "List the org's email domains",
    description: """
    The email domains the org claims, by name, with their verification TXT record and state. A verified domain
    lets the login page find the org's SSO from an email, and lets SSO add existing Ket members with that domain.
    An org has at most 100 domains.
    """,
    permission: "members:read",
    scope: :org,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/orgs/:org_id/sso/domains"},
    risk: :read,
    toolset: :projects,
    examples: [
      %{
        input: %{org_id: Schemas.org()},
        output: %{domains: [Domain.example()]},
        note: "one verified"
      }
    ]

  @impl true
  def run(_actor, _input, opts),
    do:
      {:ok, %{domains: opts[:target].org_id |> SSO.list_domains() |> Enum.map(&Domain.render/1)}}
end

defmodule Ket.Ops.VerifiedDomains.Create do
  @moduledoc "Op `verified_domains.create` (08 §9.3)."
  alias Ket.Accounts.SSO
  alias Ket.Error
  alias Ket.Ops.SSO.{Domain, Schemas}
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "VerifiedDomainsCreateInput",
      type: :object,
      properties: %{org_id: Schemas.org_id(), domain: %Schema{type: :string, maxLength: 253}},
      required: [:org_id, :domain],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "verified_domains.create",
    summary: "Claim an email domain",
    description: """
    Claims an email domain for the org and answers the TXT record to publish on it
    (`ket-verification=<token>`); then call verified_domains.verify. A domain belongs to one org.
    """,
    permission: "members:admin",
    scope: :org,
    input: Input,
    output: Domain,
    http: {:post, "/api/v1/orgs/:org_id/sso/domains"},
    risk: :write,
    toolset: :projects,
    examples: [
      %{
        input: %{org_id: Schemas.org(), domain: "acme.com"},
        output: Domain.example(%{verified: false, verified_at: nil, checked_at: nil}),
        note: "claim acme.com"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    org_id = opts[:target].org_id

    if length(SSO.list_domains(org_id)) >= 100,
      do: {:error, Error.new(:invalid_input, "an org has at most 100 domains")},
      else: with({:ok, d} <- SSO.add_domain(org_id, input.domain), do: {:ok, Domain.render(d)})
  end
end

defmodule Ket.Ops.VerifiedDomains.Verify do
  @moduledoc "Op `verified_domains.verify` (08 §9.3)."
  alias Ket.Accounts.SSO
  alias Ket.Ops.SSO.{Domain, Schemas}
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "VerifiedDomainsVerifyInput",
      type: :object,
      properties: %{
        org_id: Schemas.org_id(),
        id: %Schema{type: :string, description: "`dom_` id"}
      },
      required: [:org_id, :id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "verified_domains.verify",
    summary: "Check a domain's TXT record",
    description: """
    Looks up the domain's DNS TXT records now and marks it verified when the `ket-verification=` record is there
    (`verified: false` when it is not, e.g. DNS has not propagated yet: try again later). A domain whose record was
    removed loses its verification on the next check.
    """,
    permission: "members:admin",
    scope: :org,
    input: Input,
    output: Domain,
    http: {:post, "/api/v1/orgs/:org_id/sso/domains/:id/verify"},
    risk: :egress,
    toolset: :projects,
    examples: [
      %{
        input: %{org_id: Schemas.org(), id: Schemas.dom_id()},
        output: Domain.example(),
        note: "found"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, d} <- SSO.verify_domain(opts[:target].org_id, input.id),
         do: {:ok, Domain.render(d), %{verified: [nil, d.verified_at != nil]}}
  end
end

defmodule Ket.Ops.VerifiedDomains.Delete do
  @moduledoc "Op `verified_domains.delete` (08 §9.3)."
  alias Ket.Accounts.SSO
  alias Ket.Ops.SSO.{Domain, Schemas}
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "VerifiedDomainsDeleteInput",
      type: :object,
      properties: %{
        org_id: Schemas.org_id(),
        id: %Schema{type: :string, description: "`dom_` id"}
      },
      required: [:org_id, :id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "verified_domains.delete",
    summary: "Release an email domain",
    description:
      "Removes the org's claim on a domain: the login page no longer finds the org's SSO from it.",
    permission: "members:admin",
    scope: :org,
    input: Input,
    output: Domain,
    http: {:delete, "/api/v1/orgs/:org_id/sso/domains/:id"},
    risk: :destructive,
    toolset: :projects,
    examples: [
      %{
        input: %{org_id: Schemas.org(), id: Schemas.dom_id()},
        output: Domain.example(),
        note: "release"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, d} <- SSO.delete_domain(opts[:target].org_id, input.id),
         do: {:ok, Domain.render(d), %{deleted: [false, true]}}
  end
end
