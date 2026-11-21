defmodule Ket.Ops.Exports.Backfill do
  @moduledoc "Op `exports.backfill` (02 §12.1): queue a bounded range of past windows of a batch export."

  alias Ket.Ops.ExportDestinations.Destination
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "ExportsBackfillInput",
      type: :object,
      properties:
        Map.merge(Destination.id_input(), %{
          from: %Schema{
            type: :string,
            format: :"date-time",
            description: "range start (floored to the interval)"
          },
          to: %Schema{type: :string, format: :"date-time", description: "range end, exclusive"},
          rerun: %Schema{
            type: :boolean,
            description: "queue windows again that already ran (succeeded, failed or cancelled)"
          }
        }),
      required: [:env_id, :id, :from, :to],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "ExportsBackfillOutput",
      type: :object,
      properties: %{
        destination_id: %Schema{type: :string},
        created: %Schema{type: :integer, description: "new runs"},
        requeued: %Schema{type: :integer, description: "finished runs queued again (rerun)"},
        skipped: %Schema{type: :integer, description: "windows that already have a run"},
        window_start: %Schema{type: :string, format: :"date-time"},
        window_end: %Schema{type: :string, format: :"date-time"}
      }
    })
  end

  use Ket.Op,
    name: "exports.backfill",
    summary: "Backfill a batch export",
    description: """
    Queues the windows of [from, to) of a batch export as backfill runs (lower priority): at most 1000 windows
    per call, at most 365 days back, and only windows before the destination's next scheduled window (newer ones
    are the scheduler's). Windows that already have a run are skipped, unless rerun is true and that run has
    finished: then it runs again and overwrites its files. Track the runs with exports.list.
    """,
    permission: "data:export",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:post, "/api/v1/environments/:env_id/export_destinations/:id/backfill"},
    risk: :egress,
    toolset: :exports,
    long_running: true,
    examples: [
      %{
        input: %{
          env_id: "env_01h455vb4pex5vsknk084sn02q",
          id: "whk_01h455vb4pex5vsknk084sn02q",
          from: "2026-02-01T00:00:00Z",
          to: "2026-02-02T00:00:00Z"
        },
        output: %{
          destination_id: "whk_01h455vb4pex5vsknk084sn02q",
          created: 24,
          requeued: 0,
          skipped: 0,
          window_start: "2026-02-01T00:00:00.000000Z",
          window_end: "2026-02-02T00:00:00.000000Z"
        },
        note: "one day of hourly windows"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    attrs = %{from: input.from, to: input.to, rerun: input.rerun == true}

    with {:ok, r} <- Ket.Pipelines.backfill(opts[:target], input.id, attrs) do
      result = Map.put(r, :destination_id, input.id)
      {:ok, result, %{window_start: [nil, r.window_start], window_end: [nil, r.window_end]}}
    end
  end
end
