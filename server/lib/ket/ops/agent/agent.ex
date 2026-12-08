defmodule Ket.Ops.Agent.Schemas do
  @moduledoc false
  # shared output shapes of the agent.* Ops (07 §5.12, §5.17)
  alias OpenApiSpex.Schema

  defmodule Run do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AgentRun",
      type: :object,
      properties: %{
        id: %Schema{type: :string, description: "`agr_...`"},
        org_id: %Schema{type: :string},
        project_id: %Schema{type: :string},
        env_id: %Schema{type: :string},
        member_id: %Schema{type: :string, nullable: true},
        kind: %Schema{type: :string, enum: ~w(chat api background automation eval subrun)},
        status: %Schema{
          type: :string,
          enum:
            ~w(running awaiting_approval awaiting_input completed stopped_limit cancelled failed interrupted)
        },
        mode: %Schema{type: :string, enum: ~w(ask propose auto dry_run)},
        plan_first: %Schema{type: :boolean},
        model_mode: %Schema{type: :string, enum: ~w(fast smart)},
        model_alias: %Schema{type: :string, description: "ket.agent.fast | ket.agent.smart"},
        title: %Schema{type: :string, nullable: true},
        last_seq: %Schema{type: :integer, description: "seq of the last persisted event"},
        turns: %Schema{type: :integer},
        tool_calls: %Schema{type: :integer},
        input_tokens: %Schema{type: :integer},
        output_tokens: %Schema{type: :integer},
        cache_read_tokens: %Schema{type: :integer},
        cost_micros: %Schema{type: :integer},
        budget_micros: %Schema{type: :integer},
        shared: %Schema{type: :boolean},
        pending: %Schema{
          type: :object,
          nullable: true,
          additionalProperties: true,
          description:
            "what a waiting run waits on: {turn, calls: [{call_id, tool, op, input, risk}], ask}"
        },
        error: %Schema{type: :object, nullable: true, additionalProperties: true},
        request_id: %Schema{
          type: :string,
          nullable: true,
          description: "`req_...` of the request that started the run (its kept request trace)"
        },
        inserted_at: %Schema{type: :string, format: :"date-time"},
        updated_at: %Schema{type: :string, format: :"date-time"},
        completed_at: %Schema{type: :string, format: :"date-time", nullable: true}
      }
    })
  end

  defmodule Event do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AgentEvent",
      type: :object,
      properties: %{
        seq: %Schema{type: :integer},
        at: %Schema{type: :integer, description: "epoch ms"},
        type: %Schema{
          type: :string,
          description:
            "run.status, msg.user, text.done, tool.start, tool.result, proposal.created, plan.updated, ask, usage, error"
        },
        payload: %Schema{type: :object, additionalProperties: true}
      }
    })
  end

  defmodule ModelView do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AgentModelView",
      type: :object,
      properties: %{
        alias: %Schema{type: :string},
        source: %Schema{
          type: :string,
          enum: ["alias", "default"],
          description:
            "alias: mapped in this environment; default: the OD-66 default of the first provider"
        },
        effort: %Schema{type: :string},
        provider_id: %Schema{type: :string, nullable: true},
        provider_slug: %Schema{type: :string, nullable: true},
        upstream_model: %Schema{type: :string, nullable: true},
        available: %Schema{type: :boolean},
        error: %Schema{type: :string, nullable: true}
      }
    })
  end

  defmodule Settings do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AgentSettings",
      type: :object,
      properties: %{
        smart: Ket.Ops.Agent.Schemas.ModelView,
        fast: Ket.Ops.Agent.Schemas.ModelView,
        small: Ket.Ops.Agent.Schemas.ModelView
      }
    })
  end

  @doc false
  def run_view(r),
    do: %{
      id: r.id,
      org_id: r.org_id,
      project_id: r.project_id,
      env_id: r.env_id,
      member_id: r.member_id,
      kind: to_string(r.kind),
      status: to_string(r.status),
      mode: to_string(r.mode),
      plan_first: r.plan_first,
      model_mode: to_string(r.model_mode),
      model_alias: r.model_alias,
      title: r.title,
      last_seq: r.last_seq,
      turns: r.turns,
      tool_calls: r.tool_calls,
      input_tokens: r.input_tokens,
      output_tokens: r.output_tokens,
      cache_read_tokens: r.cache_read_tokens,
      cost_micros: r.cost_micros,
      budget_micros: r.budget_micros,
      shared: r.shared,
      pending: r.pending,
      error: r.error,
      request_id: Map.get(r, :request_id),
      inserted_at: r.inserted_at,
      updated_at: r.updated_at,
      completed_at: r.completed_at
    }

  @doc false
  def settings_view(s),
    do: %{smart: s["smart"], fast: s["fast"], small: s["small"]}

  @doc false
  def run_example(extra \\ %{}),
    do:
      Map.merge(
        %{
          id: "agr_01h455vb4pex5vsknk084sn02q",
          org_id: "org_01h455vb4pex5vsknk084sn02q",
          project_id: "prj_01h455vb4pex5vsknk084sn02q",
          env_id: "env_01h455vb4pex5vsknk084sn02q",
          member_id: "mem_01h455vb4pex5vsknk084sn02q",
          kind: "chat",
          status: "running",
          mode: "propose",
          plan_first: false,
          model_mode: "smart",
          model_alias: "ket.agent.smart",
          title: "Which flags changed this week?",
          last_seq: 2,
          turns: 0,
          tool_calls: 0,
          input_tokens: 0,
          output_tokens: 0,
          cache_read_tokens: 0,
          cost_micros: 0,
          budget_micros: 2_000_000,
          shared: false,
          pending: nil,
          error: nil,
          inserted_at: "2026-11-25T10:00:00.000000Z",
          updated_at: "2026-11-25T10:00:00.000000Z",
          completed_at: nil
        },
        extra
      )

  @doc false
  def model_example(mode, model),
    do: %{
      alias: "ket.agent." <> mode,
      source: "default",
      effort: if(mode == "smart", do: "medium", else: "low"),
      provider_id: "prv_01h455vb4pex5vsknk084sn02q",
      provider_slug: "anthropic",
      upstream_model: model,
      available: true,
      error: nil
    }

  @doc false
  def message_input,
    do: %{
      message: %Schema{
        type: :string,
        minLength: 1,
        maxLength: 32_000,
        description: "the member's message"
      },
      page_context: %Schema{
        type: :object,
        additionalProperties: true,
        description:
          "{route, entity_type, entity_id, time_range, selection}: what the member is looking at"
      },
      workspace: workspace_input()
    }

  @doc false
  def workspace_input,
    do: %Schema{
      type: :object,
      properties: %{
        kind: %Schema{
          type: :string,
          enum: ["scratch", "script", "sql", "query_builder", "ui_kit"]
        },
        source: %Schema{type: :string, maxLength: 262_144, description: "scratch: the source"},
        lang: %Schema{type: :string, enum: ["ts", "js"]},
        allow_writes: %Schema{type: :boolean, description: "scratch: the member allows writes"},
        context: %Schema{
          type: :object,
          properties: %{
            kind: %Schema{type: :string, maxLength: 32},
            id: %Schema{type: :string, maxLength: 200}
          },
          additionalProperties: false,
          description: "scratch: the run context {kind, id}"
        },
        script_id: %Schema{type: :string, maxLength: 200, description: "script: `scr_...`"},
        slug: %Schema{type: :string, maxLength: 200},
        branch: %Schema{type: :string, maxLength: 255},
        entry: %Schema{type: :string, maxLength: 255},
        files: %Schema{
          type: :object,
          additionalProperties: %Schema{type: :string},
          description: "script: the editor's files, path => text"
        },
        query: %Schema{type: :string, maxLength: 262_144, description: "sql: the editor's text"},
        dialect: %Schema{type: :string, enum: ["ketql", "clickhouse", "duckdb", "doris"]},
        selection: %Schema{
          type: :string,
          maxLength: 65_536,
          description: "sql: the selected text"
        },
        error: %Schema{
          type: :object,
          properties: %{
            message: %Schema{type: :string, maxLength: 4_000},
            line: %Schema{type: :integer},
            column: %Schema{type: :integer}
          },
          additionalProperties: false,
          description: "sql, query_builder: the last error {message, line, column}"
        },
        last_result_meta: %Schema{
          type: :object,
          additionalProperties: true,
          description: "sql: the last result's shape {columns, rows, truncated, query_ms}"
        },
        state: %Schema{
          type: :object,
          additionalProperties: true,
          description: "query_builder: the builder state (sql.build)"
        },
        generated_query: %Schema{
          type: :string,
          maxLength: 262_144,
          description: "query_builder: the KetQL it builds"
        },
        project_id: %Schema{type: :string, maxLength: 200, description: "ui_kit: `prj_...`"},
        item: %Schema{type: :string, maxLength: 200, description: "ui_kit: `uik_...`"},
        path: %Schema{
          type: :string,
          maxLength: 1024,
          description: "ui_kit: the item's repo path (ui/<kind>/<name>)"
        },
        ui_kind: %Schema{type: :string, maxLength: 64, description: "ui_kit: the item's kind"},
        preview: %Schema{
          type: :boolean,
          description:
            "ui_kit: the editor's preview is open, so the agent may call ui_preview_snapshot and ui_a11y_check"
        },
        problems: %Schema{
          type: :array,
          maxItems: 100,
          items: %Schema{type: :string, maxLength: 1000},
          description: "ui_kit: the editor's failing checks and diagnostics, one line each"
        },
        site_image: %Schema{
          type: :string,
          maxLength: 2_000_000,
          description:
            "ui_kit: a screenshot of the customer's site to match (PNG, JPEG or WebP data URL), sent as an image"
        }
      },
      required: [:kind],
      additionalProperties: false,
      description:
        "the scratch, script, SQL query, builder state or UI Kit item open in the dashboard (08 §13, 15 §8.2, 19 §12): the agent reads it and edits it through its tools"
    }

  @doc false
  def target_input,
    do: %Schema{
      type: :object,
      nullable: true,
      properties: %{
        provider_id: %Schema{type: :string, description: "`prv_...`"},
        upstream_model: %Schema{type: :string, minLength: 1, maxLength: 256}
      },
      required: [:provider_id, :upstream_model],
      additionalProperties: false,
      description: "the model of this mode here; null goes back to the default"
    }

  @doc false
  def mode(nil), do: nil

  def mode(m),
    do:
      Map.fetch!(
        %{"ask" => :ask, "propose" => :propose, "auto" => :auto, "dry_run" => :dry_run},
        m
      )

  @doc false
  def model_mode(nil), do: nil
  def model_mode(m), do: Map.fetch!(%{"fast" => :fast, "smart" => :smart}, m)
