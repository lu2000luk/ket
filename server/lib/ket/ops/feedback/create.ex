defmodule Ket.Ops.Feedback.Create do
  @moduledoc "Op `feedback.create` (06 §3.1, R-3): submit feedback on behalf of a user from a server or script."

  alias Ket.Feedback.{Inbox, Ingest}
  alias Ket.Ops.Feedback.Item
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "FeedbackCreateInput",
      type: :object,
      properties: %{
        env_id: %Schema{type: :string, description: "Environment id (`env_...`)"},
        feedback_id: %Schema{
          type: :string,
          format: :uuid,
          description: "UUID for dedupe (default: new)"
        },
        message: %Schema{type: :string, maxLength: 10_000},
        kind: %Schema{
          type: :string,
          maxLength: 32,
          description: "a configured kind (default other)"
        },
        sentiment: %Schema{type: :string, maxLength: 32, description: "a configured option value"},
        rating: %Schema{type: :integer, minimum: 0, maximum: 10},
        rating_scale: %Schema{type: :integer, minimum: 2, maximum: 10},
        email: %Schema{type: :string, maxLength: 254},
        url: %Schema{type: :string, maxLength: 2048},
        app_user_id: %Schema{type: :string, maxLength: 200},
        anonymous_id: %Schema{type: :string, maxLength: 200},
        source: %Schema{
          type: :string,
          maxLength: 32,
          description: "feedback_source registry key (default api)"
        },
        crash_id: %Schema{type: :string, format: :uuid, description: "link to a crash event"},
        ai_conversation_id: %Schema{type: :string, description: "`cnv_` id"},
        ai_message_id: %Schema{type: :string, description: "`msg_` id"},
        metadata: %Schema{type: :object, additionalProperties: true, description: "at most 4 KiB"}
      },
      required: [:env_id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "feedback.create",
    summary: "Submit feedback for a user",
    description: """
    Stores one piece of feedback as if the user sent it, with the SDK path's validation: kind must be a configured
    kind, sentiment a configured option value (stored with its label and score as of now), rating within
    rating_scale (2..10, default 5), source a feedback-source registry key (default api; not estimated). The ids
    are treated as verified. A repeated feedback_id returns the stored row. Then the feedback.submitted hook, the
    $feedback event and the feedback.created webhook run as for SDK feedback.
    """,
    permission: "feedback:write",
    scope: :environment,
    input: Input,
    output: Item,
    http: {:post, "/api/v1/environments/:env_id/feedback"},
    risk: :write,
    toolset: :feedback,
    idempotent: true,
    sensitive_inputs: [:email, :message, :metadata, :app_user_id, :anonymous_id],
    examples: [
      %{
        input: %{
          env_id: "env_01h455vb4pex5vsknk084sn02q",
          message: "Coupon field does nothing",
          kind: "bug",
          sentiment: "negative",
          app_user_id: "u_123"
        },
        output: Item.example(%{source: "api", identity_verified: true, has_screenshot: false}),
        note: "a bug report from a support tool"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    target = opts[:target]
    p = Ket.Op.params(input)

    f = %{
      id: Ingest.uuid(p[:feedback_id]),
      message: p[:message],
      kind: p[:kind],
      sentiment: p[:sentiment],
      rating: p[:rating],
      rating_scale: p[:rating_scale],
      email: p[:email],
      url: p[:url],
      app_user_id: p[:app_user_id],
      anonymous_id: p[:anonymous_id],
      source: p[:source],
      crash_id: Ingest.uuid(p[:crash_id]),
      ai_conversation_id: id_or_nil(p[:ai_conversation_id], "cnv"),
      ai_message_id: id_or_nil(p[:ai_message_id], "msg"),
      metadata: p[:metadata] || %{}
    }

    with {:ok, %{id: id}} <- Ingest.create(target.env_id, f),
         {:ok, e} <- Inbox.get(target.env_id, id) do
      mask? = not Ket.Authz.can?(actor, "pii:read", target)
      {:ok, Inbox.render(e, mask_pii: mask?), %{id: [nil, id]}}
    end
  end

  defp id_or_nil(nil, _), do: nil

  defp id_or_nil(v, prefix) do
    if match?({:ok, _}, Ket.ID.decode(v, prefix)), do: v
  end
end
