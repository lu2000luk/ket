defmodule Ket.Ops.SQL.Assist do
  @moduledoc "Op `sql.assist` (15 §8.1): inline query help, the fast path (`Ket.Agent.SQLAssist`)."
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.SQL.Input, as: QueryInput

    OpenApiSpex.schema(%{
      title: "SqlAssistInput",
      type: :object,
      properties: %{
        env_id: %Schema{type: :string, description: "Environment id (`env_...`)"},
        task: %Schema{type: :string, enum: ["write", "explain", "fix", "optimize", "convert"]},
        target: %Schema{
          type: :string,
          enum: ["editor", "builder"],
          description:
            "editor (default): answers KetQL; builder (write, fix): answers builder state"
        },
        prompt: %Schema{
          type: :string,
          maxLength: 2000,
          description: "write: what the query should answer"
        },
        query: %Schema{type: :string, maxLength: 65_536, description: "the editor text"},
        dialect: %Schema{
          type: :string,
          enum: ["ketql", "clickhouse", "duckdb", "doris"],
          description: "the query's dialect (default ketql)"
        },
        to_dialect: %Schema{
          type: :string,
          enum: ["ketql", "clickhouse", "duckdb", "doris"],
          description: "convert: the dialect to convert to"
        },
        selection: %Schema{
          type: :string,
          maxLength: 65_536,
          description: "the selected text (explain a part)"
        },
        error: %Schema{
          type: :object,
          description: "fix: the last error",
          properties: %{
            message: %Schema{type: :string, maxLength: 4000},
            line: %Schema{type: :integer},
            column: %Schema{type: :integer}
          },
          additionalProperties: false
        },
        state: %Schema{
          type: :object,
          additionalProperties: true,
          description: "the builder state (15 §7.2), as sql.build takes it"
        },
        estimate: %Schema{
          type: :object,
          description: "optimize: sql.estimate totals of the query (measured when absent)",
          properties: %{
            rows: %Schema{type: :integer},
            marks: %Schema{type: :integer},
            parts: %Schema{type: :integer}
          }
        },
        params: QueryInput.schema().properties.params,
        variables: QueryInput.schema().properties.variables
      },
      required: [:env_id, :task],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    @estimate %Schema{
      type: :object,
      nullable: true,
      properties: %{
        rows: %Schema{type: :integer},
        marks: %Schema{type: :integer},
        parts: %Schema{type: :integer}
      }
    }

    OpenApiSpex.schema(%{
      title: "SqlAssistOutput",
      type: :object,
      properties: %{
        task: %Schema{type: :string},
        target: %Schema{type: :string},
        status: %Schema{type: :string, enum: ["ok", "low_confidence", "failed"]},
        query: %Schema{
          type: :string,
          nullable: true,
          description:
            "the proposed query, validated (null for explain and when validation failed)"
        },
        dialect: %Schema{type: :string, description: "the dialect of query"},
        state: %Schema{
          type: :object,
          nullable: true,
          additionalProperties: true,
          description: "target builder: the proposed builder state, normalized as sql.build"
        },
        sql: %Schema{
          type: :string,
          nullable: true,
          description: "the SQL the backend would run for query"
        },
        summary: %Schema{
          type: :string,
          nullable: true,
          description: "what changed and why (fix, optimize), or what the query does (explain)"
        },
        explanation: %Schema{
          type: :array,
          description:
            "explain: [{from_line, to_line, text}], 1-based lines of the query or selection",
          items: %Schema{type: :object, additionalProperties: true}
        },
        confidence: %Schema{type: :number},
        validated: %Schema{
          type: :boolean,
          description:
            "query passed sql.translate and sql.estimate (false: a raw dialect the backend does not run)"
        },
        repaired: %Schema{type: :boolean, description: "a repair round trip ran"},
        errors: %Schema{
          type: :array,
          items: %Schema{type: :object, additionalProperties: true},
          description: "what is still wrong: {message, code, line, column}"
        },
        estimate: @estimate,
        baseline_estimate: %{@estimate | description: "optimize: what the original query reads"},
        escalation: %Schema{
          type: :string,
          nullable: true,
          description: "low_confidence or invalid: offer Continue in the agent panel"
        },
        handoff: %Schema{
          type: :object,
          nullable: true,
          description: "{message}: the agent panel's first message, with the attempt",
          properties: %{message: %Schema{type: :string}}
        },
        cost_micros: %Schema{type: :integer}
      },
      required: [
        :task,
        :status,
        :query,
        :confidence,
        :validated,
        :errors,
        :explanation,
        :cost_micros
      ]
    })
  end

  use Ket.Op,
    name: "sql.assist",
    summary: "Write, explain, fix, optimize or convert a query",
    description: """
    Inline help in the SQL editor and the query builder: one Fast model call through Ket's AI proxy
    (ket.agent.fast, origin ket_agent) with the environment's schema digest. Tasks: write (prompt → KetQL, or a
    builder state with target builder), explain (the query or selection keyed to line ranges), fix (query + error),
    optimize (query + sql.estimate totals → a cheaper equivalent and why), convert (between ketql, clickhouse,
    duckdb, doris). Every returned query is validated with sql.translate and sql.estimate (builder state through
    sql.build's checks) with one repair round trip; one still invalid is not returned (status failed). It never
    runs the query: run it with sql.query. Below 0.6 confidence or on failure, handoff.message seeds an agent panel
    conversation with the attempt. Needs agent:read too; at most 30 calls a minute per member; audited.
    """,
    permission: "sql:read",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:post, "/api/v1/environments/:env_id/sql/assist"},
    risk: :read,
    # a read that spends Fast-model money: audited (read:sql.assist)
    audit_read: true,
    toolset: :insights,
    exposure: [:rest, :mcp],
    examples: [
      %{
        input: %{
          env_id: "env_01h455vb4pex5vsknk084sn02q",
          task: "fix",
          query: "SELECT event, count() FROM events GROUP BY evnt",
          error: %{message: "Unknown identifier evnt", line: 1, column: 43}
        },
        output: %{
          task: "fix",
          target: "editor",
          status: "ok",
          query: "SELECT event, count() FROM events GROUP BY event",
          dialect: "ketql",
          state: nil,
          sql: "SELECT event, count() FROM ket.events WHERE env_id = {env:UUID} GROUP BY event",
          summary: "GROUP BY named evnt, a typo of the event column.",
          explanation: [],
          confidence: 0.95,
          validated: true,
          repaired: false,
          errors: [],
          estimate: %{rows: 81_920, marks: 10, parts: 2},
          baseline_estimate: nil,
          escalation: nil,
          handoff: nil,
          cost_micros: 280
        },
        note: "fix a typo"
      }
    ]

  @impl true
  def run(actor, input, opts),
    do:
      Ket.Agent.sql_assist(
        actor,
        opts[:target],
        Ket.Op.params(input),
        Keyword.take(opts, [:conn])
      )
end
