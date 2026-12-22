defmodule Ket.Ops.Attachments.Get do
  @moduledoc "Op `attachments.get` (06 §2.8, §2.13): a 5-minute download link for one crash attachment."

  alias Ket.Crashes.{Attachments, Occurrences}
  alias Ket.Error
  alias Ket.Ops.Insights.Query
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AttachmentsGetInput",
      type: :object,
      properties: %{
        env_id: %Schema{type: :string, description: "Environment id (`env_...`)"},
        crash_id: %Schema{type: :string, description: "the crash occurrence's event id (UUID)"},
        id: %Schema{type: :string, description: "the attachment id (`att_...`)"}
      },
      required: [:env_id, :crash_id, :id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AttachmentLink",
      type: :object,
      properties: %{
        id: %Schema{type: :string, description: "`att_` id"},
        name: %Schema{type: :string, description: "the file name the SDK sent"},
        content_type: %Schema{type: :string},
        attachment_type: %Schema{
          type: :string,
          description:
            "Sentry attachment type: event.attachment, event.minidump, event.view_hierarchy, ..."
        },
        size: %Schema{type: :integer, description: "bytes"},
        url: %Schema{
          type: :string,
          description: "download URL, no other auth needed until expires_at"
        },
        expires_at: %Schema{type: :string, format: :"date-time"}
      },
      required: [:id, :url, :expires_at]
    })
  end

  use Ket.Op,
    name: "attachments.get",
    summary: "Get a download link for a crash attachment",
    description: """
    Returns a download URL for one attachment of a crash occurrence (a file, minidump, view hierarchy or log
    the SDK sent with the crash), valid for 5 minutes and usable without other auth. The attachment list with
    ids is in crashes.get `payload.attachments` (entries with `stored: true` can be downloaded). Attachments are
    kept KET_CRASH_ATTACHMENT_RETENTION_DAYS (30 by default). Every call is audited as a sensitive read. Agents need an explicit pii:read grant, since
    attachments can hold end-user data.
    """,
    permission: "crashes:read",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/environments/:env_id/crashes/:crash_id/attachments/:id"},
    risk: :read,
    audit_read: true,
    toolset: :crashes,
    examples: [
      %{
        input: %{
          env_id: "env_01h455vb4pex5vsknk084sn02q",
          crash_id: "0193f1c2-5a2b-7c3d-8e4f-123456789abc",
          id: "att_01h455vb4pex5vsknk084sn02q"
        },
        output: %{
          id: "att_01h455vb4pex5vsknk084sn02q",
          name: "log.txt",
          content_type: "text/plain",
          attachment_type: "event.attachment",
          size: 1024,
          url: "https://ket.example.com/api/v1/objects/eyJr.c2ln",
          expires_at: "2026-11-20T10:05:00Z"
        },
        note: "a log file sent with the crash"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    target = opts[:target]

    # 06 §7: agents read attachments only with an explicit pii:read grant
    if Ket.Actor.model?(actor) and not Ket.Authz.can?(actor, "pii:read", target) do
      {:error, Error.new(:forbidden, "attachments.get needs pii:read for agents")}
    else
      conn = Keyword.take(opts, [:conn]) ++ [database: Query.database()]

      with {:ok, occ} <- Occurrences.get(target.env_id, input.crash_id, conn),
           do: Attachments.link(target, occ.payload, input.id)
    end
  end
end
