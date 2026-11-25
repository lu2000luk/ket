defmodule Ket.Ops.Insights.Ask do
  @moduledoc "Op `insights.ask` (07 §5.10): natural language → insight, the fast path (`Ket.Agent.NLQ`)."
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "InsightsAskInput",
      type: :object,
      properties: %{
        env_id: %Schema{type: :string, description: "Environment id (`env_...`)"},
        question: %Schema{type: :string, minLength: 1, maxLength: 2000},
        page_context: %Schema{
          type: :object,
          additionalProperties: true,
          description: "what the member is looking at: {route, insight_id, ...}"
        },
        run: %Schema{type: :boolean, description: "run the spec (default true)"},
        escalate: %Schema{
          type: :boolean,
          description:
            "start an ask-mode agent run when the fast path cannot answer (default: the value of run)"
        }
      },
      required: [:env_id, :question],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "InsightsAskOutput",
      type: :object,
      properties: %{
        status: %Schema{
          type: :string,
          enum: ~w(ok escalated needs_clarification low_confidence failed)
        },
        question: %Schema{type: :string},
        spec: %Schema{
          type: :object,
          nullable: true,
          additionalProperties: true,
          description:
            "the InsightSpec (insights.query input without env_id), editable builder state"
        },
        title: %Schema{type: :string, nullable: true},
        confidence: %Schema{type: :number},
        needs_clarification: %Schema{type: :string, nullable: true},
        substitutions: %Schema{
          type: :array,
          items: %Schema{type: :object, additionalProperties: true},
          description: "names replaced by a near match: {kind, from, to, similarity, candidates}"
        },
        errors: %Schema{
          type: :array,
          items: %Schema{type: :object, additionalProperties: true},
          description: "what is still wrong: unknown names with candidates, or validation errors"
        },
        repaired: %Schema{type: :boolean, description: "a repair round trip ran"},
        result: %Schema{
          type: :object,
          nullable: true,
          additionalProperties: true,
          description: "the insights.query result when status is ok"
        },
        run_id: %Schema{type: :string, nullable: true, description: "the escalated agent run"},
        escalation: %Schema{
          type: :string,
          description: "low_confidence, needs_clarification, invalid_spec"
        },
        escalation_error: %Schema{type: :string},
        cost_micros: %Schema{type: :integer}
      },
      required: [:status, :question, :confidence, :substitutions, :errors, :cost_micros]
    })
  end

  use Ket.Op,
    name: "insights.ask",
    summary: "Ask a question, get an insight",
    description: """
    Turns a natural-language question into an insight query (the fast path of the Insights Ask box): one Fast model
    call through Ket's AI proxy (ket.agent.fast, origin ket_agent) with the project's schema digest, names checked
    against the event and property catalog (a close unknown name is substituted and listed in substitutions,
    otherwise one repair round trip), then the spec runs as insights.query (run: false skips it). The spec is
    editable query-builder state; save it with insights.create. When the question needs SQL or clarification
    (confidence below 0.6, needs_clarification, or still invalid) it escalates to a Smart agent run (run_id, status
    escalated; needs agent:read) that writes KetQL and, when needed, a transform, draws the answer from result refs
    and offers save, add-to-dashboard and schedule-report as proposals (propose mode with agent:write, else read-only
    ask mode). escalate: false, or run: false without escalate: true, returns the attempt instead. Needs events:read too (the catalog goes to the model); at most 30 questions a minute per member;
    every call is audited (it spends model money).
    """,
    permission: "insights:read",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:post, "/api/v1/environments/:env_id/insights/ask"},
    risk: :read,
    # a read that spends Fast-model money and may start a run: audited (read:insights.ask)
    audit_read: true,
    toolset: :insights,
    exposure: [:rest, :mcp],
    examples: [
      %{
        input: %{env_id: "env_01h455vb4pex5vsknk084sn02q", question: "Daily signups last 2 weeks"},
        output: %{
          status: "ok",
          question: "Daily signups last 2 weeks",
          spec: %{
            kind: "trends",
            date_range: %{from: "-14d"},
            interval: "day",
            series: [%{event: "signup", math: "total"}]
          },
          title: "Daily signups",
          confidence: 0.92,
          needs_clarification: nil,
          substitutions: [],
          errors: [],
          repaired: false,
          result: %{kind: "trends", series: [%{label: "signup", data: [12, 15]}]},
          run_id: nil,
          cost_micros: 310
        },
        note: "answered by the fast path"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    attrs = Map.take(Ket.Op.params(input), [:question, :page_context, :run, :escalate])
    Ket.Agent.ask(actor, opts[:target], attrs, Keyword.take(opts, [:executor, :conn]))
  end
end

defmodule Ket.Ops.Insights.Summarize do
  @moduledoc "Op `insights.summarize` (07 §8.4): explain this chart (`Ket.Agent.Explain`)."
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "InsightsSummarizeInput",
      type: :object,
      properties: %{
        env_id: %Schema{type: :string, description: "Environment id (`env_...`)"},
        insight_id: %Schema{type: :string, description: "a saved insight (`ins_...`), run first"},
        query: %Schema{
          type: :object,
          additionalProperties: true,
          description: "an insight AST (insights.query input), run first unless result is given"
        },
        result: %Schema{
          type: :object,
          additionalProperties: true,
          description: "the insights.query result the page already shows"
        },
        refresh: %Schema{type: :boolean, description: "skip the cached explanation"}
      },
      required: [:env_id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "InsightsSummarizeOutput",
      type: :object,
      properties: %{
        summary: %Schema{type: :string, description: "≤ 80 words"},
        facts: %Schema{
          type: :object,
          additionalProperties: true,
          description: "the fact sheet: range, series, breakdown_leaders, compare, releases"
        },
        validated: %Schema{type: :boolean, description: "every number matched the fact sheet"},
        fallback: %Schema{
          type: :boolean,
          description: "the fact-sheet template replaced a narrative that failed validation twice"
        },
        unmatched: %Schema{type: :array, items: %Schema{type: :string}},
        cached: %Schema{type: :boolean},
        cost_micros: %Schema{type: :integer}
      },
      required: [:summary, :facts, :validated, :fallback, :cached, :cost_micros]
    })
  end

  use Ket.Op,
    name: "insights.summarize",
    summary: "Explain this chart",
    description: """
    Explains an insight result in at most 80 words (the "Explain this chart" button): a fact sheet of the result
    (range; per series start, end, min, max, total, change % and the top 3 bucket-over-bucket changes; breakdown
    leaders; the comparison period; releases first seen in the range) and a narrative from ket.agent.small through
    Ket's AI proxy. Every number in the narrative must match the fact sheet; otherwise it is regenerated once, then
    replaced by the fact-sheet template (fallback). Give insight_id (a saved insight), query (an insight AST) or
    result (what the page shows). Cached per insight and result.
    """,
    permission: "insights:read",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:post, "/api/v1/environments/:env_id/insights/summarize"},
    risk: :read,
    toolset: :insights,
    exposure: [:rest, :mcp, :agent],
    examples: [
      %{
        input: %{
          env_id: "env_01h455vb4pex5vsknk084sn02q",
          insight_id: "ins_01h455vb4pex5vsknk084sn02q"
        },
        output: %{
          summary:
            "From 2026-03-01 to 2026-03-07 signups rose from 120 to 180 (50%), with the biggest jump on 2026-03-04.",
          facts: %{range: %{from: "2026-03-01", to: "2026-03-07"}, series: []},
          validated: true,
          fallback: false,
          unmatched: [],
          cached: false,
          cost_micros: 42
        },
        note: "explain a saved insight"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    attrs = Map.take(Ket.Op.params(input), [:insight_id, :query, :result, :refresh])
    Ket.Agent.explain(actor, opts[:target], attrs, Keyword.take(opts, [:executor, :conn]))
  end
end
