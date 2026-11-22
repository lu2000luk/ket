defmodule Ket.Ops.Feedback.Triage do
  @moduledoc "Op `feedback.triage` (06 §3.4): run AI triage of an environment's waiting feedback now."

  alias Ket.AI.Jobs.FeedbackTriage
  alias Ket.Feedback.Settings
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "FeedbackTriageInput",
      type: :object,
      properties: %{env_id: %Schema{type: :string, description: "Environment id (`env_...`)"}},
      required: [:env_id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "FeedbackTriageOutput",
      type: :object,
      properties: %{
        queued: %Schema{type: :boolean, description: "a triage job was queued"},
        ai_triage: %Schema{type: :boolean, description: "the env's ai_triage setting"}
      }
    })
  end

  use Ket.Op,
    name: "feedback.triage",
    summary: "Run AI feedback triage now",
    description: """
    Queues AI triage of the environment's feedback that has not been triaged yet, older rows included (the
    automatic sweep looks at the last 24 hours only). Needs the env's ai_triage setting on (feedback_settings.update;
    feedback text goes PII-redacted to your AI provider through the feedback_triage model alias, and the
    embeddings alias for clustering). Triage sets ai.category, ai.sentiment_value (one of the configured sentiment
    options), urgency, language and summary, marks spam and assigns clusters; at most ai_triage_daily_cap rows per
    day (default 2000), the rest stay untriaged.
    """,
    permission: "feedback:write",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:post, "/api/v1/environments/:env_id/feedback/triage"},
    risk: :egress,
    toolset: :feedback,
    idempotent: true,
    examples: [
      %{
        input: %{env_id: "env_01h455vb4pex5vsknk084sn02q"},
        output: %{queued: true, ai_triage: true},
        note: "triage the backlog after turning triage on"
      }
    ]

  @impl true
  def run(_actor, _input, opts) do
    env_id = opts[:target].env_id

    case Settings.for_env(env_id) do
      %{"ai_triage" => true} ->
        {:ok, _} = Oban.insert(FeedbackTriage.new(%{env_id: env_id}))
        {:ok, %{queued: true, ai_triage: true}, :unchanged}

      _ ->
        {:ok, %{queued: false, ai_triage: false}, :unchanged}
    end
  end
end
