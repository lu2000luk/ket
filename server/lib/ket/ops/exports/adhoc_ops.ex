defmodule Ket.Ops.Exports.GetAdhoc do
  @moduledoc "Op `exports.get_adhoc` (02 §12.2): one ad-hoc export."

  alias Ket.Ops.Exports.Adhoc

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "ExportsGetAdhocInput",
      type: :object,
      properties: Adhoc.id_input(),
      required: [:env_id, :id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "exports.get_adhoc",
    summary: "Get an ad-hoc export",
    description:
      "Reads one ad-hoc export (exports.create, or insights.export: its creator needs only insights:read): status, format, rows, bytes, the error, and when its file expires.",
    permission: "data:export",
    scope: :environment,
    input: Input,
    output: Adhoc,
    http: {:get, "/api/v1/environments/:env_id/adhoc_exports/:id"},
    risk: :read,
    toolset: :exports,
    examples: [
      %{
        input: %{env_id: "env_01h455vb4pex5vsknk084sn02q", id: "exr_01h455vb4pex5vsknk084sn02r"},
        output: Adhoc.example(),
        note: "poll"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, x} <- Ket.Pipelines.get_adhoc(opts[:target], input.id), do: {:ok, Adhoc.render(x)}
  end

  @impl true
  def self_service?(actor, input, target), do: Adhoc.own_file?(actor, input, target)
end

defmodule Ket.Ops.Exports.ListAdhoc do
  @moduledoc "Op `exports.list_adhoc` (02 §12.2): the environment's ad-hoc exports."

  alias Ket.Ops.ExportDestinations.Destination
  alias Ket.Ops.Exports.Adhoc
  alias Ket.Ops.Page
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "ExportsListAdhocInput",
      type: :object,
      properties: Map.merge(Destination.env_property(), Page.input()),
      required: [:env_id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "ExportsListAdhocOutput",
      type: :object,
      properties: %{exports: %Schema{type: :array, items: Adhoc}, next: Page.next()}
    })
  end

  use Ket.Op,
    name: "exports.list_adhoc",
    summary: "List ad-hoc exports",
    description:
      "The environment's ad-hoc exports (exports.create), newest first, paged with limit/after.",
    permission: "data:export",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/environments/:env_id/adhoc_exports"},
    risk: :read,
    toolset: :exports,
    examples: [
      %{
        input: %{env_id: "env_01h455vb4pex5vsknk084sn02q"},
        output: %{exports: [Adhoc.example()], next: nil},
        note: "recent"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, {xs, next}} <- Ket.Pipelines.page_adhoc(opts[:target], Page.opts(input)),
         do: {:ok, %{exports: Enum.map(xs, &Adhoc.render/1), next: next}}
  end
end

defmodule Ket.Ops.Exports.CancelAdhoc do
  @moduledoc "Op `exports.cancel_adhoc` (02 §12.2)."

  alias Ket.Ops.Exports.Adhoc

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "ExportsCancelAdhocInput",
      type: :object,
      properties: Adhoc.id_input(),
      required: [:env_id, :id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "exports.cancel_adhoc",
    summary: "Cancel an ad-hoc export",
    description:
      "Cancels a pending or running ad-hoc export; a running one has its ClickHouse query killed and writes no file.",
    permission: "data:export",
    scope: :environment,
    input: Input,
    output: Adhoc,
    http: {:post, "/api/v1/environments/:env_id/adhoc_exports/:id/cancel"},
    risk: :write,
    toolset: :exports,
    examples: [
      %{
        input: %{env_id: "env_01h455vb4pex5vsknk084sn02q", id: "exr_01h455vb4pex5vsknk084sn02r"},
        output: Adhoc.example(%{status: "cancelled", rows: nil, bytes: nil, expires_at: nil}),
        note: "cancel"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, x} <- Ket.Pipelines.cancel_adhoc(opts[:target], input.id),
         do: {:ok, Adhoc.render(x), %{status: [nil, x.status]}}
  end
end

defmodule Ket.Ops.Exports.Download do
  @moduledoc "Op `exports.download` (02 §12.2): a fresh download link for an ad-hoc export."

  alias Ket.Ops.Exports.Adhoc
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "ExportsDownloadInput",
      type: :object,
      properties: Adhoc.id_input(),
      required: [:env_id, :id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "ExportsDownloadOutput",
      type: :object,
      properties: %{
        url: %Schema{
          type: :string,
          description: "GET it without other credentials until expires_at"
        },
        expires_at: %Schema{type: :string, format: :"date-time"}
      }
    })
  end

  use Ket.Op,
    name: "exports.download",
    summary: "Get a download link for an ad-hoc export",
    description: """
    Returns a presigned link (valid 24 h, the link is the credential: share it carefully) to the file of a
    succeeded ad-hoc export. 409 while it is not succeeded, 410 once its file expired (7 days). The creator of an
    insights.export file needs only insights:read; an unmasked one (made with pii:read) needs pii:read.
    """,
    permission: "data:export",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/environments/:env_id/adhoc_exports/:id/download"},
    # the link is a bearer credential to the data: audited, approval for models (07 §3.9)
    risk: :egress,
    toolset: :exports,
    pii_output: true,
    examples: [
      %{
        input: %{env_id: "env_01h455vb4pex5vsknk084sn02q", id: "exr_01h455vb4pex5vsknk084sn02r"},
        output: %{
          url: "https://ket.example.com/api/v1/objects/eyJrIjoi.c2ln",
          expires_at: "2026-03-02T10:00:05.000Z"
        },
        note: "link"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    t = opts[:target]

    with :ok <- unmasked_ok(t, input.id, opts[:mask_pii]),
         do: Ket.Pipelines.adhoc_download(t, input.id)
  end

  # 15 §6.6: an insights.export file written without masking (its creator had pii:read) needs pii:read to download
  defp unmasked_ok(_t, _id, nil), do: :ok

  defp unmasked_ok(t, id, _mask) do
    case Ket.Pipelines.get_adhoc(t, id) do
      {:ok, %{source: %{"kind" => "insight_file"} = s}} ->
        if s["mask"] == nil, do: unmasked(), else: :ok

      _ ->
        :ok
    end
  end

  defp unmasked do
    {:error,
     Ket.Error.new(:forbidden, "this file is not masked: it needs pii:read", %{
       permission: "pii:read"
     })}
  end

  @impl true
  def self_service?(actor, input, target), do: Adhoc.own_file?(actor, input, target)
end
