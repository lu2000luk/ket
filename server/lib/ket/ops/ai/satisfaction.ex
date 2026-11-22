defmodule Ket.Ops.AI.SatisfactionSchemas do
  @moduledoc false
  alias Ket.AI.Satisfaction
  alias OpenApiSpex.Schema

  @env "env_01h455vb4pex5vsknk084sn02q"
  @prj "prj_01h455vb4pex5vsknk084sn02q"
  @msg "msg_01h455vb4pex5vsknk084sn02q"
  @cnv "cnv_01h455vb4pex5vsknk084sn02q"
  @stm "stm_01h455vb4pex5vsknk084sn02q"
  @ts "2026-03-01T10:00:00.000Z"

  def ids,
    do: %{env_id: @env, project_id: @prj, message_id: @msg, conversation_id: @cnv, model: @stm}

  def ts, do: @ts

  def env, do: %Schema{type: :string, description: "Environment id (`env_...`)"}
  def project, do: %Schema{type: :string, description: "Project id (`prj_...`)"}
  def numbers, do: %Schema{type: :object, additionalProperties: %Schema{type: :number}}

  def metrics,
    do: %Schema{
      type: :object,
      nullable: true,
      additionalProperties: true,
      description:
        "holdout metrics: n, positives, auc, brier, ece, spearman, coverage, negative_precision (nulls when undefined)"
    }

  def example_metrics,
    do: %{
      "n" => 812,
      "positives" => 590,
      "auc" => 0.83,
      "brier" => 0.14,
      "ece" => 0.03,
      "spearman" => 0.52,
      "coverage" => 0.41,
      "negative_precision" => 0.78
    }

  def estimate(extra \\ %{}),
    do:
      Map.merge(
        %{
          message_id: @msg,
          conversation_id: @cnv,
          user_id: nil,
          alias_id: nil,
          upstream_model: "gpt-4o-mini",
          stage: "final",
          model_version: "heuristic-1",
          score: 0.18,
          predicted_value: "negative",
          predicted_rating: 2,
          confidence: 0.62,
          top_factors: %{"regenerate" => -2.0, "copy" => 1.2},
          signals: %{"regenerate" => 1, "copy" => 1},
          explicit_rating: nil,
          label: nil,
          judge: 0,
          updates: 0,
          message_at: @ts,
          estimated_at: @ts
        },
        extra
      )

  @doc false
  def view(r),
    do: %{
      message_id: r.message_id,
      conversation_id: r.conversation_id,
      user_id: r.user_id,
      alias_id: r.alias_id,
      upstream_model: r.upstream_model,
      stage: r.stage,
      model_version: r.model_version,
      score: r.score,
      predicted_value: r.predicted_value,
      predicted_rating: r.predicted_rating,
      confidence: r.confidence,
      top_factors: r.top_factors,
      signals: r.features |> Satisfaction.inputs() |> Map.reject(fn {_, v} -> v == 0 end),
      explicit_rating: r.explicit_rating,
      label: r.label,
      judge: r.judge,
      updates: r.updates,
      message_at: iso(r.msg_ts),
      estimated_at: iso(r.ts)
    }

  defp iso(ms), do: ms |> DateTime.from_unix!(:millisecond) |> DateTime.to_iso8601()

  @doc false
  def model_view(m),
    do: %{
      id: m.id,
      kind: m.kind,
      promoted: m.promoted,
      gate: m.metrics["gate"],
      metrics: m.metrics |> Map.drop(["history", "compared_metrics", "gate"]) |> nil_if_empty(),
      compared_metrics: m.metrics["compared_metrics"],
      history: m.metrics["history"] || [],
      inserted_at: DateTime.to_iso8601(m.inserted_at)
    }

  defp nil_if_empty(m) when m == %{}, do: nil
  defp nil_if_empty(m), do: m

  def settings_view(env_id, s),
    do: %{
      env_id: env_id,
      enabled: s["enabled"],
      judge_sample: s["judge_sample"],
      confidence_threshold: s["confidence_threshold"]
    }
end

