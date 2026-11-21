defmodule Ket.Ops.ExportDestinations.Create do
  @moduledoc "Op `export_destinations.create` (02 §12.1, §15)."

  alias Ket.Ops.ExportDestinations.Destination
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "ExportDestinationsCreateInput",
      type: :object,
      properties:
        Destination.env_property()
        |> Map.merge(Destination.fields())
        |> Map.put(:start_at, %Schema{
          type: :string,
          format: :"date-time",
          description:
            "first window (backfill), at most 365 days back; default the current window"
        }),
      required: [:env_id, :kind, :url, :tables, :interval],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "export_destinations.create",
    summary: "Create a batch export",
    description: """
    Exports the environment's tables (events, users, sessions, user_properties_latest, feedback, ai_requests,
    crash_occurrences) every hour or day as zstd Parquet to an S3-compatible bucket (AWS S3, R2, GCS with HMAC
    keys, MinIO): <url>/<table>/dt=YYYY-MM-DD/hour=HH/<run_id>-0.parquet plus _manifest.json. Each window of
    received_at is exported once, 10 minutes after it ends. The url must be a public host unless the install allows
    private networks. Credentials are write-only.
    """,
    permission: "data:export",
    scope: :environment,
    input: Input,
    output: Destination,
    http: {:post, "/api/v1/environments/:env_id/export_destinations"},
    risk: :egress,
    toolset: :exports,
    undo: {:inverse, "export_destinations.delete"},
    sensitive_inputs: [:access_key_id, :secret_access_key],
    examples: [
      %{
        input: %{
          env_id: "env_01h455vb4pex5vsknk084sn02q",
          kind: "s3",
          url: "https://acme-analytics.s3.eu-west-1.amazonaws.com/ket",
          access_key_id: "AKIAEXAMPLE",
          secret_access_key: "wJalrXUtnFEMIEXAMPLEKEY",
          tables: ["events", "users"],
          interval: "hour"
        },
        output: %{
          id: "whk_01h455vb4pex5vsknk084sn02q",
          env_id: "env_01h455vb4pex5vsknk084sn02q",
          kind: "s3",
          url: "https://acme-analytics.s3.eu-west-1.amazonaws.com/ket",
          tables: ["events", "users"],
          interval: "hour",
          description: nil,
          enabled: true,
          next_window_at: "2026-03-01T11:00:00.000000Z",
          created_at: "2026-03-01T10:00:00.000Z",
          updated_at: "2026-03-01T10:00:00.000Z"
        },
        note: "hourly events and users to S3"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    attrs = Map.delete(Ket.Op.params(input), :env_id)

    with {:ok, d} <- Ket.Pipelines.create_destination(opts[:target], attrs) do
      {:ok, Destination.render(d), Destination.changes(nil, d, Map.keys(attrs))}
    end
  end
end
