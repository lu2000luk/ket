defmodule Ket.Ops.Revenue.SourcesCreate do
  @moduledoc "Op `revenue_sources.create` (01 §1 revenue analytics, 02 §7.8)."

  alias Ket.Ops.Revenue.Source
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "RevenueSourcesCreateInput",
      type: :object,
      properties:
        Source.env_property()
        |> Map.merge(Source.fields())
        |> Map.put(:provider, %Schema{type: :string, enum: ["stripe", "app_store", "play"]}),
      required: [:env_id, :provider, :name],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "revenue_sources.create",
    summary: "Connect a revenue source",
    description: """
    Connects Stripe, the App Store or Google Play to the environment's revenue analytics. Register the returned
    `url` with the provider: Stripe webhook endpoint (pass its whsec_ signing secret as `secret`; an optional
    restricted `api_key` enables the backfill and dispute lookups), App Store Server Notifications V2 URL (config
    `bundle_id`, `environment`), or a Pub/Sub push subscription with authentication (config `package_name`,
    `audience`, `service_account_email`; `credentials` = a service account JSON key with Play Developer API access).
    Deliveries are verified (Stripe signature, Apple JWS chain, Google OIDC token), normalized to revenue events
    and imported. Secrets are never returned.
    """,
    permission: "pipelines:write",
    scope: :environment,
    input: Input,
    output: Source,
    http: {:post, "/api/v1/environments/:env_id/revenue-sources"},
    risk: :write,
    toolset: :revenue,
    undo: {:inverse, "revenue_sources.delete"},
    sensitive_inputs: [:secret, :api_key, :credentials],
    examples: [
      %{
        input: %{
          env_id: "env_01h455vb4pex5vsknk084sn02q",
          provider: "app_store",
          name: "ios",
          config: %{"bundle_id" => "com.example.app"}
        },
        output: %{
          id: "rev_01h455vb4pex5vsknk084sn02q",
          env_id: "env_01h455vb4pex5vsknk084sn02q",
          provider: "app_store",
          name: "ios",
          description: nil,
          enabled: true,
          config: %{"bundle_id" => "com.example.app"},
          url: "https://ket.example.com/revenue/rev_01h455vb4pex5vsknk084sn02q",
          has_secret: true,
          has_api_key: true,
          has_credentials: false,
          previous_secret_valid_until: nil,
          backfill_status: nil,
          backfill_error: nil,
          backfill_finished_at: nil,
          created_at: "2026-03-01T10:00:00.000Z",
          updated_at: "2026-03-01T10:00:00.000Z"
        },
        note: "App Store Server Notifications V2"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    attrs = input |> Ket.Op.params() |> Map.delete(:env_id)

    with {:ok, s} <- Ket.Revenue.create_source(opts[:target], attrs) do
      {:ok, Source.render(s),
       %{provider: [nil, s.provider], name: [nil, s.name], config: [nil, s.config]}}
    end
  end
end
