defmodule Ket.Ops.Surveys.Question do
  @moduledoc false
  require OpenApiSpex
  alias Ket.Ops.FeedbackSettings.Option
  alias OpenApiSpex.Schema

  OpenApiSpex.schema(%{
    title: "SurveyQuestion",
    type: :object,
    properties: %{
      id: %Schema{
        type: :string,
        pattern: "^[a-z][a-z0-9_]{0,31}$",
        description: "unique in the survey"
      },
      type: %Schema{
        type: :string,
        description:
          "nps (0..10), csat (1..5), ces (1..7), rating (1..scale), single_choice, multi_choice, open_text, or " <>
            "custom:<name> (a survey kit's custom input type)"
      },
      settings: %Schema{
        type: :object,
        additionalProperties: true,
        description:
          "custom types only: the question's settings (the kit's settings_schema), at most 8 KB"
      },
      value_schema: %Schema{
        description:
          "custom types only: the JSON Schema an answer must match (copied from the kit when left out)"
      },
      prompt: %Schema{type: :string, minLength: 1, maxLength: 500},
      required: %Schema{type: :boolean},
      scale: %Schema{
        type: :integer,
        minimum: 2,
        maximum: 10,
        description: "rating only (default 5)"
      },
      low_label: %Schema{type: :string, maxLength: 60},
      high_label: %Schema{type: :string, maxLength: 60},
      choices: %Schema{
        type: :array,
        description: "single_choice / multi_choice: 2..20",
        items: %Schema{
          type: :object,
          properties: %{
            value: %Schema{type: :string, pattern: "^[a-z][a-z0-9_]{0,31}$"},
            label: %Schema{type: :string, minLength: 1, maxLength: 100}
          },
          required: [:value, :label]
        }
      },
      sentiment_options: %Schema{
        type: :array,
        items: Option.schema(),
        description: "rating / csat only: overrides the env's sentiment options for this question"
      },
      other: %Schema{
        type: :boolean,
        description:
          ~s(choice questions: an "Other" choice, value "other"; its text is answered under "<id>.other")
      },
      none: %Schema{
        type: :boolean,
        description: ~s(multi_choice: an exclusive "None of these" choice, value "none")
      },
      display: %Schema{type: :string, enum: ~w(numbers stars), description: "rating only"},
      placeholder: %Schema{type: :string, maxLength: 100, description: "open_text only"},
      logic: %Schema{
        type: :array,
        maxItems: 10,
        description:
          "rules checked in order after this question; the first that holds jumps to goto (a later " <>
            "question id or end)",
        items: %Schema{
          type: :object,
          properties: %{
            if: %Schema{
              type: :string,
              enum: ~w(answered skipped eq neq lt lte gt gte is is_not),
              description:
                "answered/skipped: any type; eq..gte: a score; is/is_not: a choice value (multi: includes)"
            },
            value: %Schema{
              oneOf: [%Schema{type: :integer}, %Schema{type: :string}],
              description: "the score or choice value compared"
            },
            goto: %Schema{type: :string, description: "a later question id or end"}
          },
          required: [:if, :goto]
        }
      }
    },
    required: [:id, :type, :prompt]
  })
end

defmodule Ket.Ops.Surveys.State do
  @moduledoc false
  require OpenApiSpex
  alias OpenApiSpex.Schema

  OpenApiSpex.schema(%{
    title: "SurveyState",
    type: :object,
    properties: %{
      env_id: %Schema{type: :string},
      survey_id: %Schema{type: :string},
      status: %Schema{type: :string, enum: ~w(draft active paused completed)},
      targeting: %Schema{
        type: :object,
        properties: %{
          when: %Schema{
            type: :string,
            nullable: true,
            description: "KEX boolean (flag targeting)"
          },
          percentage: %Schema{type: :number, minimum: 0, maximum: 100}
        }
      },
      starts_at: %Schema{type: :string, format: :"date-time", nullable: true},
      ends_at: %Schema{type: :string, format: :"date-time", nullable: true},
      updated_at: %Schema{type: :string, format: :"date-time", nullable: true}
    }
  })

  @doc false
  def example(over \\ %{}),
    do:
      Map.merge(
        %{
          env_id: "env_01h455vb4pex5vsknk084sn02q",
          survey_id: "srv_01h455vb4pex5vsknk084sn02q",
          status: "active",
          targeting: %{"when" => ~s(user.props.plan == "pro"), "percentage" => 20},
          starts_at: nil,
          ends_at: nil,
          updated_at: "2026-11-21T10:00:00.000000Z"
        },
        over
      )
end