defmodule Ket.Ops.AI.SatisfactionEstimate do
  @moduledoc false
  require OpenApiSpex
  alias Ket.Ops.AI.SatisfactionSchemas, as: S
  alias OpenApiSpex.Schema

  OpenApiSpex.schema(%{
    title: "AiSatisfactionEstimate",
    type: :object,
    description: "the satisfaction estimate of one assistant message (04 §13.3)",
    properties: %{
      message_id: %Schema{
        type: :string,
        description: "`msg_` id (the ket-message-id response header)"
      },
      conversation_id: %Schema{type: :string, nullable: true, description: "`cnv_` id"},
      user_id: %Schema{type: :string, nullable: true, description: "`usr_` id"},
      alias_id: %Schema{
        type: :string,
        nullable: true,
        description: "`mdl_` id of the serving alias"
      },
      upstream_model: %Schema{type: :string},
      stage: %Schema{type: :string, enum: ["provisional", "final", "updated"]},
      model_version: %Schema{
        type: :string,
        description: "`heuristic-1` or the learned `stm_` version"
      },
      score: %Schema{type: :number, description: "P(positive feedback), 0..1"},
      predicted_value: %Schema{
        type: :string,
        nullable: true,
        description: "the configured sentiment option nearest the score (06 §3.6)"
      },
      predicted_rating: %Schema{
        type: :integer,
        description: "legacy 1..5 view: round(1 + 4 × score)"
      },
      confidence: %Schema{type: :number, description: "0..1"},
      top_factors: S.numbers(),
      signals: %Schema{
        type: :object,
        additionalProperties: %Schema{type: :number},
        description: "the model inputs present (copy, regenerate, rephrase, judge, ...)"
      },
      explicit_rating: %Schema{
        type: :integer,
        nullable: true,
        description: "the user's own feedback as 1..5, when given"
      },
      label: %Schema{
        type: :number,
        nullable: true,
        description: "the training label 0..1 (explicit, or the judge's weak label)"
      },
      judge: %Schema{
        type: :integer,
        description: "LLM judge satisfaction 1..5, 0 when not judged"
      },
      updates: %Schema{type: :integer, description: "late re-estimates (at most 3)"},
      message_at: %Schema{type: :string, format: :"date-time"},
      estimated_at: %Schema{type: :string, format: :"date-time"}
    }
  })
end

