defmodule Ket.Ops.AI.Budget do
  @moduledoc false
  require OpenApiSpex
  alias OpenApiSpex.Schema

  @env "env_01h455vb4pex5vsknk084sn02q"
  @id "bdg_01h455vb4pex5vsknk084sn02q"

  OpenApiSpex.schema(%{
    title: "AiBudget",
    type: :object,
    description: "an AI budget (04 §10.2)",
    properties: %{
      id: %Schema{type: :string},
      env_id: %Schema{type: :string},
      name: %Schema{type: :string},
      scope: %Schema{type: :string, enum: ["env", "key", "user", "alias", "cohort"]},
      scope_id: %Schema{type: :string, nullable: true},
      period: %Schema{type: :string, enum: ["minute", "hour", "day", "week", "month", "year"]},
      limit_cost_micros: %Schema{type: :integer, nullable: true},
      limit_tokens: %Schema{type: :integer, nullable: true},
      action: %Schema{type: :string},
      mode: %Schema{type: :string, enum: ["soft", "strict"]},
      alert_thresholds: %Schema{type: :array, items: %Schema{type: :integer}},
      enabled: %Schema{type: :boolean},
      inserted_at: %Schema{type: :string, format: :"date-time"},
      updated_at: %Schema{type: :string, format: :"date-time"}
    }
  })

  @doc false
  def view(b),
    do: %{
      id: b.id,
      env_id: b.env_id,
      name: b.name,
      scope: to_string(b.scope),
      scope_id: b.scope_id,
      period: to_string(b.period),
      limit_cost_micros: b.limit_cost_micros,
      limit_tokens: b.limit_tokens,
      action: b.action,
      mode: to_string(b.mode),
      alert_thresholds: b.alert_thresholds,
      enabled: b.enabled,
      inserted_at: b.inserted_at,
      updated_at: b.updated_at
    }

  @doc false
  def ids, do: %{env_id: @env, id: @id}

  @doc false
  def example(extra \\ %{}),
    do:
      Map.merge(
        %{
          id: @id,
          env_id: @env,
          name: "monthly cap",
          scope: "env",
          scope_id: nil,
          period: "month",
          limit_cost_micros: 100_000_000,
          limit_tokens: nil,
          action: "block",
          mode: "soft",
          alert_thresholds: [50, 80, 100],
          enabled: true,
          inserted_at: "2026-03-01T10:00:00.000Z",
          updated_at: "2026-03-01T10:00:00.000Z"
        },
        extra
      )

  @doc false
  def fields,
    do: %{
      name: %Schema{type: :string, minLength: 1, maxLength: 120},
      scope: %Schema{
        type: :string,
        enum: ["env", "key", "user", "alias", "cohort"],
        description: "what the budget measures"
      },
      scope_id: %Schema{
        type: :string,
        nullable: true,
        description:
          "env: empty; key: key_ id (empty = each key on its own); user: app user id or usr_ id (empty = each " <>
            "user on its own); alias: slug or mdl_ id; cohort: coh_ id (each member on their own)"
      },
      period: %Schema{type: :string, enum: ["minute", "hour", "day", "week", "month", "year"]},
      limit_cost_micros: %Schema{type: :integer, minimum: 1, nullable: true},
      limit_tokens: %Schema{type: :integer, minimum: 1, nullable: true},
      action: %Schema{
        type: :string,
        pattern: "^(block|notify|downgrade:.+)$",
        description: "block (402), notify, or downgrade:<model> (default block)"
      },
      mode: %Schema{type: :string, enum: ["soft", "strict"]},
      alert_thresholds: %Schema{
        type: :array,
        maxItems: 10,
        items: %Schema{type: :integer, minimum: 1, maximum: 1000}
      },
      enabled: %Schema{type: :boolean}
    }

  @doc false
  def env_id, do: %Schema{type: :string, description: "Environment id (`env_...`)"}

  @doc false
  def id, do: %Schema{type: :string, description: "budget id (`bdg_...`)"}

  @doc false
  def changes(old, new) do
    for k <- [
          :name,
          :scope,
          :scope_id,
          :period,
          :limit_cost_micros,
          :limit_tokens,
          :action,
          :mode,
          :alert_thresholds,
          :enabled
        ],
        Map.get(old, k) != Map.get(new, k),
        into: %{},
        do: {k, [Map.get(old, k), Map.get(new, k)]}
  end
end

