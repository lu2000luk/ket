defmodule Ket.Ops.AI.RuleSchemas do
  @moduledoc false
  alias Ket.AI.RoutingRules
  alias OpenApiSpex.Schema

  @ts "2026-03-01T10:00:00.000Z"
  @env "env_01h455vb4pex5vsknk084sn02q"
  @rtr "rtr_01h455vb4pex5vsknk084sn02q"

  def ids, do: %{env_id: @env, id: @rtr}

  @doc false
  # the env event `ai.routing_changed` (automatic `ai_routing` annotations, 22 §19)
  def changed(actor, env_id, change, id, name, summary),
    do:
      :ok =
        Ket.Webhooks.enqueue("ai.routing_changed", env_id, actor, %{
          change: change,
          id: id,
          name: name,
          summary: summary
        })

  def env, do: %Schema{type: :string, description: "Environment id (`env_...`)"}
  def rule_ref, do: %Schema{type: :string, description: "Routing rule id (`rtr_...`)"}

  def when_expr,
    do: %Schema{
      type: :string,
      maxLength: 4096,
      description:
        "KEX over request.{model, format, kind, messages_length, est_input_tokens, has_tools, has_images, stream, properties.*}, user.{id, appId, props.*, cohorts}, inCohort(), client, key.{name, kind}, conversation.{length, tokens}, spending.*, user.spending.*, flag(\"key\")"
    }

  def action,
    do: %Schema{
      type: :object,
      additionalProperties: false,
      description:
        "{route: alias | ket.auto | <provider>/<model>, params?} | {params} | {deny: code, message?}",
      properties: %{
        route: %Schema{type: :string, maxLength: 512},
        params: %Schema{type: :object, additionalProperties: true},
        deny: %Schema{type: :string, enum: RoutingRules.deny_codes()},
        message: %Schema{type: :string, maxLength: 500}
      }
    }

  def view(r),
    do: %{
      id: r.id,
      env_id: r.env_id,
      position: r.position,
      name: r.name,
      when: r.when_expr,
      then: r.action,
      enabled: r.enabled,
      inserted_at: r.inserted_at,
      updated_at: r.updated_at
    }

  def example(extra \\ %{}),
    do:
      Map.merge(
        %{
          id: @rtr,
          env_id: @env,
          position: 0,
          name: "long prompts to the big model",
          when: "request.est_input_tokens > 50000",
          then: %{route: "smart"},
          enabled: true,
          inserted_at: @ts,
          updated_at: @ts
        },
        extra
      )
end

defmodule Ket.Ops.AI.RoutingRule do
  @moduledoc false
  require OpenApiSpex
  alias Ket.Ops.AI.RuleSchemas, as: S
  alias OpenApiSpex.Schema

  OpenApiSpex.schema(%{
    title: "AiRoutingRule",
    type: :object,
    description:
      "an env routing rule (04 §7.2): the first enabled rule whose `when` holds applies `then`",
    properties: %{
      id: %Schema{type: :string},
      env_id: %Schema{type: :string},
      position: %Schema{type: :integer, description: "evaluation order, 0 first"},
      name: %Schema{type: :string},
      when: S.when_expr(),
      then: S.action(),
      enabled: %Schema{type: :boolean},
      inserted_at: %Schema{type: :string, format: :"date-time"},
      updated_at: %Schema{type: :string, format: :"date-time"}
    }
  })
end