defmodule Ket.Ops.AI.Satisfaction.GetEstimates do
  @moduledoc "Op `ai_satisfaction.get_estimates` (04 §13.2, §18.1; secret key or member only, OD-60)."
  alias Ket.AI.Satisfaction.Store
  alias Ket.Ops.AI.SatisfactionEstimate
  alias Ket.Ops.AI.SatisfactionSchemas, as: S
  alias Ket.Ops.Page
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AiSatisfactionGetEstimatesInput",
      type: :object,
      properties:
        Map.merge(
          %{
            env_id: S.env(),
            message_ids: %Schema{
              type: :array,
              items: %Schema{type: :string, maxLength: 64},
              maxItems: 200,
              description: "only these messages (`msg_` ids)"
            },
            conversation_id: %Schema{
              type: :string,
              maxLength: 64,
              description: "only this conversation"
            },
            stage: %Schema{type: :string, enum: ["provisional", "final", "updated"]},
            from: %Schema{
              type: :string,
              format: :"date-time",
              description: "message time, inclusive"
            },
            to: %Schema{
              type: :string,
              format: :"date-time",
              description: "message time, exclusive"
            }
          },
          Page.input()
        ),
      required: [:env_id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AiSatisfactionGetEstimatesOutput",
      type: :object,
      properties: %{
        estimates: %Schema{type: :array, items: SatisfactionEstimate},
        next: Page.next()
      }
    })
  end

  use Ket.Op,
    name: "ai_satisfaction.get_estimates",
    summary: "Get AI satisfaction estimates",
    description: """
    Satisfaction estimates of assistant messages (04 §13.3): score (P(positive feedback)), the configured
    sentiment option it maps to (predicted_value), a 1..5 rating view, confidence, top factors and stage
    (provisional at the response, final when the window closes, updated on late signals). An app backend reads
    them with its secret key and passes {predictedValue, predictedRating, confidence} to the <AIFeedback> widget;
    publishable and virtual keys never get them. Filter by message_ids (the ket-message-id headers),
    conversation_id, stage or message time. Paged by `limit` and `after` (message id order).
    """,
    permission: "ai:read",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/environments/:env_id/ai/satisfaction/estimates"},
    risk: :read,
    toolset: :ai,
    examples: [
      %{
        input: %{env_id: S.ids().env_id, message_ids: [S.ids().message_id]},
        output: %{estimates: [S.estimate()], next: nil},
        note: "the widget's prediction for one message"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    f = %{
      message_ids: input.message_ids,
      conversation_id: input.conversation_id,
      stage: input.stage,
      from: input.from,
      to: input.to,
      limit: input.limit || 50,
      after: input.after
    }

    with {:ok, {rows, next}} <-
           Store.list(
             opts[:target].env_id,
             f,
             Keyword.take(opts, [:conn, :database])
           ),
         do: {:ok, %{estimates: Enum.map(rows, &S.view/1), next: next}}
  end
end

defmodule Ket.Ops.AI.Satisfaction.Summary do
  @moduledoc "Op `ai_satisfaction.summary` (04 §13.5; 07's `ai.satisfaction_summary`)."
  alias Ket.AI.Satisfaction.Settings
  alias Ket.AI.Satisfaction.Store
  alias Ket.Ops.AI.SatisfactionSchemas, as: S
  alias OpenApiSpex.Schema

  @day_ms 86_400_000

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AiSatisfactionSummaryInput",
      type: :object,
      properties: %{
        env_id: S.env(),
        from: %Schema{
          type: :string,
          format: :"date-time",
          description: "default 7 days before `to`"
        },
        to: %Schema{type: :string, format: :"date-time", description: "exclusive; default now"},
        group_by: %Schema{
          type: :string,
          enum: ["none", "alias", "model", "day", "stage", "model_version"],
          description: "default none"
        }
      },
      required: [:env_id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AiSatisfactionSummaryOutput",
      type: :object,
      properties: %{
        from: %Schema{type: :string, format: :"date-time"},
        to: %Schema{type: :string, format: :"date-time"},
        groups: %Schema{
          type: :array,
          items: %Schema{
            type: :object,
            properties: %{
              key: %Schema{
                type: :string,
                nullable: true,
                description: "the group (alias `mdl_` id, model, day, ...)"
              },
              messages: %Schema{type: :integer},
              mean_score: %Schema{type: :number, nullable: true},
              labelled: %Schema{
                type: :integer,
                description: "messages with explicit or judge labels"
              },
              mean_label: %Schema{type: :number, nullable: true},
              predicted_ratings: %Schema{
                type: :array,
                items: %Schema{type: :integer},
                description: "counts of predicted rating 1..5"
              },
              copy_rate: %Schema{type: :number},
              regenerate_rate: %Schema{type: :number},
              abandon_rate: %Schema{type: :number},
              coverage: %Schema{
                type: :number,
                description: "share with confidence ≥ the env threshold"
              }
            }
          }
        },
        worst_conversations: %Schema{
          type: :array,
          items: %Schema{
            type: :object,
            properties: %{
              conversation_id: %Schema{type: :string},
              mean_score: %Schema{type: :number, nullable: true},
              messages: %Schema{type: :integer}
            }
          }
        }
      }
    })
  end

  use Ket.Op,
    name: "ai_satisfaction.summary",
    summary: "Summarize AI satisfaction",
    description: """
    Aggregates the environment's satisfaction estimates over a message-time range (default the last 7 days, at most
    400): per group (none, alias, model, day, stage or model_version) the message count, mean score, labelled
    messages and their mean label, the predicted 1..5 rating distribution, the signal funnel (copy, regenerate and
    abandon rates) and coverage at the confidence threshold; plus the 10 conversations with the lowest mean score.
    """,
    permission: "ai:read",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/environments/:env_id/ai/satisfaction/summary"},
    risk: :read,
    toolset: :ai,
    examples: [
      %{
        input: %{env_id: S.ids().env_id, group_by: "model"},
        output: %{
          from: "2026-02-22T10:00:00.000Z",
          to: S.ts(),
          groups: [
            %{
              key: "gpt-4o-mini",
              messages: 1200,
              mean_score: 0.71,
              labelled: 80,
              mean_label: 0.66,
              predicted_ratings: [40, 120, 300, 500, 240],
              copy_rate: 0.22,
              regenerate_rate: 0.06,
              abandon_rate: 0.11,
              coverage: 0.35
            }
          ],
          worst_conversations: [
            %{conversation_id: S.ids().conversation_id, mean_score: 0.12, messages: 6}
          ]
        },
        note: "satisfaction by model this week"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    to = input.to || DateTime.utc_now()
    from = input.from || DateTime.add(to, -7 * @day_ms, :millisecond)
    env_id = opts[:target].env_id

    if DateTime.compare(from, to) != :lt or DateTime.diff(to, from, :day) > 400 do
      {:error, Ket.Error.new(:invalid_input, "the range must be positive and at most 400 days")}
    else
      thr = Settings.get(env_id)["confidence_threshold"]
      ch = Keyword.take(opts, [:conn, :database]) ++ [threshold: thr]

      with {:ok, s} <-
             Store.summary(env_id, from, to, input.group_by || "none", ch),
           do:
             {:ok, Map.merge(s, %{from: DateTime.to_iso8601(from), to: DateTime.to_iso8601(to)})}
    end
  end
end

defmodule Ket.Ops.AI.SatisfactionSettings do
  @moduledoc false
  require OpenApiSpex
  alias OpenApiSpex.Schema

  OpenApiSpex.schema(%{
    title: "AiSatisfactionSettings",
    type: :object,
    properties: %{
      env_id: %Schema{type: :string},
      enabled: %Schema{type: :boolean, description: "estimates are written (default true)"},
      judge_sample: %Schema{
        type: :number,
        description: "share of follow-ups sent to the ket.judge alias (default 0: off, OD-60)"
      },
      confidence_threshold: %Schema{
        type: :number,
        description: "estimates at or above it count as covered (default 0.7)"
      }
    }
  })
end

defmodule Ket.Ops.AI.Satisfaction.GetSettings do
  @moduledoc "Op `ai_satisfaction.get_settings` (04 §13.3)."
  alias Ket.AI.Satisfaction.Settings
  alias Ket.Ops.AI.SatisfactionSchemas, as: S
  alias Ket.Ops.AI.SatisfactionSettings

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AiSatisfactionGetSettingsInput",
      type: :object,
      properties: %{env_id: S.env()},
      required: [:env_id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "ai_satisfaction.get_settings",
    summary: "Get AI satisfaction settings",
    description: """
    The environment's satisfaction settings (04 §13.3): enabled, judge_sample (the share of follow-ups whose
    previous exchange is rated by the ket.judge alias; 0 = off) and confidence_threshold.
    """,
    permission: "ai:read",
    scope: :environment,
    input: Input,
    output: SatisfactionSettings,
    http: {:get, "/api/v1/environments/:env_id/ai/satisfaction/settings"},
    risk: :read,
    toolset: :ai,
    examples: [
      %{
        input: %{env_id: S.ids().env_id},
        output: S.settings_view(S.ids().env_id, Settings.defaults()),
        note: "defaults"
      }
    ]

  @impl true
  def run(_actor, _input, opts) do
    env = opts[:target].env
    {:ok, S.settings_view(env.id, Settings.effective(env.settings))}
  end
end

defmodule Ket.Ops.AI.Satisfaction.UpdateSettings do
  @moduledoc "Op `ai_satisfaction.update_settings` (04 §13.3; turning the judge on is an admin's call, OD-60)."
  alias Ket.AI.Satisfaction.Settings
  alias Ket.Ops.AI.SatisfactionSchemas, as: S
  alias Ket.Ops.AI.SatisfactionSettings
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AiSatisfactionUpdateSettingsInput",
      type: :object,
      properties: %{
        env_id: S.env(),
        enabled: %Schema{type: :boolean},
        judge_sample: %Schema{type: :number, minimum: 0, maximum: 1},
        confidence_threshold: %Schema{type: :number, minimum: 0, maximum: 1}
      },
      required: [:env_id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "ai_satisfaction.update_settings",
    summary: "Change AI satisfaction settings",
    description: """
    Changes the environment's satisfaction settings; omitted fields are kept. judge_sample > 0 sends a sample of
    end-user exchanges (the prompt, the answer and the next user message) to the ket.judge alias, so it needs
    ai:admin; requests whose log mode is none or metadata are never judged. enabled: false stops new estimates.
    Applies within 30 seconds on every node.
    """,
    permission: "ai:admin",
    scope: :environment,
    input: Input,
    output: SatisfactionSettings,
    http: {:patch, "/api/v1/environments/:env_id/ai/satisfaction/settings"},
    risk: :write,
    toolset: :ai,
    confirm: :production,
    idempotent: true,
    examples: [
      %{
        input: %{env_id: S.ids().env_id, judge_sample: 0.05},
        output:
          S.settings_view(
            S.ids().env_id,
            Map.put(Settings.defaults(), "judge_sample", 0.05)
          ),
        note: "judge 5 % of follow-ups"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    changes =
      input
      |> Ket.Op.params()
      |> Map.take([:enabled, :judge_sample, :confidence_threshold])
      |> Map.new(fn {k, v} -> {Atom.to_string(k), if(is_number(v), do: v / 1, else: v)} end)

    with {:ok, env, old, new} <- Settings.update(opts[:target].env, changes),
         do: {:ok, S.settings_view(env.id, new), %{ai_satisfaction: [old, new]}}
  end
end

defmodule Ket.Ops.AI.SatisfactionModelStatus do
  @moduledoc false
  require OpenApiSpex
  alias Ket.Ops.AI.SatisfactionSchemas, as: S
  alias OpenApiSpex.Schema

  @version %Schema{
    type: :object,
    properties: %{
      id: %Schema{type: :string, description: "`stm_` id"},
      kind: %Schema{type: :string, enum: ["logistic", "heuristic"]},
      promoted: %Schema{type: :boolean},
      gate: %Schema{
        type: :string,
        nullable: true,
        description: "promoted, holdout_too_small, ece_above_0.05 or auc_below_current"
      },
      metrics: S.metrics(),
      compared_metrics: S.metrics(),
      history: %Schema{type: :array, items: %Schema{type: :object, additionalProperties: true}},
      inserted_at: %Schema{type: :string, format: :"date-time"}
    }
  }

  def version, do: @version

  OpenApiSpex.schema(%{
    title: "AiSatisfactionModelStatus",
    type: :object,
    properties: %{
      project_id: %Schema{type: :string},
      current_version: %Schema{
        type: :string,
        description: "`heuristic-1` or the promoted `stm_` id"
      },
      bias: %Schema{type: :number},
      weights: S.numbers(),
      versions: %Schema{type: :array, items: @version, description: "newest first, at most 10"}
    }
  })
end

defmodule Ket.Ops.AI.Satisfaction.ModelStatus do
  @moduledoc "Op `ai_satisfaction.model_status` (04 §13.3, §13.4)."
  alias Ket.AI.Satisfaction.Learn
  alias Ket.Ops.AI.SatisfactionModelStatus
  alias Ket.Ops.AI.SatisfactionSchemas, as: S

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AiSatisfactionModelStatusInput",
      type: :object,
      properties: %{project_id: S.project()},
      required: [:project_id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "ai_satisfaction.model_status",
    summary: "Get the AI satisfaction model status",
    description: """
    The project's satisfaction model: the version in use (heuristic-1 until a learned version passes the promotion
    gate: holdout AUC ≥ the current version's − 0.01 and ECE ≤ 0.05), its weights, and the last 10 versions with
    their holdout metrics, gate verdict and nightly evaluation history (AUC over time, coverage). A project trains
    once it has 500 labels (explicit thumbs, ratings or sentiments) with 50 per class in the last 90 days.
    """,
    permission: "ai:read",
    scope: :project,
    input: Input,
    output: SatisfactionModelStatus,
    http: {:get, "/api/v1/projects/:project_id/ai/satisfaction/model"},
    risk: :read,
    toolset: :ai,
    examples: [
      %{
        input: %{project_id: S.ids().project_id},
        output: %{
          project_id: S.ids().project_id,
          current_version: S.ids().model,
          bias: 0.9,
          weights: %{"copy" => 1.1, "regenerate" => -1.8},
          versions: [
            %{
              id: S.ids().model,
              kind: "logistic",
              promoted: true,
              gate: "promoted",
              metrics: S.example_metrics(),
              compared_metrics: S.example_metrics(),
              history: [Map.put(S.example_metrics(), "at", S.ts())],
              inserted_at: S.ts()
            }
          ]
        },
        note: "a learned version is in use"
      }
    ]

  @impl true
  def run(_actor, _input, opts) do
    p = opts[:target].project_id
    cur = Learn.current(p)

    {:ok,
     %{
       project_id: p,
       current_version: cur["version"],
       bias: cur["bias"],
       weights: cur["weights"],
       versions: Enum.map(Learn.versions(p), &S.model_view/1)
     }}
  end
end

defmodule Ket.Ops.AI.Satisfaction.Retrain do
  @moduledoc "Op `ai_satisfaction.retrain` (04 §13.3: the nightly training, now)."
  alias Ket.AI.Satisfaction.Learn
  alias Ket.Ops.AI.SatisfactionModelStatus
  alias Ket.Ops.AI.SatisfactionSchemas, as: S
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AiSatisfactionRetrainInput",
      type: :object,
      properties: %{project_id: S.project()},
      required: [:project_id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AiSatisfactionRetrainOutput",
      type: :object,
      properties: %{
        status: %Schema{type: :string, enum: ["promoted", "not_promoted", "too_few_labels"]},
        reason: %Schema{type: :string, nullable: true},
        labels: %Schema{
          type: :object,
          properties: %{
            pos: %Schema{type: :integer},
            neg: %Schema{type: :integer},
            holdout: %Schema{type: :integer}
          }
        },
        version: %Schema{
          type: :object,
          nullable: true,
          properties: SatisfactionModelStatus.version().properties
        },
        current_metrics: S.metrics()
      }
    })
  end

  use Ket.Op,
    name: "ai_satisfaction.retrain",
    summary: "Retrain the AI satisfaction model",
    description: """
    Trains a new learned satisfaction model for the project now, as the nightly job does: labels of the last 90
    days, the last 14 days held out. It needs 500 training labels with 50 per class (else too_few_labels and
    heuristic-1 stays). The new version is stored either way and promoted only through the gate (holdout AUC ≥ the
    current version's − 0.01, ECE ≤ 0.05); the reason says why not.
    """,
    permission: "ai:write",
    scope: :project,
    input: Input,
    output: Output,
    http: {:post, "/api/v1/projects/:project_id/ai/satisfaction/model/retrain"},
    risk: :write,
    toolset: :ai,
    long_running: true,
    examples: [
      %{
        input: %{project_id: S.ids().project_id},
        output: %{
          status: "not_promoted",
          reason: "auc_below_current",
          labels: %{pos: 900, neg: 310, holdout: 240},
          version: %{
            id: S.ids().model,
            kind: "logistic",
            promoted: false,
            gate: "auc_below_current",
            metrics: S.example_metrics(),
            compared_metrics: S.example_metrics(),
            history: [],
            inserted_at: S.ts()
          },
          current_metrics: S.example_metrics()
        },
        note: "the current version stays"
      }
    ]

  @impl true
  def run(_actor, _input, opts) do
    with {:ok, r} <-
           Learn.train(
             opts[:target].project_id,
             Keyword.take(opts, [:conn, :database])
           ) do
      {:ok,
       %{
         status: r.status,
         reason: r[:reason],
         labels: r.labels,
         version: r.model && S.model_view(r.model),
         current_metrics: r.current_metrics
       }}
    end
  end
end

defmodule Ket.Ops.AI.Satisfaction.Evaluate do
  @moduledoc "Op `ai_satisfaction.evaluate` (04 §13.4: the nightly evaluation, now)."
  alias Ket.AI.Satisfaction.Learn
  alias Ket.Ops.AI.SatisfactionSchemas, as: S
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AiSatisfactionEvaluateInput",
      type: :object,
      properties: %{project_id: S.project()},
      required: [:project_id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AiSatisfactionEvaluateOutput",
      type: :object,
      properties: %{
        version: %Schema{type: :string, description: "`heuristic-1` or the promoted `stm_` id"},
        metrics: S.metrics()
      }
    })
  end

  use Ket.Op,
    name: "ai_satisfaction.evaluate",
    summary: "Evaluate the AI satisfaction model",
    description: """
    Scores the project's current satisfaction model (learned or heuristic-1) against the last 14 days of labelled
    messages: AUC-ROC, Brier score, ECE (10 bins), Spearman rho of the 1..5 ratings, coverage at the confidence
    threshold and precision of negative flags; appended to the version's history like the nightly job.
    """,
    permission: "ai:write",
    scope: :project,
    input: Input,
    output: Output,
    http: {:post, "/api/v1/projects/:project_id/ai/satisfaction/model/evaluate"},
    risk: :write,
    toolset: :ai,
    examples: [
      %{
        input: %{project_id: S.ids().project_id},
        output: %{version: "heuristic-1", metrics: S.example_metrics()},
        note: "heuristic project"
      }
    ]

  @impl true
  def run(_actor, _input, opts),
    do:
      Learn.evaluate(
        opts[:target].project_id,
        Keyword.take(opts, [:conn, :database])
      )
end
