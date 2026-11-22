defmodule Ket.Ops.Revenue.SourcesUpdate do
  @moduledoc "Op `revenue_sources.update` (02 §7.8)."

  alias Ket.Ops.Revenue.Source

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "RevenueSourcesUpdateInput",
      type: :object,
      properties:
        Source.env_property() |> Map.merge(Source.id_property()) |> Map.merge(Source.fields()),
      required: [:env_id, :id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "revenue_sources.update",
    summary: "Update a revenue source",
    description: """
    Changes a revenue source's name, description, enabled flag, config, api_key or credentials; fields not passed
    are kept (config is replaced as a whole). A new Stripe `secret` rotates it: deliveries signed with the previous
    one are accepted for 24 h more. The provider cannot change. A disabled source answers 401 and drops queued
    deliveries.
    """,
    permission: "pipelines:write",
    scope: :environment,
    input: Input,
    output: Source,
    http: {:patch, "/api/v1/environments/:env_id/revenue-sources/:id"},
    risk: :write,
    toolset: :revenue,
    sensitive_inputs: [:secret, :api_key, :credentials],
    examples: [
      %{
        input: %{
          env_id: "env_01h455vb4pex5vsknk084sn02q",
          id: "rev_01h455vb4pex5vsknk084sn02q",
          enabled: false
        },
        output: %{
          id: "rev_01h455vb4pex5vsknk084sn02q",
          env_id: "env_01h455vb4pex5vsknk084sn02q",
          provider: "stripe",
          name: "stripe-main",
          description: nil,
          enabled: false,
          config: %{},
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
        note: "pause"
      }
    ]

  @secrets [:secret, :api_key, :credentials]

  @impl true
  # k is from the closed @secrets list
  # sobelow_skip ["DOS.BinToAtom"]
  def run(_actor, input, opts) do
    attrs = Map.drop(Ket.Op.params(input), [:id, :env_id])

    with {:ok, old} <- Ket.Revenue.get_source(opts[:target], input.id),
         {:ok, s} <- Ket.Revenue.update_source(opts[:target], input.id, attrs) do
      # secrets never reach the audit row: only that they changed
      changes =
        Source.changes(old, s, Map.keys(attrs) -- @secrets)
        |> Map.merge(
          for k <- @secrets,
              Map.has_key?(attrs, k),
              into: %{},
              do: {:"#{k}_changed", [false, true]}
        )

      {:ok, Source.render(s), changes}
    end
  end
end
