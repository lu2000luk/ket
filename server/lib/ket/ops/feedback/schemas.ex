defmodule Ket.Ops.Feedback.Item do
  @moduledoc false
  require OpenApiSpex
  alias OpenApiSpex.Schema

  @id %Schema{type: :string, nullable: true}

  OpenApiSpex.schema(%{
    title: "Feedback",
    type: :object,
    properties: %{
      id: %Schema{type: :string, description: "`fbk_` id"},
      env_id: %Schema{type: :string},
      source: %Schema{type: :string, description: "feedback_source registry key"},
      kind: %Schema{type: :string},
      status: %Schema{type: :string, enum: ~w(new triaged in_progress closed spam)},
      priority: %Schema{type: :integer, nullable: true, description: "1..5"},
      category: %Schema{type: :string, nullable: true},
      tags: %Schema{type: :array, items: %Schema{type: :string}},
      assignee_member_id: @id,
      message: %Schema{type: :string, nullable: true},
      rating: %Schema{type: :integer, nullable: true},
      rating_scale: %Schema{type: :integer, nullable: true},
      sentiment: %Schema{
        type: :object,
        nullable: true,
        description: "the option chosen at submit time, frozen (06 §3.6)",
        properties: %{
          value: %Schema{type: :string},
          label: %Schema{type: :string},
          score: %Schema{type: :number}
        }
      },
      estimated_score: %Schema{
        type: :number,
        nullable: true,
        description: "source=estimated only: the satisfaction estimate 0..1"
      },
      email: %Schema{type: :string, nullable: true, description: "null without pii:read"},
      url: %Schema{type: :string, nullable: true},
      user_id: @id,
      app_user_id: %Schema{type: :string, nullable: true, description: "null without pii:read"},
      anonymous_id: %Schema{type: :string, nullable: true, description: "null without pii:read"},
      identity_verified: %Schema{type: :boolean},
      session_id: @id,
      crash_id: %Schema{type: :string, nullable: true, description: "the linked crash's event id"},
      issue_id: @id,
      event_id: @id,
      ai_conversation_id: @id,
      ai_message_id: @id,
      ai_request_id: @id,
      has_screenshot: %Schema{type: :boolean},
      screenshot_url: %Schema{
        type: :string,
        nullable: true,
        description: "feedback.get only: a 1 h download link"
      },
      metadata: %Schema{type: :object, additionalProperties: true},
      ai: %Schema{
        type: :object,
        description: "AI triage results (null until triaged)",
        properties: %{
          category: %Schema{type: :string, nullable: true},
          sentiment_value: %Schema{type: :string, nullable: true},
          sentiment_score: %Schema{type: :number, nullable: true},
          urgency: %Schema{type: :integer, nullable: true},
          summary: %Schema{type: :string, nullable: true},
          language: %Schema{type: :string, nullable: true}
        }
      },
      cluster_id: %Schema{type: :string, nullable: true, description: "`fcl_` id (AI clustering)"},
      survey_id: %Schema{
        type: :string,
        nullable: true,
        description: "`srv_` id of a survey response"
      },
      ai_triaged_at: %Schema{type: :string, format: :"date-time", nullable: true},
      inserted_at: %Schema{type: :string, format: :"date-time"},
      updated_at: %Schema{type: :string, format: :"date-time"}
    }
  })

  @doc false
  def example(over \\ %{}) do
    Map.merge(
      %{
        id: "fbk_01h455vb4pex5vsknk084sn02q",
        env_id: "env_01h455vb4pex5vsknk084sn02q",
        source: "widget",
        kind: "bug",
        status: "new",
        priority: nil,
        category: nil,
        tags: [],
        assignee_member_id: nil,
        message: "Coupon field does nothing",
        rating: nil,
        rating_scale: nil,
        sentiment: %{value: "negative", label: "Negative", score: 0.0},
        estimated_score: nil,
        email: nil,
        url: "https://app.example.com/checkout",
        user_id: "usr_01h455vb4pex5vsknk084sn02q",
        app_user_id: nil,
        anonymous_id: nil,
        identity_verified: false,
        session_id: nil,
        crash_id: nil,
        issue_id: nil,
        event_id: nil,
        ai_conversation_id: nil,
        ai_message_id: nil,
        ai_request_id: nil,
        has_screenshot: true,
        screenshot_url: nil,
        metadata: %{"plan" => "free"},
        ai: %{
          category: nil,
          sentiment_value: nil,
          sentiment_score: nil,
          urgency: nil,
          summary: nil,
          language: nil
        },
        cluster_id: nil,
        survey_id: nil,
        ai_triaged_at: nil,
        inserted_at: "2026-11-21T10:00:00.000000Z",
        updated_at: "2026-11-21T10:00:00.000000Z"
      },
      over
    )
  end
end

defmodule Ket.Ops.Feedback.Patch do
  @moduledoc false
  # the editable fields of feedback.update / feedback.bulk_update
  alias OpenApiSpex.Schema

  @doc false
  def properties,
    do: %{
      status: %Schema{type: :string, enum: ~w(new triaged in_progress closed spam)},
      assignee_member_id: %Schema{
        type: :string,
        nullable: true,
        description: "`mem_` id; null unassigns"
      },
      priority: %Schema{
        type: :integer,
        minimum: 1,
        maximum: 5,
        nullable: true,
        description: "1 (highest) .. 5"
      },
      category: %Schema{type: :string, maxLength: 64, nullable: true},
      tags: %Schema{
        type: :array,
        maxItems: 32,
        items: %Schema{type: :string, minLength: 1, maxLength: 64},
        description: "replaces the tags"
      }
    }

  @doc false
  def nullable, do: [:assignee_member_id, :priority, :category]
end