defmodule Ket.Ops.Surveys.Ui do
  @moduledoc false
  # a survey's UI Kit template and kit (19 §9.2, #376)
  alias OpenApiSpex.Schema

  @doc false
  def output,
    do: %Schema{
      type: :object,
      nullable: true,
      properties: %{
        template: %Schema{
          type: :string,
          nullable: true,
          description: "`uik_` id of a survey item"
        },
        kit: %Schema{type: :string, nullable: true, description: "`uik_` id of a survey_kit item"}
      },
      description:
        "the survey's UI Kit template and input kit; null: the environment's survey / survey_kit bindings"
    }

  @doc false
  def input,
    do: %Schema{
      type: :object,
      nullable: true,
      properties: %{
        template: %Schema{
          type: :string,
          nullable: true,
          description: "survey item: `uik_` id or repo path (ui/survey/<name>)"
        },
        kit: %Schema{
          type: :string,
          nullable: true,
          description: "survey_kit item: `uik_` id or repo path (ui/survey_kit/<name>)"
        }
      },
      additionalProperties: false,
      description: "the survey's UI Kit template and input kit (19 §9); null clears both"
    }
end

defmodule Ket.Ops.Surveys.Item do
  @moduledoc false
  require OpenApiSpex
  alias Ket.Ops.Surveys.{Question, State, Ui}
  alias OpenApiSpex.Schema

  OpenApiSpex.schema(%{
    title: "Survey",
    type: :object,
    properties: %{
      id: %Schema{type: :string, description: "`srv_` id"},
      project_id: %Schema{type: :string},
      key: %Schema{type: :string},
      name: %Schema{type: :string},
      description: %Schema{type: :string, nullable: true},
      type: %Schema{type: :string, nullable: true, description: "the first question's type"},
      questions: %Schema{type: :array, items: Question},
      ui: Ui.output(),
      external: %Schema{
        type: :object,
        nullable: true,
        additionalProperties: true,
        description:
          "the linked form (surveys.link_form): integration, platform, form_id, mapping, respondent, link_url, " <>
            "import status; null for a native survey"
      },
      archived: %Schema{type: :boolean},
      states: %Schema{
        type: :array,
        items: State,
        description: "surveys.get only: the state in each environment"
      },
      inserted_at: %Schema{type: :string, format: :"date-time"},
      updated_at: %Schema{type: :string, format: :"date-time"}
    }
  })

  @doc false
  def questions,
    do: [
      %{
        "id" => "nps",
        "type" => "nps",
        "prompt" => "How likely are you to recommend us to a friend?",
        "required" => true,
        "low_label" => "Not likely",
        "high_label" => "Very likely"
      },
      %{
        "id" => "why",
        "type" => "open_text",
        "prompt" => "What is the main reason for your score?",
        "required" => false
      }
    ]

  @doc false
  def example(over \\ %{}),
    do:
      Map.merge(
        %{
          id: "srv_01h455vb4pex5vsknk084sn02q",
          project_id: "prj_01h455vb4pex5vsknk084sn02q",
          key: "nps-q4",
          name: "NPS Q4",
          description: nil,
          type: "nps",
          questions: questions(),
          ui: nil,
          external: nil,
          archived: false,
          inserted_at: "2026-11-21T10:00:00.000000Z",
          updated_at: "2026-11-21T10:00:00.000000Z"
        },
        over
      )
end

defmodule Ket.Ops.Surveys.Ref do
  @moduledoc false
  require OpenApiSpex
  alias OpenApiSpex.Schema

  OpenApiSpex.schema(%{
    title: "SurveyRef",
    type: :object,
    properties: %{
      project_id: %Schema{type: :string, description: "Project id (`prj_...`)"},
      id: %Schema{type: :string, description: "`srv_` id or the survey key"}
    },
    required: [:project_id, :id],
    additionalProperties: false
  })
end

defmodule Ket.Ops.Surveys.Wire do
  @moduledoc false
  require OpenApiSpex
  alias Ket.Ops.Surveys.Question
  alias OpenApiSpex.Schema

  OpenApiSpex.schema(%{
    title: "SurveyDelivery",
    type: :object,
    description: "what SDKs get from /f/v1/evaluate include surveys",
    properties: %{
      id: %Schema{type: :string},
      key: %Schema{type: :string},
      name: %Schema{type: :string},
      description: %Schema{type: :string, nullable: true},
      questions: %Schema{type: :array, items: Question},
      kind: %Schema{
        type: :string,
        enum: ["external"],
        description:
          "set for a survey linked to a form platform: open `url` instead of rendering the questions"
      },
      url: %Schema{
        type: :string,
        description: "external surveys: the caller's per-user form link"
      },
      platform: %Schema{type: :string, description: "external surveys: the form platform kind"},
      feedback_config: %Schema{
        type: :object,
        additionalProperties: true,
        description: "the widget config (GET /i/v1/feedback/config)"
      }
    }
  })
end