defmodule Ket.Ops.AI.Budgets.List do
  @moduledoc "Op `ai_budgets.list` (04 §10.2, §18.1)."
  alias Ket.AI.Budgets
  alias Ket.Ops.AI.Budget
  alias Ket.Ops.Page
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AiBudgetsListInput",
      type: :object,
      properties: Map.merge(%{env_id: Budget.env_id()}, Page.input()),
      required: [:env_id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AiBudgetsListOutput",
      type: :object,
      properties: %{budgets: %Schema{type: :array, items: Budget}, next: Page.next()}
    })
  end

  use Ket.Op,
    name: "ai_budgets.list",
    summary: "List AI budgets",
    description: """
    Lists the environment's AI budgets: cost and/or token limits per calendar window (minute to year, in the
    project timezone) on the environment, a key, a user, an alias or a cohort, with their action when used up
    (block with 402 budget_exceeded, notify, or downgrade to another model), mode (soft or strict) and alert
    thresholds. Paged by id with limit (default 50) and after.
    """,
    permission: "ai:read",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/environments/:env_id/ai/budgets"},
    risk: :read,
    toolset: :ai,
    examples: [
      %{
        input: %{env_id: Budget.ids().env_id},
        output: %{budgets: [Budget.example()], next: nil},
        note: "every budget"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, {rows, next}} <-
           Budgets.list_budgets(opts[:target].env_id, Page.opts(input)),
         do: {:ok, %{budgets: Enum.map(rows, &Budget.view/1), next: next}}
  end
end

defmodule Ket.Ops.AI.Budgets.Get do
  @moduledoc "Op `ai_budgets.get` (04 §10.2)."
  alias Ket.AI.Budgets
  alias Ket.Ops.AI.Budget

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AiBudgetsGetInput",
      type: :object,
      properties: %{env_id: Budget.env_id(), id: Budget.id()},
      required: [:env_id, :id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "ai_budgets.get",
    summary: "Read an AI budget",
    description: "Reads one AI budget of the environment by id (`bdg_...`).",
    permission: "ai:read",
    scope: :environment,
    input: Input,
    output: Budget,
    http: {:get, "/api/v1/environments/:env_id/ai/budgets/:id"},
    risk: :read,
    toolset: :ai,
    examples: [%{input: Budget.ids(), output: Budget.example(), note: "one budget"}]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, b} <- Budgets.get_budget(opts[:target].env_id, input.id),
         do: {:ok, Budget.view(b)}
  end
end

defmodule Ket.Ops.AI.Budgets.Status do
  @moduledoc "Op `ai_budgets.status` (04 §10.2): the budget's current window and spend."
  alias Ket.AI.Budgets
  alias Ket.Ops.AI.Budget
  alias Ket.Ops.AI.Spend, as: S
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AiBudgetsStatusInput",
      type: :object,
      properties: %{env_id: Budget.env_id(), id: Budget.id()},
      required: [:env_id, :id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AiBudgetsStatusOutput",
      type: :object,
      properties: %{
        budget: Budget,
        timezone: %Schema{type: :string},
        window_start: %Schema{type: :string, format: :"date-time"},
        window_end: %Schema{type: :string, format: :"date-time"},
        spent: %Schema{S.value() | nullable: true},
        used_percent: %Schema{type: :integer, nullable: true},
        exceeded: %Schema{type: :boolean, nullable: true}
      }
    })
  end

  use Ket.Op,
    name: "ai_budgets.status",
    summary: "Read an AI budget's live usage",
    description: """
    The budget's current window (start and end in the project timezone) and what it measures in it: requests,
    tokens and cost_micros, used_percent (the larger of cost and tokens against their limits) and whether it is
    used up. spent is null for budgets that measure each key or user on its own (scope_id empty) and for cohort
    budgets; read one counter with ai_spend.current instead.
    """,
    permission: "ai:read",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/environments/:env_id/ai/budgets/:id/status"},
    risk: :read,
    toolset: :ai,
    examples: [
      %{
        input: Budget.ids(),
        output: %{
          budget: Budget.example(),
          timezone: "UTC",
          window_start: "2026-03-01T00:00:00Z",
          window_end: "2026-04-01T00:00:00Z",
          spent: S.example_value("2026-03-01T00:00:00Z", 300, 140_000, 80_500_000),
          used_percent: 80,
          exceeded: false
        },
        note: "80 % of the month's cap used"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    env_id = opts[:target].env_id

    with {:ok, b} <- Budgets.get_budget(env_id, input.id) do
      tz = Ket.AI.Spend.tz(env_id)
      st = Budgets.status(b, tz)
      v = st.spent

      pct =
        v &&
          Enum.max([pct(v.cost_micros, b.limit_cost_micros), pct(v.tokens, b.limit_tokens)])

      {:ok,
       %{
         budget: Budget.view(b),
         timezone: tz,
         window_start: DateTime.from_unix!(st.window_start),
         window_end: DateTime.from_unix!(st.window_end),
         spent:
           v &&
             S.example_value(
               DateTime.from_unix!(st.window_start),
               v.requests,
               v.tokens,
               v.cost_micros
             ),
         used_percent: pct,
         exceeded:
           v &&
             ((b.limit_cost_micros != nil and v.cost_micros >= b.limit_cost_micros) or
                (b.limit_tokens != nil and v.tokens >= b.limit_tokens))
       }}
    end
  end

  defp pct(_v, nil), do: 0
  defp pct(v, limit), do: div(v * 100, limit)
end

defmodule Ket.Ops.AI.Budgets.Create do
  @moduledoc "Op `ai_budgets.create` (04 §10.2)."
  alias Ket.AI.Budgets
  alias Ket.Ops.AI.Budget

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AiBudgetsCreateInput",
      type: :object,
      properties: Map.put(Budget.fields(), :env_id, Budget.env_id()),
      required: [:env_id, :name, :scope, :period],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "ai_budgets.create",
    summary: "Create an AI budget",
    description: """
    Creates an AI budget: limit_cost_micros (micro-USD) and/or limit_tokens per period (minute, hour, day, week,
    month or year, calendar-aligned in the project timezone) on scope env, key, user, alias or cohort (scope_id
    empty for key or user = each one on its own). action when used up: block (402 budget_exceeded, the default),
    notify (alerts only) or downgrade:<model> (route to a cheaper alias or provider/model). mode soft (default)
    checks the live counters before each request (overshoot bounded by in-flight requests plus about 1 s);
    strict also reserves each request's worst case on this node's share of what is left. alert_thresholds
    (default [50,80,100]) send the webhook event ai.budget.threshold once per window. Applies within seconds.
    """,
    permission: "ai:write",
    scope: :environment,
    input: Input,
    output: Budget,
    http: {:post, "/api/v1/environments/:env_id/ai/budgets"},
    risk: :write,
    toolset: :ai,
    confirm: :production,
    undo: {:inverse, "ai_budgets.delete"},
    examples: [
      %{
        input: %{
          env_id: Budget.ids().env_id,
          name: "monthly cap",
          scope: "env",
          period: "month",
          limit_cost_micros: 100_000_000
        },
        output: Budget.example(),
        note: "100 USD a month for the whole environment"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, b} <- Budgets.create_budget(opts[:target].env_id, Ket.Op.params(input)),
         do: {:ok, Budget.view(b), Budget.changes(%{}, Budget.view(b))}
  end
end

defmodule Ket.Ops.AI.Budgets.Update do
  @moduledoc "Op `ai_budgets.update` (04 §10.2)."
  alias Ket.AI.Budgets
  alias Ket.Ops.AI.Budget

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AiBudgetsUpdateInput",
      type: :object,
      properties:
        Budget.fields() |> Map.put(:env_id, Budget.env_id()) |> Map.put(:id, Budget.id()),
      required: [:env_id, :id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "ai_budgets.update",
    summary: "Change an AI budget",
    description: """
    Changes an AI budget; omitted fields are kept (the same fields as ai_budgets.create; enabled false pauses
    it). Counters are not reset: a new limit applies to what the current window already spent. Applies within
    seconds on every node.
    """,
    permission: "ai:write",
    scope: :environment,
    input: Input,
    output: Budget,
    http: {:patch, "/api/v1/environments/:env_id/ai/budgets/:id"},
    risk: :write,
    toolset: :ai,
    confirm: :production,
    idempotent: true,
    examples: [
      %{
        input: Map.put(Budget.ids(), :limit_cost_micros, 200_000_000),
        output: Budget.example(%{limit_cost_micros: 200_000_000}),
        note: "raise the cap"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, {new, old}} <-
           Budgets.update_budget(
             opts[:target].env_id,
             input.id,
             input
             |> Ket.Op.params()
             |> Map.drop([:env_id, :id])
             |> Map.merge(Ket.Op.nulls(opts, [:scope_id, :limit_cost_micros, :limit_tokens]))
           ),
         do: {:ok, Budget.view(new), Budget.changes(Budget.view(old), Budget.view(new))}
  end
end

defmodule Ket.Ops.AI.Budgets.Delete do
  @moduledoc "Op `ai_budgets.delete` (04 §10.2)."
  alias Ket.AI.Budgets
  alias Ket.Ops.AI.Budget

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AiBudgetsDeleteInput",
      type: :object,
      properties: %{env_id: Budget.env_id(), id: Budget.id()},
      required: [:env_id, :id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "ai_budgets.delete",
    summary: "Delete an AI budget",
    description: """
    Deletes an AI budget; requests stop being checked against it within seconds. Virtual keys linked to it
    (budget_id) lose the link. Spend counters are not affected. Cannot be undone.
    """,
    permission: "ai:write",
    scope: :environment,
    input: Input,
    output: Budget,
    http: {:delete, "/api/v1/environments/:env_id/ai/budgets/:id"},
    risk: :destructive,
    toolset: :ai,
    confirm: :destructive,
    undo: :irreversible,
    examples: [%{input: Budget.ids(), output: Budget.example(), note: "drop a budget"}]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, b} <- Budgets.delete_budget(opts[:target].env_id, input.id),
         do: {:ok, Budget.view(b), %{name: [b.name, nil]}}
  end
end