end

defmodule Ket.Ops.Agent.RunsCreate do
  @moduledoc "Op `agent.runs_create` (07 §5.1, §5.3)."
  alias Ket.Ops.Agent.Schemas
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AgentRunsCreateInput",
      type: :object,
      properties:
        Map.merge(Schemas.message_input(), %{
          env_id: %Schema{
            type: :string,
            description: "Environment id (`env_...`): the run's default environment"
          },
          mode: %Schema{
            type: :string,
            enum: ~w(ask propose auto dry_run),
            description:
              "what changes do: ask (none), propose (default: member approves), auto (non-production), dry_run"
          },
          model_mode: %Schema{
            type: :string,
            enum: ~w(fast smart),
            description: "Fast or Smart (default smart)"
          },
          plan_first: %Schema{type: :boolean},
          budget_micros: %Schema{
            type: :integer,
            minimum: 1,
            maximum: 20_000_000,
            description: "µUSD, default $2"
          },
          title: %Schema{type: :string, maxLength: 200}
        }),
      required: [:env_id, :message],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "agent.runs_create",
    summary: "Start an agent run",
    description: """
    Starts a dashboard agent run in the environment with the member's first message and returns at once (status
    running); follow it with agent.events_list or the agent:<run_id> channel. model_mode picks Fast or Smart, the
    models set in Settings → Agent (agent.settings_get). The agent calls models through Ket's AI proxy (rows with
    origin ket_agent) and acts only through tools that are Ket operations, as the member: mode ask allows no
    changes (the only mode without agent:write), propose (default) turns every change into a pending proposal,
    auto runs plain writes in non-production environments, dry_run simulates changes. Budget default $2.
    """,
    permission: "agent:read",
    scope: :environment,
    input: Input,
    output: Schemas.Run,
    http: {:post, "/api/v1/environments/:env_id/agent/runs"},
    risk: :write,
    toolset: :agent,
    exposure: [:rest, :mcp],
    examples: [
      %{
        input: %{
          env_id: "env_01h455vb4pex5vsknk084sn02q",
          message: "Which flags changed this week?",
          model_mode: "smart"
        },
        output: Schemas.run_example(),
        note: "ask a question"
      }
    ]

  @impl true
  def prepare(actor, input, opts) do
    attrs = %{
      message: input.message,
      page_context: input.page_context,
      workspace: input.workspace,
      mode: Schemas.mode(input.mode),
      model_mode: Schemas.model_mode(input.model_mode),
      plan_first: input.plan_first,
      budget_micros: input.budget_micros,
      title: input.title
    }

    with {:ok, run} <- Ket.Agent.start_run(actor, opts[:target], attrs),
         do: {:ok, Keyword.put(opts, :result, run)}
  end

  @impl true
  def run(actor, input, opts) do
    case opts[:result] do
      nil ->
        with {:ok, opts} <- prepare(actor, input, opts), do: run(actor, input, opts)

      run ->
        {:ok, Schemas.run_view(run),
         %{
           run_id: [nil, run.id],
           mode: [nil, to_string(run.mode)],
           model_mode: [nil, to_string(run.model_mode)]
         }}
    end
  end
