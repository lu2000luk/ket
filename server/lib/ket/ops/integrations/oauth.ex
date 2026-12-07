defmodule Ket.Ops.Integrations.OauthStart do
  @moduledoc "Op `integrations.oauth_start` (22 §9.2, R-41b)."
  alias Ket.Integrations.AdSpend
  alias Ket.Ops.Integrations.Schemas
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "IntegrationsOauthStartInput",
      type: :object,
      properties:
        Schemas.scope_properties()
        |> Map.merge(%{
          id: Schemas.id(),
          redirect_uri: %Schema{
            type: :string,
            maxLength: 2048,
            description: "where the vendor sends the owner back (registered in the owner's app)"
          }
        }),
      required: [:org_id, :id, :redirect_uri],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "IntegrationsOauthStartOutput",
      type: :object,
      properties: %{
        url: %Schema{type: :string, description: "the vendor's authorization page to open"},
        state: %Schema{
          type: :string,
          description: "signed, valid 15 minutes; pass it to integrations.oauth_finish"
        },
        integration_id: %Schema{type: :string}
      }
    })
  end

  use Ket.Op,
    name: "integrations.oauth_start",
    summary: "Start connecting an integration with OAuth",
    description: """
    For installs whose kind connects with the owner's own OAuth app (google_ads, meta_ads, linkedin_ads): the
    vendor's authorization URL for the install's client id, scopes and a signed state. Open it, approve, and the
    vendor redirects to redirect_uri with code and state; integrations.oauth_finish exchanges them for tokens
    stored in the vault. Set the app's client id and secret on the install first.
    """,
    permission: "integrations:write",
    scope: :org,
    input: Input,
    output: Output,
    http: {:post, "/api/v1/orgs/:org_id/integrations/:id/oauth/start"},
    risk: :read,
    toolset: :integrations,
    examples: [
      %{
        input: %{
          org_id: Schemas.ids().org_id,
          project_id: Schemas.ids().project_id,
          id: "meta-ads",
          redirect_uri: "https://ket.example.com/oauth/callback"
        },
        output: %{
          url:
            "https://www.facebook.com/v26.0/dialog/oauth?client_id=1234&redirect_uri=https%3A%2F%2Fket.example.com" <>
              "%2Foauth%2Fcallback&scope=ads_read&state=SFMyNTY",
          state: "SFMyNTY",
          integration_id: Schemas.ids().id
        },
        note: "connect Meta Ads"
      }
    ]

  @impl true
  def run(_actor, input, opts),
    do: AdSpend.oauth_start(opts[:target], input.id, input.redirect_uri)
end

defmodule Ket.Ops.Integrations.OauthFinish do
  @moduledoc "Op `integrations.oauth_finish` (22 §9.2, R-41b)."
  alias Ket.Integrations.AdSpend
  alias Ket.Ops.Integrations.Schemas
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "IntegrationsOauthFinishInput",
      type: :object,
      properties:
        Schemas.scope_properties()
        |> Map.merge(%{
          state: %Schema{
            type: :string,
            maxLength: 4096,
            description: "from integrations.oauth_start"
          },
          code: %Schema{
            type: :string,
            maxLength: 4096,
            description: "the vendor's authorization code"
          }
        }),
      required: [:org_id, :state, :code],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "IntegrationsOauthFinishOutput",
      type: :object,
      properties: %{
        integration_id: %Schema{type: :string},
        token_expires_at: %Schema{
          type: :string,
          nullable: true,
          description:
            "when the stored token lapses (Meta long-lived tokens; refreshed daily in their last 7 days)"
        }
      }
    })
  end

  use Ket.Op,
    name: "integrations.oauth_finish",
    summary: "Finish connecting an integration with OAuth",
    description: """
    Exchanges the authorization code the vendor returned (with the state of integrations.oauth_start) for tokens
    and stores them in the install's vault credentials: Google's refresh token, Meta's long-lived user token (the
    daily job renews it in its last 7 days), LinkedIn's access and refresh tokens. The install turns ok. Tokens
    are never returned.
    """,
    permission: "integrations:write",
    scope: :org,
    input: Input,
    output: Output,
    http: {:post, "/api/v1/orgs/:org_id/integrations/oauth/finish"},
    risk: :egress,
    sensitive_inputs: [:state, :code],
    toolset: :integrations,
    examples: [
      %{
        input: %{
          org_id: Schemas.ids().org_id,
          project_id: Schemas.ids().project_id,
          state: "SFMyNTY",
          code: "AQB..."
        },
        output: %{integration_id: Schemas.ids().id, token_expires_at: "2027-02-03T10:00:00Z"},
        note: "after the redirect"
      }
    ]

  @impl true
  # the vendor exchange runs outside the write transaction and stores the tokens itself
  def prepare(_actor, input, opts) do
    with {:ok, r} <- AdSpend.oauth_finish(opts[:target], input.state, input.code),
         do: {:ok, Keyword.put(opts, :oauth, r)}
  end

  @impl true
  def run(_actor, input, opts) do
    r =
      case opts[:oauth] do
        nil -> AdSpend.oauth_finish(opts[:target], input.state, input.code)
        r -> {:ok, r}
      end

    with {:ok, r} <- r, do: {:ok, r, %{credentials: [nil, "(oauth tokens)"]}}
  end
end
