defmodule Ket.Ops.Connectors.Test do
  @moduledoc "Op `connectors.test` (03 §12.4, §18): connect once and record the status."

  alias Ket.Ops.Connectors.Connector
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "ConnectorsTestInput",
      type: :object,
      properties:
        Connector.env_property()
        |> Map.merge(Connector.id_property())
        |> Map.put(:timeout_ms, %Schema{type: :integer, minimum: 100, maximum: 30_000}),
      required: [:env_id, :id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "ConnectorsTestOutput",
      type: :object,
      properties: %{
        ok: %Schema{type: :boolean},
        status: %Schema{type: :string, enum: ["ok", "failing", "disabled"]},
        latency_ms: %Schema{type: :integer},
        error: %Schema{type: :string, nullable: true}
      }
    })
  end

  use Ket.Op,
    name: "connectors.test",
    summary: "Test an app-DB connector",
    description: """
    Connects once to the connector's target in this environment, outside the pool (Postgres: authenticated
    session; Redis: PING), with the egress guard and TLS of real calls, and records status ok or failing,
    latency and the error (never credentials). A failed test is still a successful call with ok false. A passing
    test also closes this node's circuit breaker.
    """,
    permission: "connectors:write",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:post, "/api/v1/environments/:env_id/connectors/:id/test"},
    # :read so the connect (network time) runs outside a write transaction; models still need an approval
    risk: :read,
    confirm: :always,
    toolset: :connectors,
    examples: [
      %{
        input: %{env_id: "env_01h455vb4pex5vsknk084sn02q", id: "main"},
        output: %{ok: true, status: "ok", latency_ms: 12, error: nil},
        note: "check credentials"
      }
    ]

  @impl true
  def run(_actor, input, opts),
    do: Ket.Connectors.test(opts[:target], input.id, input.timeout_ms || 5_000)
end