defmodule Ket.Ops.AI.RoutingRules.List do
  @moduledoc "Op `ai_routing_rules.list` (04 §7.2, §18.1)."
  alias Ket.AI.RoutingRules
  alias Ket.Ops.AI.RoutingRule
  alias Ket.Ops.AI.RuleSchemas, as: S
  alias Ket.Ops.Page
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AiRoutingRulesListInput",
      type: :object,
      properties: Map.merge(%{env_id: S.env()}, Page.input()),
      required: [:env_id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AiRoutingRulesListOutput",
      type: :object,
      properties: %{rules: %Schema{type: :array, items: RoutingRule}, next: Page.next()}
    })
  end

  use Ket.Op,
    name: "ai_routing_rules.list",
    summary: "List AI routing rules",
    description: """
    Lists an environment's AI routing rules in evaluation order (04 §7.2): stage 2 of the routing pipeline, after the
    requested model resolves and before the initialPickModel hook. The first enabled rule whose `when` (KEX) holds
    applies its `then`: route to another alias (or ket.auto), set request params, or deny. Paged by `limit` and
    `after`.
    """,
    permission: "ai:read",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/environments/:env_id/ai/routing-rules"},
    risk: :read,
    toolset: :ai,
    examples: [
      %{
        input: %{env_id: S.ids().env_id},
        output: %{rules: [S.example()], next: nil},
        note: "every rule of the environment"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, {rows, next}} <- RoutingRules.list(opts[:target].env_id, Page.opts(input)),
         do: {:ok, %{rules: Enum.map(rows, &S.view/1), next: next}}
  end
end

defmodule Ket.Ops.AI.RoutingRules.Get do
  @moduledoc "Op `ai_routing_rules.get` (04 §7.2)."
  alias Ket.AI.RoutingRules
  alias Ket.Ops.AI.RoutingRule
  alias Ket.Ops.AI.RuleSchemas, as: S

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AiRoutingRulesGetInput",
      type: :object,
      properties: %{env_id: S.env(), rule: S.rule_ref()},
      required: [:env_id, :rule],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "ai_routing_rules.get",
    summary: "Get an AI routing rule",
    description: "Reads one routing rule of the environment by id.",
    permission: "ai:read",
    scope: :environment,
    input: Input,
    output: RoutingRule,
    http: {:get, "/api/v1/environments/:env_id/ai/routing-rules/:rule"},
    risk: :read,
    toolset: :ai,
    examples: [
      %{input: %{env_id: S.ids().env_id, rule: S.ids().id}, output: S.example(), note: "by id"}
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, r} <- RoutingRules.get(opts[:target].env_id, input.rule),
         do: {:ok, S.view(r)}
  end
end

defmodule Ket.Ops.AI.RoutingRules.Create do
  @moduledoc "Op `ai_routing_rules.create` (04 §7.2)."
  alias Ket.AI.RoutingRules
  alias Ket.Ops.AI.RoutingRule
  alias Ket.Ops.AI.RuleSchemas, as: S
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AiRoutingRulesCreateInput",
      type: :object,
      properties: %{
        env_id: S.env(),
        name: %Schema{type: :string, minLength: 1, maxLength: 200},
        when: S.when_expr(),
        then: S.action(),
        enabled: %Schema{type: :boolean, description: "default true"},
        position: %Schema{
          type: :integer,
          minimum: 0,
          description: "0-based; default last; later rules move down"
        }
      },
      required: [:env_id, :name, :when, :then],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "ai_routing_rules.create",
    summary: "Create an AI routing rule",
    description: """
    Adds a routing rule to the environment (04 §7.2). `when` is KEX over the routing variables (request facts,
    user props and cohorts, client, key, conversation, spending, `flag("key")`); `then` is `{route}` (an alias of the
    project, ket.auto or a direct `<provider>/<model>`, optionally with `params`), `{params}` (request fields set
    over the client's, not model or stream) or `{deny, message?}` (model_not_allowed, forbidden, rate_limited,
    budget_exceeded, guardrail_blocked, invalid_input). A bad expression is invalid_input with line and column. At
    most 200 rules per environment.
    """,
    permission: "ai:write",
    scope: :environment,
    input: Input,
    output: RoutingRule,
    http: {:post, "/api/v1/environments/:env_id/ai/routing-rules"},
    risk: :write,
    toolset: :ai,
    confirm: :production,
    undo: {:inverse, "ai_routing_rules.delete"},
    examples: [
      %{
        input: %{
          env_id: S.ids().env_id,
          name: "long prompts to the big model",
          when: "request.est_input_tokens > 50000",
          then: %{route: "smart"}
        },
        output: S.example(),
        note: "route long prompts"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    attrs = Ket.Op.params(input) |> Map.drop([:env_id])

    with {:ok, r} <- RoutingRules.create(opts[:target].env_id, attrs) do
      view = S.view(r)
      S.changed(actor, r.env_id, "rule_created", r.id, r.name, "rule #{r.name} created")
      {:ok, view, %{name: [nil, r.name], when: [nil, r.when_expr], then: [nil, r.action]}}
    end
  end
end

defmodule Ket.Ops.AI.RoutingRules.Update do
  @moduledoc "Op `ai_routing_rules.update` (04 §7.2)."
  alias Ket.AI.RoutingRules
  alias Ket.Ops.AI.RoutingRule
  alias Ket.Ops.AI.RuleSchemas, as: S
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AiRoutingRulesUpdateInput",
      type: :object,
      properties: %{
        env_id: S.env(),
        rule: S.rule_ref(),
        name: %Schema{type: :string, minLength: 1, maxLength: 200},
        when: S.when_expr(),
        then: S.action(),
        enabled: %Schema{type: :boolean}
      },
      required: [:env_id, :rule],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "ai_routing_rules.update",
    summary: "Update an AI routing rule",
    description: """
    Changes a routing rule's name, when, then or enabled flag; omitted fields keep their values. Use
    ai_routing_rules.reorder to move it.
    """,
    permission: "ai:write",
    scope: :environment,
    input: Input,
    output: RoutingRule,
    http: {:patch, "/api/v1/environments/:env_id/ai/routing-rules/:rule"},
    risk: :write,
    toolset: :ai,
    confirm: :production,
    undo: :none,
    examples: [
      %{
        input: %{env_id: S.ids().env_id, rule: S.ids().id, enabled: false},
        output: S.example(%{enabled: false}),
        note: "turn a rule off"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    attrs = Ket.Op.params(input) |> Map.drop([:env_id, :rule])

    with {:ok, r, changes} <- RoutingRules.update(opts[:target].env_id, input.rule, attrs) do
      if changes != %{},
        do: S.changed(actor, r.env_id, "rule_updated", r.id, r.name, "rule #{r.name} updated")

      {:ok, S.view(r), changes}
    end
  end
end

defmodule Ket.Ops.AI.RoutingRules.Delete do
  @moduledoc "Op `ai_routing_rules.delete` (04 §7.2)."
  alias Ket.AI.RoutingRules
  alias Ket.Ops.AI.RoutingRule
  alias Ket.Ops.AI.RuleSchemas, as: S

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AiRoutingRulesDeleteInput",
      type: :object,
      properties: %{env_id: S.env(), rule: S.rule_ref()},
      required: [:env_id, :rule],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "ai_routing_rules.delete",
    summary: "Delete an AI routing rule",
    description: "Deletes a routing rule; the rules after it move up one place.",
    permission: "ai:write",
    scope: :environment,
    input: Input,
    output: RoutingRule,
    http: {:delete, "/api/v1/environments/:env_id/ai/routing-rules/:rule"},
    risk: :destructive,
    toolset: :ai,
    confirm: :production,
    undo: :irreversible,
    examples: [
      %{input: %{env_id: S.ids().env_id, rule: S.ids().id}, output: S.example(), note: "remove"}
    ]

  @impl true
  def run(actor, input, opts) do
    with {:ok, r} <- RoutingRules.delete(opts[:target].env_id, input.rule) do
      S.changed(actor, r.env_id, "rule_deleted", r.id, r.name, "rule #{r.name} deleted")
      {:ok, S.view(r), %{name: [r.name, nil]}}
    end
  end
end

defmodule Ket.Ops.AI.RoutingRules.Reorder do
  @moduledoc "Op `ai_routing_rules.reorder` (04 §7.2)."
  alias Ket.AI.RoutingRules
  alias Ket.Ops.AI.RoutingRule
  alias Ket.Ops.AI.RuleSchemas, as: S
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AiRoutingRulesReorderInput",
      type: :object,
      properties: %{
        env_id: S.env(),
        ids: %Schema{
          type: :array,
          items: %Schema{type: :string},
          maxItems: 200,
          description: "every rule id of the environment, in the new order"
        }
      },
      required: [:env_id, :ids],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AiRoutingRulesReorderOutput",
      type: :object,
      properties: %{rules: %Schema{type: :array, items: RoutingRule}}
    })
  end

  use Ket.Op,
    name: "ai_routing_rules.reorder",
    summary: "Reorder AI routing rules",
    description: """
    Sets the evaluation order of the environment's routing rules: `ids` lists every rule exactly once, first
    evaluated first.
    """,
    permission: "ai:write",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:put, "/api/v1/environments/:env_id/ai/routing-rules/order"},
    risk: :write,
    toolset: :ai,
    confirm: :production,
    undo: :none,
    examples: [
      %{
        input: %{env_id: S.ids().env_id, ids: [S.ids().id]},
        output: %{rules: [S.example()]},
        note: "one rule"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    env = opts[:target].env_id

    with {:ok, rules} <- RoutingRules.reorder(env, input.ids) do
      S.changed(actor, env, "rules_reordered", nil, nil, "routing rules reordered")
      {:ok, %{rules: Enum.map(rules, &S.view/1)}, %{order: [nil, input.ids]}}
    end
  end
end
