defmodule Ket.Ops.Dsr.Download do
  @moduledoc """
  Op `dsr.download` (06 §5.6.4, §7): a link to an access request's export. A sensitive read (audited); agents
  get it only with an explicit `pii:read` on the run.
  """

  alias Ket.Compliance.DSR
  alias Ket.Error
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "DsrDownloadInput",
      type: :object,
      properties: %{
        env_id: %Schema{type: :string, description: "Environment id (`env_...`)"},
        id: %Schema{type: :string, description: "`dsr_` id of an access request"}
      },
      required: [:env_id, :id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "DsrDownloadOutput",
      type: :object,
      properties: %{
        url: %Schema{type: :string, description: "the export zip, valid 15 minutes"},
        expires_at: %Schema{type: :string, format: :"date-time"}
      }
    })
  end

  use Ket.Op,
    name: "dsr.download",
    summary: "Download an access request's export",
    description: """
    Returns a link (valid 15 minutes) to the export zip of a completed access request: one zstd-compressed JSON
    lines file per store, the person's attachments and screenshots, a manifest with row counts and a field
    dictionary, and a README.html. Exports are deleted 7 days after they were built (not_found after that).
    Agents need an explicit pii:read on the run.
    """,
    permission: "data:export",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/environments/:env_id/dsr/:id/download"},
    risk: :read,
    toolset: :compliance,
    pii_output: true,
    audit_read: true,
    examples: [
      %{
        input: %{env_id: "env_01h455vb4pex5vsknk084sn02q", id: "dsr_01h455vb4pex5vsknk084sn02q"},
        output: %{
          url: "https://ket.example.com/api/v1/objects/eyJrIjoiLi4uIn0.c2ln",
          expires_at: "2026-11-21T10:15:00Z"
        },
        note: "the export of an access request"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    # 06 §7: a model reads user data only with an explicit pii:read (`mask_pii` is set without it)
    if actor.kind in [:agent, :mcp] and opts[:mask_pii] == true,
      do: {:error, Error.new(:forbidden, "dsr.download needs pii:read for agents")},
      else: DSR.download(opts[:target].env_id, input.id)
  end
end
