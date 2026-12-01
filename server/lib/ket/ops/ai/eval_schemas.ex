defmodule Ket.Ops.AI.Eval do
  @moduledoc false
  # shared schemas, views and examples of the eval Ops (04 §15.3, #168)
  alias Ket.AI.Evals.Scorer
  alias Ket.Ops.AI.{Guardrail, Prompt}
  alias OpenApiSpex.Schema

  @id "01h455vb4pex5vsknk084sn02q"
  @at "2026-03-01T10:00:00.000Z"

  defmodule Dataset do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AiEvalDataset",
      type: :object,
      description: "an eval dataset (04 §15.3)",
      properties: %{
        id: %Schema{type: :string},
        project_id: %Schema{type: :string},
        slug: %Schema{type: :string},
        name: %Schema{type: :string},
        description: %Schema{type: :string, nullable: true},
        item_count: %Schema{type: :integer},
        origin: %Schema{
          type: :object,
          nullable: true,
          additionalProperties: true,
          description:
            "where the items came from: {kind: huggingface, dataset, config, split, public, url} or " <>
              "{kind: preprocess, from, from_slug, script}"
        },
        job: %Schema{
          type: :object,
          nullable: true,
          additionalProperties: true,
          description:
            "the last job writing into it: {kind: hf_import | preprocess, status: queued | running | done | " <>
              "failed, total, done, added, skipped, error, started_at, finished_at}"
        },
        inserted_at: %Schema{type: :string, format: :"date-time"},
        updated_at: %Schema{type: :string, format: :"date-time"}
      }
    })
  end

  defmodule Item do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AiEvalItem",
      type: :object,
      description:
        "a dataset item: input messages and/or prompt variables, expected output, metadata",
      properties: %{
        id: %Schema{type: :string},
        dataset_id: %Schema{type: :string},
        input: %Schema{type: :object, additionalProperties: true},
        expected: %Schema{type: :string, nullable: true},
        metadata: %Schema{type: :object, additionalProperties: true},
        source: %Schema{type: :string},
        inserted_at: %Schema{type: :string, format: :"date-time"}
      }
    })
  end

  defmodule Evaluator do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AiEvaluator",
      type: :object,
      description: "an evaluator (04 §15.3)",
      properties: %{
        id: %Schema{type: :string},
        project_id: %Schema{type: :string},
        slug: %Schema{type: :string},
        name: %Schema{type: :string},
        kind: %Schema{type: :string, enum: Scorer.kinds()},
        config: %Schema{type: :object, additionalProperties: true},
        inserted_at: %Schema{type: :string, format: :"date-time"},
        updated_at: %Schema{type: :string, format: :"date-time"}
      }
    })
  end

  defmodule Run do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AiEvalRun",
      type: :object,
      description: "an eval run (04 §15.3); summary per subject index and evaluator id",
      properties: %{
        id: %Schema{type: :string},
        env_id: %Schema{type: :string},
        dataset_id: %Schema{type: :string},
        name: %Schema{type: :string, nullable: true},
        subjects: %Schema{type: :array, items: %Schema{type: :object, additionalProperties: true}},
        evaluator_ids: %Schema{type: :array, items: %Schema{type: :string}},
        params: %Schema{type: :object, additionalProperties: true},
        cost_cap_micros: %Schema{type: :integer},
        max_items: %Schema{type: :integer, nullable: true},
        status: %Schema{
          type: :string,
          enum: ~w(queued running completed capped canceled failed)
        },
        items_total: %Schema{type: :integer},
        items_done: %Schema{type: :integer},
        cost_micros: %Schema{type: :integer},
        summary: %Schema{type: :object, additionalProperties: true},
        error: %Schema{type: :string, nullable: true},
        created_by: %Schema{type: :string},
        started_at: %Schema{type: :string, format: :"date-time", nullable: true},
        finished_at: %Schema{type: :string, format: :"date-time", nullable: true},
        inserted_at: %Schema{type: :string, format: :"date-time"}
      }
    })
  end

  defmodule Online do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AiOnlineEval",
      type: :object,
      description:
        "an online eval: a sampled share of live requests scored asynchronously (04 §15.3)",
      properties: %{
        id: %Schema{type: :string},
        env_id: %Schema{type: :string},
        name: %Schema{type: :string},
        evaluator_ids: %Schema{type: :array, items: %Schema{type: :string}},
        sample_rate: %Schema{type: :number},
        models: %Schema{type: :array, items: %Schema{type: :string}},
        enabled: %Schema{type: :boolean},
        inserted_at: %Schema{type: :string, format: :"date-time"},
        updated_at: %Schema{type: :string, format: :"date-time"}
      }
    })
  end

  defmodule Score do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AiEvalScore",
      type: :object,
      description: "one evaluator's score of one output",
      properties: %{
        evaluator_id: %Schema{type: :string},
        kind: %Schema{type: :string},
        score: %Schema{type: :number, nullable: true},
        passed: %Schema{type: :boolean, nullable: true},
        reason: %Schema{type: :string},
        cost_micros: %Schema{type: :integer},
        error: %Schema{type: :string, nullable: true}
      }
    })
  end

  defmodule Result do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AiEvalResult",
      type: :object,
      description: "one ClickHouse ai_eval_results row",
      properties: %{
        run_id: %Schema{type: :string, nullable: true},
        online_eval_id: %Schema{type: :string, nullable: true},
        item_id: %Schema{type: :string, nullable: true},
        request_id: %Schema{type: :string, nullable: true},
        subject: %Schema{type: :string},
        subject_index: %Schema{type: :integer},
        evaluator_id: %Schema{type: :string},
        evaluator_kind: %Schema{type: :string},
        score: %Schema{type: :number, nullable: true},
        passed: %Schema{type: :boolean, nullable: true},
        reason: %Schema{type: :string},
        error: %Schema{type: :string, nullable: true},
        output: %Schema{type: :string},
        subject_cost_micros: %Schema{type: :integer},
        eval_cost_micros: %Schema{type: :integer},
        latency_ms: %Schema{type: :integer},
        ts: %Schema{type: :string, format: :"date-time"}
      }
    })
  end

  # --- input fields -----------------------------------------------------------------------------------------------

  def project, do: %{project_id: %Schema{type: :string, description: "Project id (`prj_...`)"}}
  def env, do: %{env_id: %Schema{type: :string, description: "Environment id (`env_...`)"}}

  def dataset_ref,
    do: %{dataset: %Schema{type: :string, description: "Dataset id (`dst_...`) or slug"}}

  def evaluator_ref,
    do: %{evaluator: %Schema{type: :string, description: "Evaluator id (`evl_...`) or slug"}}

  def slug, do: %Schema{type: :string, pattern: "^[a-z0-9][a-z0-9_-]{0,63}$"}

  def items,
    do: %Schema{
      type: :array,
      minItems: 1,
      maxItems: 1000,
      items: %Schema{type: :object, additionalProperties: true},
      description:
        "[{input: text | messages: [{role, content}], variables?: {}, expected?: text, metadata?: {}}]"
    }

  def evaluator_fields,
    do: %{
      name: %Schema{type: :string, minLength: 1, maxLength: 200},
      kind: %Schema{type: :string, enum: Scorer.kinds()},
      config: %Schema{
        type: :object,
        additionalProperties: true,
        description:
          "exact {expected?, trim?, case_sensitive?}; regex {pattern, case_insensitive?, negate?}; contains {values?, mode: all|any, case_sensitive?}; json_schema {schema}; llm_judge {rubric, model? (default ket.judge), labels? [{label, score}], pass_threshold?}; script {any: passed to hook ai.eval.score}"
      }
    }

  def evaluators,
    do: %Schema{
      type: :array,
      minItems: 1,
      maxItems: 10,
      items: %Schema{type: :string},
      description: "evaluator ids or slugs"
    }

  def online_fields,
    do: %{
      name: %Schema{type: :string, minLength: 1, maxLength: 200},
      evaluators: evaluators(),
      sample_rate: %Schema{
        type: :number,
        minimum: 0,
        maximum: 1,
        description: "share of served requests scored (0 < rate ≤ 1)"
      },
      models: %Schema{
        type: :array,
        maxItems: 50,
        items: %Schema{type: :string},
        description: "requested models or aliases sampled; empty = every request"
      },
      enabled: %Schema{type: :boolean}
    }

  # --- views ------------------------------------------------------------------------------------------------------

  def dataset(d),
    do:
      Map.take(d, [
        :id,
        :project_id,
        :slug,
        :name,
        :description,
        :item_count,
        :origin,
        :job,
        :inserted_at,
        :updated_at
      ])

  def item(i),
    do: Map.take(i, [:id, :dataset_id, :input, :expected, :metadata, :source, :inserted_at])

  def evaluator(e),
    do: Map.take(e, [:id, :project_id, :slug, :name, :kind, :config, :inserted_at, :updated_at])

  def run(r) do
    r
    |> Map.take([
      :id,
      :env_id,
      :dataset_id,
      :name,
      :subjects,
      :evaluator_ids,
      :params,
      :cost_cap_micros,
      :max_items,
      :items_total,
      :items_done,
      :cost_micros,
      :summary,
      :error,
      :created_by,
      :started_at,
      :finished_at,
      :inserted_at
    ])
    |> Map.put(:status, Atom.to_string(r.status))
  end

  def online(o),
    do:
      Map.take(o, [
        :id,
        :env_id,
        :name,
        :evaluator_ids,
        :sample_rate,
        :models,
        :enabled,
        :inserted_at,
        :updated_at
      ])

  def score(e, sc),
    do: %{
      evaluator_id: e.id,
      kind: e.kind,
      score: sc.score,
      passed: sc.passed,
      reason: sc.reason,
      cost_micros: sc.cost_micros,
      error: sc.error
    }

  def changes(new, old) do
    for {k, v} <- new, old[k] != v, k not in [:updated_at], into: %{}, do: {k, [old[k], v]}
  end

  def strings(v), do: Guardrail.strings(v)
  def created_by(actor), do: Prompt.created_by(actor)

  # --- examples ---------------------------------------------------------------------------------------------------

  def id(prefix), do: "#{prefix}_#{@id}"

  def dataset_example(extra \\ %{}),
    do:
      Map.merge(
        %{
          id: id("dst"),
          project_id: id("prj"),
          slug: "support-tickets",
          name: "Support tickets",
          description: "real tickets with the answer we want",
          item_count: 120,
          origin: nil,
          job: nil,
          inserted_at: @at,
          updated_at: @at
        },
        extra
      )

  def job_example(kind),
    do: %{
      "kind" => kind,
      "status" => "queued",
      "total" => 200,
      "done" => 0,
      "added" => 0,
      "skipped" => 0,
      "error" => nil,
      "started_at" => @at,
      "finished_at" => nil
    }

  def item_example,
    do: %{
      id: id("dsi"),
      dataset_id: id("dst"),
      input: %{"messages" => [%{"role" => "user", "content" => "How do I reset my password?"}]},
      expected: "Open Settings, then Security, then Reset password.",
      metadata: %{"lang" => "en"},
      source: "manual",
      inserted_at: @at
    }

  def evaluator_example(extra \\ %{}),
    do:
      Map.merge(
        %{
          id: id("evl"),
          project_id: id("prj"),
          slug: "helpful",
          name: "Helpful and correct",
          kind: "llm_judge",
          config: %{"rubric" => "Pass when the answer is correct and solves the ticket."},
          inserted_at: @at,
          updated_at: @at
        },
        extra
      )

  def run_example(extra \\ %{}),
    do:
      Map.merge(
        %{
          id: id("evr"),
          env_id: id("env"),
          dataset_id: id("dst"),
          name: "v3 vs v2",
          subjects: [
            %{"prompt" => "support-reply", "version" => 3, "version_id" => id("pmv")},
            %{"prompt" => "support-reply", "version" => 2, "version_id" => id("pmv")}
          ],
          evaluator_ids: [id("evl")],
          params: %{"max_tokens" => 400},
          cost_cap_micros: 2_000_000,
          max_items: nil,
          status: "completed",
          items_total: 240,
          items_done: 240,
          cost_micros: 812_000,
          summary: %{
            "0" => %{
              id("evl") => %{"count" => 120, "scored" => 120, "passed" => 101, "mean" => 0.8417}
            },
            "1" => %{
              id("evl") => %{"count" => 120, "scored" => 120, "passed" => 88, "mean" => 0.7333}
            }
          },
          error: nil,
          created_by: "member:mem_#{@id}",
          started_at: @at,
          finished_at: @at,
          inserted_at: @at
        },
        extra
      )

  def online_example(extra \\ %{}),
    do:
      Map.merge(
        %{
          id: id("evo"),
          env_id: id("env"),
          name: "1% of support answers",
          evaluator_ids: [id("evl")],
          sample_rate: 0.01,
          models: ["support"],
          enabled: true,
          inserted_at: @at,
          updated_at: @at
        },
        extra
      )

  def score_example,
    do: %{
      evaluator_id: id("evl"),
      kind: "llm_judge",
      score: 1.0,
      passed: true,
      reason: "judge: pass (confidence 0.92)",
      cost_micros: 42,
      error: nil
    }

  def result_example,
    do: %{
      run_id: id("evr"),
      online_eval_id: nil,
      item_id: id("dsi"),
      request_id: nil,
      subject: "ket/prompt:support-reply@v3",
      subject_index: 0,
      evaluator_id: id("evl"),
      evaluator_kind: "llm_judge",
      score: 1.0,
      passed: true,
      reason: "judge: pass (confidence 0.92)",
      error: nil,
      output: "Open Settings, then Security, then Reset password.",
      subject_cost_micros: 3_100,
      eval_cost_micros: 42,
      latency_ms: 812,
      ts: @at
    }
end
