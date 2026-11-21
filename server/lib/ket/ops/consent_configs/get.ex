defmodule Ket.Ops.ConsentConfigs.Get do
  @moduledoc "Op `consent_configs.get` (06 §7)."

  alias Ket.Ops.ConsentConfigs.Config
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "ConsentConfigsGetInput",
      type: :object,
      properties: %{env_id: %Schema{type: :string, description: "Environment id (`env_...`)"}},
      required: [:env_id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "consent_configs.get",
    summary: "Read an environment's consent config",
    description: """
    Reads how the edge enforces consent for an environment: the mode (auto by region, opt_in, opt_out or cookieless),
    the region map that auto uses (defaults plus the environment's overrides) and the enforcement (strict or
    trust_sdk).
    """,
    permission: "compliance:read",
    scope: :environment,
    input: Input,
    output: Ket.Ops.ConsentConfigs.Config,
    http: {:get, "/api/v1/environments/:env_id/consent-config"},
    risk: :read,
    toolset: :compliance,
    examples: [
      %{
        input: %{env_id: "env_01h455vb4pex5vsknk084sn02q"},
        output: %{
          env_id: "env_01h455vb4pex5vsknk084sn02q",
          mode: "auto",
          enforcement: "strict",
          region_overrides: %{},
          region_map: %{"FR" => "opt_in", "US-CA" => "opt_out", "*" => "opt_out"}
        },
        note: "read the config"
      }
    ]

  @impl true
  def run(_actor, _input, opts), do: {:ok, Config.view(opts[:target].env)}
end
