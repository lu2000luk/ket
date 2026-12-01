defmodule Ket.Ops.Feedback.List do
  @moduledoc "Op `feedback.list` (06 §3.3, §7): an environment's feedback inbox."

  alias Ket.Error
  alias Ket.Feedback.Inbox
  alias Ket.Ops.Feedback.Item
  alias Ket.Ops.Page
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "FeedbackListInput",
      type: :object,
      properties:
        Map.merge(Page.input(), %{
          env_id: %Schema{type: :string, description: "Environment id (`env_...`)"},
          status: %Schema{type: :string, enum: ~w(new triaged in_progress closed spam)},
          source: %Schema{
            type: :string,
            maxLength: 32,
            description: "e.g. widget, api, crash_dialog, estimated"
          },
          kind: %Schema{type: :string, maxLength: 32},
          sentiment_value: %Schema{type: :string, maxLength: 32},
          crash_id: %Schema{type: :string, format: :uuid, description: "a crash's event id"},
          app_user_id: %Schema{type: :string, maxLength: 200},
          ai_conversation_id: %Schema{type: :string, description: "`cnv_` id"},
          ai_message_id: %Schema{type: :string, description: "`msg_` id"},
          assignee_member_id: %Schema{type: :string, description: "`mem_` id"},
          q: %Schema{
            type: :string,
            minLength: 1,
            maxLength: 200,
            description: "search: case-insensitive substring of the message or AI summary"
          },
          tag: %Schema{type: :string, maxLength: 64},
          category: %Schema{type: :string, maxLength: 64},
          ai_category: %Schema{type: :string, maxLength: 64},
          ai_sentiment_value: %Schema{type: :string, maxLength: 32},
          priority: %Schema{type: :integer, minimum: 1, maximum: 5},
          cluster_id: %Schema{type: :string, description: "`fcl_` id"},
          survey_id: %Schema{type: :string, description: "`srv_` id: that survey's responses"},
          include_test: %Schema{
            type: :boolean,
            description: "list test responses (surveys.submit_test) too; default false"
          },
          triaged: %Schema{
            type: :boolean,
            description: "AI triage done (true) or pending (false)"
          },
          since: %Schema{type: :string, format: :"date-time"},
          until: %Schema{type: :string, format: :"date-time"}
        }),
      required: [:env_id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "FeedbackListOutput",
      type: :object,
      properties: %{feedback: %Schema{type: :array, items: Item}, next: Page.next()}
    })
  end

  use Ket.Op,
    name: "feedback.list",
    summary: "List feedback",
    description: """
    Lists the environment's feedback, newest first (default 50, at most 200 per page; pass `next` as `after`).
    Filters (exact): status, source, kind, sentiment_value (the stored option value), crash_id (feedback from the
    crash report dialog of that crash), app_user_id, ai_conversation_id, ai_message_id, assignee_member_id,
    category, ai_category, ai_sentiment_value, priority, cluster_id, survey_id; q searches message and AI summary
    (case-insensitive substring), tag, triaged (AI triage done or pending), since/until (submit time).
    Satisfaction estimates (source=estimated, never what a user said) are left out unless source=estimated is
    asked for, test survey responses (metadata.test) unless include_test. Each row carries the frozen sentiment {value, label, score}, rating, message, status, priority,
    category, tags, links and has_screenshot; feedback.get adds a screenshot link. email, app_user_id and
    anonymous_id are null for callers without pii:read, who cannot filter by app_user_id either.
    """,
    permission: "feedback:read",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/environments/:env_id/feedback"},
    risk: :read,
    toolset: :feedback,
    core: true,
    pii_output: true,
    examples: [
      %{
        input: %{env_id: "env_01h455vb4pex5vsknk084sn02q", status: "new", limit: 1},
        output: %{
          feedback: [Item.example()],
          next: "WyJmYmtfMDFoNDU1dmI0cGV4NXZza25rMDg0c24wMnEiXQ"
        },
        note: "the newest untriaged feedback"
      }
    ]

  @filters [
    :status,
    :source,
    :kind,
    :sentiment_value,
    :crash_id,
    :app_user_id,
    :ai_conversation_id,
    :ai_message_id,
    :assignee_member_id,
    :category,
    :ai_category,
    :ai_sentiment_value,
    :priority,
    :cluster_id,
    :survey_id,
    :include_test,
    :q,
    :tag,
    :triaged,
    :since,
    :until,
    :limit,
    :after
  ]

  @impl true
  def run(actor, input, opts) do
    target = opts[:target]
    mask? = not Ket.Authz.can?(actor, "pii:read", target)
    filters = Map.take(Ket.Op.params(input), @filters)

    with :ok <- pii_filter(mask?, filters),
         {:ok, {rows, next}} <- Inbox.list(target.env_id, filters),
         do: {:ok, %{feedback: Enum.map(rows, &Inbox.render(&1, mask_pii: mask?)), next: next}}
  end

  # a filter by app_user_id would reveal whether a masked person has feedback
  defp pii_filter(true, %{app_user_id: v}) when not is_nil(v),
    do: {:error, Error.new(:forbidden, "filtering by app_user_id needs pii:read")}

  defp pii_filter(_mask?, _filters), do: :ok
end