end

defmodule Ket.Ops.Agent.MessagesSend do
  @moduledoc "Op `agent.messages_send` (07 §5.3)."
  alias Ket.Ops.Agent.Schemas
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AgentMessagesSendInput",
      type: :object,
      properties:
        Map.merge(Schemas.message_input(), %{
          env_id: %Schema{type: :string, description: "Environment id (`env_...`)"},
          run_id: %Schema{type: :string, description: "`agr_...`"}
        }),
      required: [:env_id, :run_id, :message],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "agent.messages_send",
    summary: "Send a message to an agent run",
    description: """
    Sends the member's next message to their agent run and returns at once. A finished, failed, stopped or
    interrupted run continues as the same conversation; a run waiting on agent_ask takes the message as the answer;
    a run awaiting approval answers its pending changes "not applied" and continues with the message. A working
    run (status running) refuses with conflict: wait or cancel.
    """,
    permission: "agent:read",
    scope: :environment,
    input: Input,
    output: Schemas.Run,
    http: {:post, "/api/v1/environments/:env_id/agent/runs/:run_id/messages"},
    risk: :write,
    toolset: :agent,
    exposure: [:rest, :mcp],
    examples: [
      %{
        input: %{
          env_id: "env_01h455vb4pex5vsknk084sn02q",
          run_id: "agr_01h455vb4pex5vsknk084sn02q",
          message: "Now only production"
        },
        output: Schemas.run_example(%{turns: 2, last_seq: 9}),
        note: "a follow-up"
      }
    ]

  @impl true
  def prepare(actor, input, opts) do
    attrs = %{
      message: input.message,
      page_context: input.page_context,
      workspace: input.workspace
    }

    with {:ok, run} <- Ket.Agent.send_message(actor, opts[:target], input.run_id, attrs),
         do: {:ok, Keyword.put(opts, :result, run)}
  end

  @impl true
  def run(actor, input, opts) do
    case opts[:result] do
      nil -> with {:ok, opts} <- prepare(actor, input, opts), do: run(actor, input, opts)
      run -> {:ok, Schemas.run_view(run), %{run_id: [nil, run.id]}}
    end
  end
