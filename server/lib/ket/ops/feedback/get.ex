defmodule Ket.Ops.Feedback.Get do
  @moduledoc "Op `feedback.get` (06 §3.3, §7): one piece of feedback with its screenshot link."

  alias Ket.Feedback.Inbox
  alias Ket.Ops.Feedback.Item
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "FeedbackGetInput",
      type: :object,
      properties: %{
        env_id: %Schema{type: :string, description: "Environment id (`env_...`)"},
        id: %Schema{type: :string, description: "`fbk_` id"}
      },
      required: [:env_id, :id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "feedback.get",
    summary: "Read one piece of feedback",
    description: """
    Reads one feedback row: message, kind, source, the sentiment {value, label, score} frozen at submit time,
    rating, status, priority, category, tags, assignee, links (crash_id of the crash dialog, AI conversation,
    message and request, session), metadata, AI triage fields and, when a screenshot was attached, screenshot_url
    (a download link valid for 1 hour). email (decrypted), app_user_id and anonymous_id are null for callers
    without pii:read.
    """,
    permission: "feedback:read",
    scope: :environment,
    input: Input,
    output: Item,
    http: {:get, "/api/v1/environments/:env_id/feedback/:id"},
    risk: :read,
    toolset: :feedback,
    core: true,
    pii_output: true,
    examples: [
      %{
        input: %{env_id: "env_01h455vb4pex5vsknk084sn02q", id: "fbk_01h455vb4pex5vsknk084sn02q"},
        output:
          Item.example(%{
            screenshot_url: "https://ket.example.com/api/v1/objects/eyJrIjoiLi4uIn0.c2ln"
          }),
        note: "feedback with a screenshot"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    target = opts[:target]
    mask? = not Ket.Authz.can?(actor, "pii:read", target)

    with {:ok, e} <- Inbox.get(target.env_id, input.id),
         do: {:ok, Inbox.render(e, mask_pii: mask?, screenshot_url: true)}
  end
end
