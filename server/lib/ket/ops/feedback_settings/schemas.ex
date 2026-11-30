defmodule Ket.Ops.FeedbackSettings.Option do
  @moduledoc false
  require OpenApiSpex
  alias OpenApiSpex.Schema

  OpenApiSpex.schema(%{
    title: "SentimentOption",
    type: :object,
    properties: %{
      value: %Schema{
        type: :string,
        pattern: "^[a-z][a-z0-9_]{0,31}$",
        description: "stable key, stored"
      },
      label: %Schema{type: :string, minLength: 1, maxLength: 40},
      icon: %Schema{
        type: :string,
        maxLength: 16,
        nullable: true,
        description: "emoji or icon name"
      },
      score: %Schema{
        type: :number,
        minimum: 0,
        maximum: 1,
        description: "0 worst .. 1 best, unique"
      }
    },
    required: [:value, :label, :score]
  })
end

defmodule Ket.Ops.FeedbackSettings.Settings do
  @moduledoc false
  require OpenApiSpex
  alias Ket.Feedback.Settings, as: Stored
  alias Ket.Ops.FeedbackSettings.Option
  alias OpenApiSpex.Schema

  @fields %{
    sentiment_options: %Schema{type: :array, items: Option.schema(), nullable: true},
    kinds: %Schema{type: :array, items: %Schema{type: :string}, nullable: true},
    email_field: %Schema{type: :boolean, nullable: true},
    screenshots: %Schema{type: :boolean, nullable: true},
    consent_text: %Schema{type: :string, nullable: true},
    ai_triage: %Schema{type: :boolean, nullable: true},
    ai_triage_daily_cap: %Schema{type: :integer, minimum: 0, maximum: 1_000_000, nullable: true},
    cluster_threshold: %Schema{type: :number, minimum: 0.5, maximum: 0.99, nullable: true},
    survey_cooldown_days: %Schema{type: :integer, minimum: 0, maximum: 365, nullable: true},
    look: %Schema{
      type: :object,
      nullable: true,
      description:
        "the widgets' look (widget studio): colors derived from accent, background and contrast; code options win",
      properties: %{
        scheme: %Schema{type: :string, enum: ["light", "dark", "auto"]},
        accent: %Schema{type: :string, pattern: "^#[0-9a-fA-F]{6}$"},
        background: %Schema{type: :string, pattern: "^#[0-9a-fA-F]{6}$"},
        contrast: %Schema{type: :number, minimum: 0, maximum: 100},
        radius: %Schema{type: :number, minimum: 0, maximum: 32},
        font: %Schema{type: :string, maxLength: 200},
        z: %Schema{type: :integer, minimum: 0, maximum: 2_147_483_647},
        branding: %Schema{type: :boolean, description: "the \"Powered by Ket\" line"},
        vars: %Schema{
          type: :object,
          description: "CSS custom properties (--name: value)",
          additionalProperties: %Schema{type: :string, maxLength: 200}
        },
        trigger: %Schema{
          type: :object,
          properties: %{
            position: %Schema{
              type: :string,
              enum: ["bottom-right", "bottom-left", "top-right", "top-left"]
            },
            x: %Schema{type: :number, minimum: 0, maximum: 400},
            y: %Schema{type: :number, minimum: 0, maximum: 400},
            label: %Schema{type: :string, maxLength: 40, description: "\"\" = icon only"},
            icon: %Schema{type: :string, maxLength: 16},
            size: %Schema{type: :string, enum: ["sm", "md", "lg"]}
          },
          additionalProperties: false
        },
        strings: %Schema{
          type: :object,
          description: "widget texts by locale: locale → text key → text",
          additionalProperties: %Schema{type: :object}
        }
      },
      additionalProperties: false
    }
  }

  OpenApiSpex.schema(%{
    title: "FeedbackSettings",
    type: :object,
    properties: %{
      project_id: %Schema{type: :string},
      env_id: %Schema{type: :string, nullable: true, description: "set: the env override scope"},
      scope: %Schema{type: :string, enum: ["project", "env"]},
      stored: %Schema{
        type: :object,
        description: "what this scope sets (absent keys fall back)",
        properties: @fields
      },
      effective: %Schema{
        type: :object,
        description: "env override ?? project default ?? built-in",
        properties:
          Map.put(@fields, :version, %Schema{type: :string, description: "the widget config ETag"})
      },
      source: %Schema{
        type: :string,
        enum: ["env", "project", "builtin"],
        description: "where the effective sentiment_options come from"
      }
    }
  })

  @doc false
  def fields, do: @fields

  @doc false
  def view(project, env) do
    row = env || project
    e = Stored.effective(project, env)

    %{
      project_id: project.id,
      env_id: env && env.id,
      scope: if(env, do: "env", else: "project"),
      stored: keyed(Stored.stored(row.settings)),
      effective:
        e
        |> Map.take(Stored.keys())
        |> keyed()
        |> Map.put(:version, e["version"]),
      source: e["source"]
    }
  end

  @atoms Map.new(Map.keys(@fields), &{Atom.to_string(&1), &1})
  defp keyed(m), do: for({k, v} <- m, a = @atoms[k], into: %{}, do: {a, v})

  @doc false
  def example(over \\ %{}) do
    options = [
      %{value: "negative", label: "Negative", icon: "thumbs-down", score: 0.0},
      %{value: "neutral", label: "Neutral", icon: nil, score: 0.5},
      %{value: "positive", label: "Positive", icon: "thumbs-up", score: 1.0}
    ]

    Map.merge(
      %{
        project_id: "prj_01h455vb4pex5vsknk084sn02q",
        env_id: nil,
        scope: "project",
        stored: %{},
        effective: %{
          sentiment_options: options,
          kinds: ["bug", "idea", "praise", "question", "other"],
          email_field: true,
          screenshots: true,
          consent_text: nil,
          ai_triage: false,
          ai_triage_daily_cap: 2000,
          cluster_threshold: 0.82,
          survey_cooldown_days: 14,
          version: "kq3ZcB0bLw8e1m2X"
        },
        source: "builtin"
      },
      over
    )
  end
end
