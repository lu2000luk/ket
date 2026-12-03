defmodule Ket.Ops.Reports.Export do
  @moduledoc """
  Op `reports.export` (15 §6.8, #290): a report run as one file, from its frozen results (never re-querying), written
  within the call: `xlsx` (a sheet per tile plus Query), `csv` (a zip of per-tile CSVs), `svg` (the whole run as one
  image, the PNG's stand-in). `png` and `pdf` answer `unavailable` until the render worker has its PNG and PDF steps
  (plan 15 §6.3 as built). The file is an ad-hoc export row (`exr_`, source `report_file`, kept 7 days); one
  `read:reports.export` audit row per call. A caller without `pii:read` gets the PII-tagged values masked even when
  the run itself was not.
  """

  alias Ket.{Error, Pipelines, Storage}
  alias Ket.Insights.{ReportRun, Reports}
  alias Ket.Ops.Reports.{Files, Runner}
  alias OpenApiSpex.Schema

  @not_built ~w(png pdf)
  @ext %{"xlsx" => "xlsx", "csv" => "zip", "svg" => "svg"}
  @inline_max 8 * 1024 * 1024

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Reports.Report

    OpenApiSpex.schema(%{
      title: "ReportsExportInput",
      type: :object,
      properties: %{
        env_id: Report.env_schema(),
        id: Report.id_schema(),
        run_id: %Schema{
          type: :string,
          description: "`rpr_` id; default the latest run with frozen results"
        },
        format: %Schema{type: :string, enum: ["pdf", "png", "xlsx", "csv", "svg"]},
        theme: %Schema{type: :string, enum: ["light", "dark"]},
        inline: %Schema{
          type: :boolean,
          description: "also return the file as content_base64 (≤ 8 MiB)"
        }
      },
      required: [:env_id, :id, :format],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "ReportsExportOutput",
      type: :object,
      properties: %{
        status: %Schema{type: :string, enum: ["done"]},
        export_id: %Schema{
          type: :string,
          description: "`exr_` id (exports.get_adhoc, exports.download)"
        },
        run_id: %Schema{type: :string},
        name: %Schema{type: :string},
        content_type: %Schema{type: :string},
        tiles: %Schema{type: :integer, description: "tiles in the file"},
        rows: %Schema{type: :integer, nullable: true},
        bytes: %Schema{type: :integer},
        masked: %Schema{type: :boolean, description: "PII-tagged values are masked"},
        url: %Schema{type: :string, description: "signed download link, 24 h"},
        expires_at: %Schema{type: :string, format: :"date-time"},
        content_base64: %Schema{type: :string, description: "the file, with inline (≤ 8 MiB)"}
      },
      required: [
        :status,
        :export_id,
        :run_id,
        :name,
        :content_type,
        :tiles,
        :bytes,
        :masked,
        :url
      ]
    })
  end

  use Ket.Op,
    name: "reports.export",
    summary: "Export a report run as a file",
    description: """
    Exports a run of report `id` (`run_id`, default the latest run with frozen results) from its frozen results,
    never re-querying, as `format` xlsx (a sheet per tile plus a Query sheet), csv (a zip with one CSV per tile)
    or svg (the whole run as one image, at most 16384 px tall). pdf and png are not available on this server
    yet. Written within the call: returns the signed `url` (24 h) and the `exr_` id (exports.download);
    `inline: true` also returns `content_base64` (≤ 8 MiB). PII-tagged values are masked unless the caller holds
    pii:read and the run was frozen unmasked.
    """,
    permission: "insights:read",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:post, "/api/v1/environments/:env_id/reports/:id/export"},
    risk: :read,
    toolset: :insights,
    audit_read: true,
    pii_output: true,
    examples: [
      %{
        input: %{
          env_id: "env_01h455vb4pex5vsknk084sn02q",
          id: "rpt_01h455vb4pex5vsknk084sn02q",
          format: "xlsx"
        },
        output: %{
          status: "done",
          export_id: "exr_01h455vb4pex5vsknk084sn02r",
          run_id: "rpr_01h455vb4pex5vsknk084sn02q",
          name: "Weekly growth.xlsx",
          content_type: "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet",
          tiles: 4,
          rows: 31,
          bytes: 9_812,
          masked: false,
          url: "https://ket.example.com/api/v1/objects/eyJrIjoi.c2ln",
          expires_at: "2026-03-03T10:00:05.000Z"
        },
        note: "the latest run of a report as XLSX"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    t = opts[:target]

    with :ok <- check(input),
         {:ok, report} <- Reports.get(t.env_id, input.id),
         {:ok, run} <- pick(t.env_id, report, input.run_id),
         {:ok, doc} <- frozen(run),
         doc = Files.mask(doc, opts[:mask_pii] && Enum.sort(MapSet.to_list(opts[:mask_pii]))),
         ext = @ext[input.format],
         {:ok, file} <-
           Files.file(doc, ext, theme: input.theme, env_name: t.env && t.env.name),
         {:ok, x} <-
           Pipelines.record_adhoc(t, actor, %{
             source: %{"kind" => "report_file", "report_id" => report.id, "run_id" => run.id},
             format: String.to_existing_atom(ext),
             filename: Files.safe(report.name),
             body: file.body,
             rows: file.rows
           }),
         {:ok, link} <- Pipelines.adhoc_download(t, x.id) do
      out = %{
        status: "done",
        export_id: x.id,
        run_id: run.id,
        name: x.filename,
        content_type: Files.content_type(ext),
        tiles: file.tiles,
        rows: file.rows,
        bytes: x.bytes,
        masked: doc["masked"] == true,
        url: link.url,
        expires_at: link.expires_at
      }

      out = inline(out, x, input.inline == true)
      {:ok, out, changes(report, run, input.format, actor, out)}
    end
  end

  defp check(%{format: f}) when f in @not_built,
    do:
      {:error,
       Error.new(
         :unavailable,
         "#{f} exports need the render worker's image step, which this server does not have yet: use xlsx, csv or svg"
       )}

  defp check(_input), do: :ok

  defp pick(env_id, report, nil), do: ReportRun.latest_frozen(env_id, report.id)
  defp pick(env_id, report, run_id), do: ReportRun.get(env_id, report.id, run_id)

  defp frozen(run) do
    case Runner.frozen(run) do
      {:ok, %{} = doc} -> {:ok, doc}
      {:ok, nil} -> {:error, Error.new(:not_found, "this run has no frozen results")}
      e -> e
    end
  end

  defp inline(out, x, true) when x.bytes <= @inline_max do
    case Storage.get(x.storage_key) do
      {:ok, body} -> Map.put(out, :content_base64, Base.encode64(body))
      _ -> out
    end
  end

  defp inline(out, _x, _inline?), do: out

  defp changes(report, run, format, actor, out) do
    %{
      format: [nil, format],
      source: [nil, %{report_id: report.id, run_id: run.id}],
      export_id: [nil, out.export_id],
      tiles: [nil, out.tiles],
      rows: [nil, out.rows],
      bytes: [nil, out.bytes],
      masked: [nil, out.masked],
      outcome: [nil, out.status],
      surface: [nil, to_string(actor.via || actor.kind)]
    }
  end
end