end

defmodule Ket.Ops.Agent.RunsCancel do
  @moduledoc "Op `agent.runs_cancel` (07 §5.4)."
  alias Ket.Ops.Agent.Schemas
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AgentRunsCancelInput",
      type: :object,
      properties: %{
        env_id: %Schema{type: :string, description: "Environment id (`env_...`)"},
        run_id: %Schema{type: :string, description: "`agr_...`"}
      },
      required: [:env_id, :run_id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "agent.runs_cancel",
    summary: "Cancel an agent run",
    description: """
    Cancels the member's agent run: the model call in flight is aborted, pending changes are answered not applied,
    and the run ends cancelled with its partial text kept. A change already running is not interrupted. Cancelling a
    finished run returns it unchanged. A new message continues a cancelled run.
    """,
    permission: "agent:read",
    scope: :environment,
    input: Input,
    output: Schemas.Run,
    http: {:post, "/api/v1/environments/:env_id/agent/runs/:run_id/cancel"},
    risk: :write,
    toolset: :agent,
    exposure: [:rest, :mcp],
    idempotent: true,
    examples: [
      %{
        input: %{
          env_id: "env_01h455vb4pex5vsknk084sn02q",
          run_id: "agr_01h455vb4pex5vsknk084sn02q"
        },
        output:
          Schemas.run_example(%{status: "cancelled", completed_at: "2026-11-25T10:01:00.000000Z"}),
        note: "stop a run"
      }
    ]

  @impl true
  def prepare(actor, input, opts) do
    with {:ok, run} <- Ket.Agent.cancel(actor, opts[:target], input.run_id),
         do: {:ok, Keyword.put(opts, :result, run)}
  end

  @impl true
  def run(actor, input, opts) do
    case opts[:result] do
      nil ->
        with {:ok, opts} <- prepare(actor, input, opts), do: run(actor, input, opts)

      run ->
        {:ok, Schemas.run_view(run),
         %{run_id: [nil, run.id], status: [nil, to_string(run.status)]}}
    end
  end
end

defmodule Ket.Ops.Agent.RunsGet do
  @moduledoc "Op `agent.runs_get` (07 §5.3)."
  alias Ket.Ops.Agent.Schemas
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AgentRunsGetInput",
      type: :object,
      properties: %{
        env_id: %Schema{type: :string, description: "Environment id (`env_...`)"},
        run_id: %Schema{type: :string, description: "`agr_...`"}
      },
      required: [:env_id, :run_id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "agent.runs_get",
    summary: "Get an agent run",
    description: """
    One agent run: status, mode, Fast/Smart model, counters (turns, tool calls, tokens, cost_micros against
    budget_micros), what a waiting run waits on (pending) and its error. Visible to its member, to everyone when
    shared, and to agent admins.
    """,
    permission: "agent:read",
    scope: :environment,
    input: Input,
    output: Schemas.Run,
    http: {:get, "/api/v1/environments/:env_id/agent/runs/:run_id"},
    risk: :read,
    toolset: :agent,
    exposure: [:rest, :mcp],
    examples: [
      %{
        input: %{
          env_id: "env_01h455vb4pex5vsknk084sn02q",
          run_id: "agr_01h455vb4pex5vsknk084sn02q"
        },
        output: Schemas.run_example(%{status: "completed", turns: 2, cost_micros: 4_210}),
        note: "a finished run"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    with {:ok, run} <- Ket.Agent.get(actor, opts[:target], input.run_id),
         do: {:ok, Schemas.run_view(run)}
  end
end

defmodule Ket.Ops.Agent.RunsList do
  @moduledoc "Op `agent.runs_list` (07 §5.13 history)."
  alias Ket.Ops.Agent.Schemas
  alias Ket.Ops.Page
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AgentRunsListInput",
      type: :object,
      properties:
        Map.merge(Page.search_input("title"), %{
          env_id: %Schema{type: :string, description: "Environment id (`env_...`)"},
          status: %Schema{
            type: :string,
            enum:
              ~w(running awaiting_approval awaiting_input completed stopped_limit cancelled failed interrupted)
          },
          mine: %Schema{type: :boolean, description: "only the caller's own runs"}
        }),
      required: [:env_id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AgentRunsListOutput",
      type: :object,
      properties: %{runs: %Schema{type: :array, items: Schemas.Run}, next: Page.next()}
    })
  end

  use Ket.Op,
    name: "agent.runs_list",
    summary: "List agent runs",
    description: """
    The environment's agent runs the caller sees, newest first: their own and shared ones (every run for agent
    admins). Filter by status, `mine` (only the caller's own) and `q` (title search). Paged with limit (default 50)
    and after.
    """,
    permission: "agent:read",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/environments/:env_id/agent/runs"},
    risk: :read,
    toolset: :agent,
    exposure: [:rest, :mcp],
    examples: [
      %{
        input: %{env_id: "env_01h455vb4pex5vsknk084sn02q", limit: 1},
        output: %{runs: [Schemas.run_example(%{status: "completed"})], next: "WyJhZ3JfMDEiXQ"},
        note: "the latest run"
      }
    ]

  @statuses Map.new(Ket.Agent.AgentRun.statuses(), &{Atom.to_string(&1), &1})

  @impl true
  def run(actor, input, opts) do
    page =
      Page.opts(input) ++
        [status: input.status && Map.fetch!(@statuses, input.status), mine: input.mine == true]

    with {:ok, {runs, next}} <- Ket.Agent.list(actor, opts[:target], page),
         do: {:ok, %{runs: Enum.map(runs, &Schemas.run_view/1), next: next}}
  end
end

defmodule Ket.Ops.Agent.EventsList do
  @moduledoc "Op `agent.events_list` (07 §5.1 API runs, §5.12 replay)."
  alias Ket.Ops.Agent.Schemas
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AgentEventsListInput",
      type: :object,
      properties: %{
        env_id: %Schema{type: :string, description: "Environment id (`env_...`)"},
        run_id: %Schema{type: :string, description: "`agr_...`"},
        after_seq: %Schema{
          type: :integer,
          minimum: 0,
          description: "events after this seq (default 0)"
        },
        limit: %Schema{type: :integer, minimum: 1, maximum: 500, description: "default 200"}
      },
      required: [:env_id, :run_id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AgentEventsListOutput",
      type: :object,
      properties: %{
        run: Schemas.Run,
        events: %Schema{type: :array, items: Schemas.Event},
        last_seq: %Schema{type: :integer, description: "pass as after_seq to read on"}
      }
    })
  end

  use Ket.Op,
    name: "agent.events_list",
    summary: "Read an agent run's events",
    description: """
    The run's persisted events after after_seq, ascending: run.status, msg.user, text.done (completed text
    blocks), tool.start and tool.result (each tool call with timing), proposal.created, plan.updated, ask, usage
    (tokens and cost per model turn) and error. Poll with the returned last_seq as after_seq until the run status is
    no longer running; the dashboard gets the same events live on the agent:<run_id> channel.
    """,
    permission: "agent:read",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/environments/:env_id/agent/runs/:run_id/events"},
    risk: :read,
    toolset: :agent,
    exposure: [:rest, :mcp],
    examples: [
      %{
        input: %{
          env_id: "env_01h455vb4pex5vsknk084sn02q",
          run_id: "agr_01h455vb4pex5vsknk084sn02q",
          after_seq: 2
        },
        output: %{
          run: Schemas.run_example(%{status: "completed", last_seq: 4, turns: 1}),
          events: [
            %{
              seq: 3,
              at: 1_795_000_000_000,
              type: "text.done",
              payload: %{"block_id" => "b1", "text" => "No flag changed this week.", "turn" => 1}
            },
            %{
              seq: 4,
              at: 1_795_000_000_010,
              type: "run.status",
              payload: %{"status" => "completed"}
            }
          ],
          last_seq: 4
        },
        note: "read on from seq 2"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    after_seq = input.after_seq || 0

    with {:ok, {run, events}} <-
           Ket.Agent.events(actor, opts[:target], input.run_id, after_seq, input.limit || 200) do
      last = if events == [], do: after_seq, else: List.last(events).seq
      {:ok, %{run: Schemas.run_view(run), events: events, last_seq: last}}
    end
  end
end

defmodule Ket.Ops.Agent.ResultsGet do
  @moduledoc "Op `agent.results_get` (07 §5.11): a stored tool result of a run, the values its UiBlocks draw."
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AgentResultsGetInput",
      type: :object,
      properties: %{
        env_id: %Schema{type: :string, description: "Environment id (`env_...`)"},
        run_id: %Schema{type: :string, description: "`agr_...`"},
        ref: %Schema{
          type: :string,
          pattern: "^res_[0-9]{1,6}$",
          description: "the result handle (`res_<n>`) a block's resultRef or a tool.result names"
        }
      },
      required: [:env_id, :run_id, :ref],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AgentResultsGetOutput",
      type: :object,
      properties: %{
        run_id: %Schema{type: :string},
        ref: %Schema{type: :string},
        result: %Schema{
          type: :object,
          additionalProperties: true,
          description:
            "the tool's full output (sql.query, insights.query, insights.transforms.test, ...)"
        },
        size: %Schema{type: :integer, description: "bytes of the stored JSON"}
      },
      required: [:run_id, :ref, :result, :size]
    })
  end

  use Ket.Op,
    name: "agent.results_get",
    summary: "Read a stored result of an agent run",
    description: """
    The full output of one tool call of a run, by its result handle (res_<n>): the values a chart, table or stat
    block with that resultRef draws (07 §5.11), so a block's numbers always come from the server, never from text
    the model wrote. sql_query, insights_query and insights_transforms_test results are always stored; other
    results only when larger than 16 000 characters. Same visibility as agent.events_list.
    """,
    permission: "agent:read",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/environments/:env_id/agent/runs/:run_id/results/:ref"},
    risk: :read,
    toolset: :agent,
    exposure: [:rest, :mcp],
    examples: [
      %{
        input: %{
          env_id: "env_01h455vb4pex5vsknk084sn02q",
          run_id: "agr_01h455vb4pex5vsknk084sn02q",
          ref: "res_1"
        },
        output: %{
          run_id: "agr_01h455vb4pex5vsknk084sn02q",
          ref: "res_1",
          result: %{
            columns: [%{name: "week", type: "Date"}, %{name: "median_days", type: "Float64"}],
            rows: [["2026-03-02", 4.5]]
          },
          size: 96
        },
        note: "the rows a table block draws"
      }
    ]

  @impl true
  def run(actor, input, opts), do: Ket.Agent.result(actor, opts[:target], input.run_id, input.ref)
end

defmodule Ket.Ops.Agent.SettingsGet do
  @moduledoc "Op `agent.settings_get` (07 §5.2, Settings → Agent)."
  alias Ket.Ops.Agent.Schemas
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AgentSettingsGetInput",
      type: :object,
      properties: %{env_id: %Schema{type: :string, description: "Environment id (`env_...`)"}},
      required: [:env_id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "agent.settings_get",
    summary: "Get the agent's Fast and Smart models",
    description: """
    The models behind the agent's modes in this environment (OD-66): smart and fast (the member picks one per run)
    and small (titles, summaries). Each is a reserved model alias (ket.agent.smart, ket.agent.fast,
    ket.agent.small): source alias when mapped here, default when it uses the first connected provider's default
    (Anthropic claude-opus-5-5 / claude-sonnet-5-5, OpenAI sol-6.2 / terra-6.1, Gemini gemini-4-neon /
    gemini-3.8-flash, OpenRouter the same as Gemini / OpenAI). available is false with error when no provider can
    serve the mode.
    """,
    permission: "agent:read",
    scope: :environment,
    input: Input,
    output: Schemas.Settings,
    http: {:get, "/api/v1/environments/:env_id/agent/settings"},
    risk: :read,
    toolset: :agent,
    exposure: [:rest, :mcp],
    examples: [
      %{
        input: %{env_id: "env_01h455vb4pex5vsknk084sn02q"},
        output: %{
          smart: Schemas.model_example("smart", "claude-opus-5-5"),
          fast: Schemas.model_example("fast", "claude-sonnet-5-5"),
          small: Schemas.model_example("small", "claude-haiku-5-5")
        },
        note: "Anthropic defaults"
      }
    ]

  @impl true
  def run(_actor, _input, opts),
    do: {:ok, opts[:target].env_id |> Ket.Agent.settings() |> Schemas.settings_view()}
end

defmodule Ket.Ops.Agent.SettingsUpdate do
  @moduledoc "Op `agent.settings_update` (07 §5.2, §2.2: human only)."
  alias Ket.Ops.Agent.Schemas
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AgentSettingsUpdateInput",
      type: :object,
      properties: %{
        env_id: %Schema{type: :string, description: "Environment id (`env_...`)"},
        smart: Schemas.target_input(),
        fast: Schemas.target_input(),
        small: Schemas.target_input()
      },
      required: [:env_id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "agent.settings_update",
    summary: "Set the agent's Fast and Smart models",
    description: """
    Points the agent's modes at models in this environment (Settings → Agent, OD-66): smart, fast and small each
    take {provider_id, upstream_model} (written as the env mapping of the reserved alias ket.agent.<mode>, so
    routing, fallbacks and observability apply) or null to go back to the provider default. Omitted modes keep
    their setting. Returns the resulting settings as agent.settings_get does. Human only: models cannot call it.
    """,
    permission: "agent:admin",
    scope: :environment,
    input: Input,
    output: Schemas.Settings,
    http: {:put, "/api/v1/environments/:env_id/agent/settings"},
    risk: :write,
    toolset: :agent,
    exposure: [:rest],
    examples: [
      %{
        input: %{
          env_id: "env_01h455vb4pex5vsknk084sn02q",
          fast: %{
            provider_id: "prv_01h455vb4pex5vsknk084sn02q",
            upstream_model: "claude-haiku-5-5"
          }
        },
        output: %{
          smart: Schemas.model_example("smart", "claude-opus-5-5"),
          fast: Map.put(Schemas.model_example("fast", "claude-haiku-5-5"), :source, "alias"),
          small: Schemas.model_example("small", "claude-haiku-5-5")
        },
        note: "a cheaper Fast model"
      }
    ]

  # the alias writes commit in their own transactions so the snapshot is fresh for the answer
  @impl true
  def prepare(_actor, input, opts) do
    env_id = opts[:target].env_id

    changes =
      input
      |> Ket.Op.params()
      |> Map.merge(Ket.Op.nulls(opts, [:smart, :fast, :small]))
      |> Map.take([:smart, :fast, :small])
      |> Map.new(fn {k, v} -> {Atom.to_string(k), target(v)} end)

    with :ok <- Ket.Agent.update_settings(env_id, changes),
         do: {:ok, Keyword.merge(opts, result: Ket.Agent.settings(env_id), changes: changes)}
  end

  defp target(nil), do: nil

  defp target(v),
    do: %{
      "provider_id" => v[:provider_id] || v["provider_id"],
      "upstream_model" => v[:upstream_model] || v["upstream_model"]
    }

  @impl true
  def run(actor, input, opts) do
    case opts[:result] do
      nil ->
        with {:ok, opts} <- prepare(actor, input, opts), do: run(actor, input, opts)

      settings ->
        {:ok, Schemas.settings_view(settings),
         Map.new(opts[:changes], fn {k, v} -> {k, [nil, v]} end)}
    end
  end
end

defmodule Ket.Ops.Agent.ProposalsDecide do
  @moduledoc "Op `agent.proposals_decide` (07 §5.7, #111: approval cards; human only)."
  alias Ket.Ops.Agent.Schemas
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AgentProposalsDecideInput",
      type: :object,
      properties: %{
        env_id: %Schema{type: :string, description: "Environment id (`env_...`)"},
        run_id: %Schema{type: :string, description: "`agr_...`"},
        proposal_id: %Schema{
          type: :string,
          description:
            "`prp_...` of a pending card, `wsp_...` of a workspace proposal or `wsc_...` of a dashboard-side tool"
        },
        decision: %Schema{type: :string, enum: ["approve", "reject"]},
        note: %Schema{
          type: :string,
          maxLength: 500,
          description: "why (told to the agent on reject)"
        },
        confirm: %Schema{
          type: :string,
          maxLength: 200,
          description: "the environment slug, typed to approve an irreversible change"
        },
        output: %Schema{
          type: :object,
          properties: %{
            text: %Schema{type: :string, maxLength: 32_000},
            image: %Schema{
              type: :string,
              maxLength: 2_000_000,
              description: "a PNG, JPEG or WebP data URL"
            }
          },
          required: [:text],
          additionalProperties: false,
          description:
            "a dashboard-side tool card (`wsc_...`): what the tool returned, given to the agent as its result"
        }
      },
      required: [:env_id, :run_id, :proposal_id, :decision],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "agent.proposals_decide",
    summary: "Approve or reject an agent's proposed change",
    description: """
    The run's member decides one pending card of their agent run (07 §5.7). approve applies the change as the agent
    on the member's behalf (audited with the proposal id; an irreversible change also needs confirm = the
    environment slug) and records how to undo it; reject answers the agent "not applied" with the note. Once no
    card of the turn is pending, the run continues with the results. A workspace proposal (`wsp_...`, the agent's
    workspace_propose for the SQL editor, the query builder or the UI Kit editor) changes nothing here: approve
    tells the agent the member accepted it into the page, which the dashboard applies. A dashboard-side tool card
    (`wsc_...`, ui_preview_snapshot or ui_a11y_check, 19 §12) is answered by the open editor: approve with output
    {text, image} as the tool's result, reject when it cannot run. Member dashboard sessions only: models, keys
    and tokens cannot decide.
    """,
    permission: "agent:write",
    scope: :environment,
    input: Input,
    output: Schemas.Run,
    http:
      {:post, "/api/v1/environments/:env_id/agent/runs/:run_id/proposals/:proposal_id/decide"},
    risk: :write,
    toolset: :agent,
    exposure: [:rest],
    examples: [
      %{
        input: %{
          env_id: "env_01h455vb4pex5vsknk084sn02q",
          run_id: "agr_01h455vb4pex5vsknk084sn02q",
          proposal_id: "prp_01h455vb4pex5vsknk084sn02q",
          decision: "approve"
        },
        output: Schemas.run_example(%{turns: 2, tool_calls: 2, last_seq: 12}),
        note: "approve a card"
      }
    ]

  @impl true
  def prepare(actor, input, opts) do
    decision = if input.decision == "approve", do: :approve, else: :reject
    extra = %{note: input.note, confirm: input.confirm, output: input.output}

    with {:ok, run} <-
           Ket.Agent.decide(
             actor,
             opts[:target],
             input.run_id,
             input.proposal_id,
             decision,
             extra
           ),
         do: {:ok, Keyword.put(opts, :result, run)}
  end

  @impl true
  def run(actor, input, opts) do
    case opts[:result] do
      nil ->
        with {:ok, opts} <- prepare(actor, input, opts), do: run(actor, input, opts)

      run ->
        {:ok, Schemas.run_view(run),
         %{
           run_id: [nil, run.id],
           proposal_id: [nil, input.proposal_id],
           decision: [nil, input.decision]
         }}
    end
  end
end

defmodule Ket.Ops.Agent.ProposalsUndo do
  @moduledoc "Op `agent.proposals_undo` (07 §5.7 undo, #111; human only)."
  alias Ket.Ops.Agent.Schemas
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AgentProposalsUndoInput",
      type: :object,
      properties: %{
        env_id: %Schema{type: :string, description: "Environment id (`env_...`)"},
        run_id: %Schema{type: :string, description: "`agr_...`"},
        proposal_id: %Schema{type: :string, description: "`prp_...` of an applied card"},
        confirm: %Schema{
          type: :string,
          maxLength: 200,
          description:
            "the environment slug, typed to undo with a destructive or irreversible inverse"
        }
      },
      required: [:env_id, :run_id, :proposal_id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "agent.proposals_undo",
    summary: "Undo a change an agent applied",
    description: """
    Reverts an applied card of the member's agent run (07 §5.7): its inverse call, recorded when it was applied
    (a create is archived or deleted, an archive restored, a soft delete restored within its window), runs as a new
    card approved by this request, and the original becomes undone. An inverse Op of risk destructive or
    irreversible also needs confirm = the environment slug. Refused for changes that cannot be undone, ones already
    undone and while the run is working. Member dashboard sessions only.
    """,
    permission: "agent:write",
    scope: :environment,
    input: Input,
    output: Schemas.Run,
    http: {:post, "/api/v1/environments/:env_id/agent/runs/:run_id/proposals/:proposal_id/undo"},
    risk: :write,
    toolset: :agent,
    exposure: [:rest],
    examples: [
      %{
        input: %{
          env_id: "env_01h455vb4pex5vsknk084sn02q",
          run_id: "agr_01h455vb4pex5vsknk084sn02q",
          proposal_id: "prp_01h455vb4pex5vsknk084sn02q"
        },
        output: Schemas.run_example(%{status: "completed", turns: 3, last_seq: 15}),
        note: "undo an applied change"
      }
    ]

  @impl true
  def prepare(actor, input, opts) do
    with {:ok, run} <-
           Ket.Agent.undo(actor, opts[:target], input.run_id, input.proposal_id, input.confirm),
         do: {:ok, Keyword.put(opts, :result, run)}
  end

  @impl true
  def run(actor, input, opts) do
    case opts[:result] do
      nil ->
        with {:ok, opts} <- prepare(actor, input, opts), do: run(actor, input, opts)

      run ->
        {:ok, Schemas.run_view(run),
         %{run_id: [nil, run.id], proposal_id: [nil, input.proposal_id]}}
    end
  end
end

defmodule Ket.Ops.Agent.RunsUpdate do
  @moduledoc "Op `agent.runs_update` (07 §5.13 run header: rename, share)."
  alias Ket.Ops.Agent.Schemas
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AgentRunsUpdateInput",
      type: :object,
      properties: %{
        env_id: %Schema{type: :string, description: "Environment id (`env_...`)"},
        run_id: %Schema{type: :string, description: "`agr_...`"},
        title: %Schema{type: :string, minLength: 1, maxLength: 200},
        shared: %Schema{
          type: :boolean,
          description: "true: every project member with agent:read sees the run"
        }
      },
      required: [:env_id, :run_id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "agent.runs_update",
    summary: "Rename or share an agent run",
    description: """
    Changes the member's own agent run: title (the history shows it) and shared (true lets every project member
    with agent:read read the run and its events; only the owner can still message it). Omitted fields keep their
    value.
    """,
    permission: "agent:read",
    scope: :environment,
    input: Input,
    output: Schemas.Run,
    http: {:patch, "/api/v1/environments/:env_id/agent/runs/:run_id"},
    risk: :write,
    toolset: :agent,
    exposure: [:rest],
    examples: [
      %{
        input: %{
          env_id: "env_01h455vb4pex5vsknk084sn02q",
          run_id: "agr_01h455vb4pex5vsknk084sn02q",
          shared: true
        },
        output: Schemas.run_example(%{status: "completed", shared: true}),
        note: "share a run"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    attrs = input |> Ket.Op.params() |> Map.take([:title, :shared])

    with {:ok, run} <- Ket.Agent.update(actor, opts[:target], input.run_id, attrs) do
      changes =
        attrs |> Map.new(fn {k, v} -> {k, [nil, v]} end) |> Map.put(:run_id, [nil, run.id])

      {:ok, Schemas.run_view(run), changes}
    end
  end
end
