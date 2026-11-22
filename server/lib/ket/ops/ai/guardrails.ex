defmodule Ket.Ops.AI.Guardrail do
  @moduledoc false
  require OpenApiSpex
  alias OpenApiSpex.Schema

  OpenApiSpex.schema(%{
    title: "AiGuardrail",
    type: :object,
    description: "an environment guardrail (04 §14), run in position order",
    properties: %{
      id: %Schema{type: :string},
      env_id: %Schema{type: :string},
      position: %Schema{type: :integer},
      name: %Schema{type: :string},
      stage: %Schema{type: :string, enum: ["pre", "post"]},
      check_kind: %Schema{
        type: :string,
        enum: [
          "pii",
          "regex_deny",
          "max_input_tokens",
          "max_cost_micros",
          "json_schema",
          "moderation",
          "prompt_injection_heuristic"
        ]
      },
      config: %Schema{type: :object, additionalProperties: true},
      action: %Schema{type: :string},
      applies_to: %Schema{type: :object, additionalProperties: true},
      stream_mode: %Schema{type: :string, enum: ["flag", "buffered"]},
      enabled: %Schema{type: :boolean},
      inserted_at: %Schema{type: :string, format: :"date-time"},
      updated_at: %Schema{type: :string, format: :"date-time"}
    }
  })

  @doc false
  def view(g),
    do: %{
      id: g.id,
      env_id: g.env_id,
      position: g.position,
      name: g.name,
      stage: Atom.to_string(g.stage),
      check_kind: g.check_kind,
      config: g.config,
      action: g.action,
      applies_to: g.applies_to,
      stream_mode: Atom.to_string(g.stream_mode),
      enabled: g.enabled,
      inserted_at: g.inserted_at,
      updated_at: g.updated_at
    }

  @doc false
  def example(extra \\ %{}),
    do:
      Map.merge(
        %{
          id: "grd_01h455vb4pex5vsknk084sn02q",
          env_id: "env_01h455vb4pex5vsknk084sn02q",
          position: 0,
          name: "redact PII",
          stage: "pre",
          check_kind: "pii",
          config: %{"detectors" => ["email", "phone", "card"]},
          action: "redact",
          applies_to: %{},
          stream_mode: "flag",
          enabled: true,
          inserted_at: "2026-03-01T10:00:00.000Z",
          updated_at: "2026-03-01T10:00:00.000Z"
        },
        extra
      )

  @doc false
  def fields,
    do: %{
      name: %Schema{type: :string, minLength: 1, maxLength: 100},
      stage: %Schema{
        type: :string,
        enum: ["pre", "post"],
        description: "pre: on the request; post: on the response"
      },
      check_kind: %Schema{
        type: :string,
        enum: [
          "pii",
          "regex_deny",
          "max_input_tokens",
          "max_cost_micros",
          "json_schema",
          "moderation",
          "prompt_injection_heuristic"
        ]
      },
      config: %Schema{
        type: :object,
        additionalProperties: true,
        description:
          "pii {detectors?, patterns?}; regex_deny {patterns, case_insensitive?}; max_input_tokens {max}; max_cost_micros {max, input_micros_per_mtok, output_micros_per_mtok}; json_schema {schema}; moderation {model? (default ket-guard), mode? classifier|endpoint, categories?, threshold?, system_prompt?, timeout_ms?, on_error? block|allow}; prompt_injection_heuristic {threshold? (0.8), patterns? [regex | {pattern, weight}], roles? (user, tool), classifier_model?, system_prompt?, timeout_ms?, on_error?}"
      },
      action: %Schema{
        type: :string,
        maxLength: 520,
        description: "block | redact (pii, regex_deny) | flag | route:<model> (pre only)"
      },
      applies_to: %Schema{
        type: :object,
        additionalProperties: true,
        description: "{models: [requested model names], keys: [key ids]}; empty = every request"
      },
      stream_mode: %Schema{
        type: :string,
        enum: ["flag", "buffered"],
        description:
          "post checks on streams: flag after the stream (default) or hold the stream and check first"
      },
      enabled: %Schema{type: :boolean}
    }

  @doc false
  # free-form JSON objects reach the context with string keys whatever the caller sent
  def strings(%{} = m), do: Map.new(m, fn {k, v} -> {to_string(k), strings(v)} end)
  def strings(l) when is_list(l), do: Enum.map(l, &strings/1)
  def strings(v), do: v

  @doc false
  def attrs(input) do
    input
    |> Ket.Op.params()
    |> Map.drop([:env_id, :id])
    |> Map.new(fn
      {k, v} when k in [:config, :applies_to] -> {k, strings(v)}
      kv -> kv
    end)
  end
end

defmodule Ket.Ops.AI.Guardrails.List do
  @moduledoc "Op `ai_guardrails.list` (04 §14)."
  alias Ket.AI.Guardrails
  alias Ket.Ops.AI.Guardrail
  alias Ket.Ops.Page
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AiGuardrailsListInput",
      type: :object,
      properties:
        Map.merge(
          %{env_id: %Schema{type: :string, description: "Environment id (`env_...`)"}},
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
      title: "AiGuardrailsListOutput",
      type: :object,
      properties: %{guardrails: %Schema{type: :array, items: Guardrail}, next: Page.next()}
    })
  end

  use Ket.Op,
    name: "ai_guardrails.list",
    summary: "List AI guardrails",
    description: """
    Lists the AI proxy guardrails of this environment in the order they run (position 0 first): pre checks on the
    request (pii, regex_deny, max_input_tokens, max_cost_micros, moderation, prompt_injection_heuristic) and post
    checks on the response (pii, regex_deny, json_schema, moderation), each with its action (block, redact, flag, route:<model>) and applies_to filter. Paged by
    position, limit (default 50) and after.
    """,
    permission: "ai:read",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/environments/:env_id/ai/guardrails"},
    risk: :read,
    toolset: :ai,
    examples: [
      %{
        input: %{env_id: "env_01h455vb4pex5vsknk084sn02q"},
        output: %{guardrails: [Guardrail.example()], next: nil},
        note: "every guardrail of the environment"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, {rows, next}} <- Guardrails.list(opts[:target].env_id, Page.opts(input)),
         do: {:ok, %{guardrails: Enum.map(rows, &Guardrail.view/1), next: next}}
  end
end

defmodule Ket.Ops.AI.Guardrails.Get do
  @moduledoc "Op `ai_guardrails.get` (04 §14)."
  alias Ket.AI.Guardrails
  alias Ket.Ops.AI.Guardrail
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AiGuardrailsGetInput",
      type: :object,
      properties: %{
        env_id: %Schema{type: :string, description: "Environment id (`env_...`)"},
        id: %Schema{type: :string, description: "Guardrail id (`grd_...`)"}
      },
      required: [:env_id, :id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "ai_guardrails.get",
    summary: "Get an AI guardrail",
    description:
      "One AI proxy guardrail of this environment: its check, config, action, stage and filters (04 §14).",
    permission: "ai:read",
    scope: :environment,
    input: Input,
    output: Guardrail,
    http: {:get, "/api/v1/environments/:env_id/ai/guardrails/:id"},
    risk: :read,
    toolset: :ai,
    examples: [
      %{
        input: %{env_id: "env_01h455vb4pex5vsknk084sn02q", id: "grd_01h455vb4pex5vsknk084sn02q"},
        output: Guardrail.example(),
        note: "one guardrail"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, g} <- Guardrails.get(opts[:target].env_id, input.id),
         do: {:ok, Guardrail.view(g)}
  end
end

defmodule Ket.Ops.AI.Guardrails.Create do
  @moduledoc "Op `ai_guardrails.create` (04 §14)."
  alias Ket.AI.Guardrails
  alias Ket.Ops.AI.Guardrail
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AiGuardrailsCreateInput",
      type: :object,
      properties:
        Map.merge(Guardrail.fields(), %{
          env_id: %Schema{type: :string, description: "Environment id (`env_...`)"},
          position: %Schema{type: :integer, minimum: 0, description: "default: last"}
        }),
      required: [:env_id, :name, :stage, :check_kind, :action],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "ai_guardrails.create",
    summary: "Create an AI guardrail",
    description: """
    Adds an AI proxy guardrail to this environment (04 §14). check_kind: pii (pre or post; config detectors among
    email phone card iban ssn ip secret, plus custom patterns), regex_deny (patterns), max_input_tokens (pre, max),
    max_cost_micros (pre, max and the target's input/output price in USD micros per 1M tokens), json_schema (post,
    schema: the assistant text must be JSON matching it), moderation (pre or post: a classifier chat model, default
    alias ket-guard, or mode endpoint: an OpenAI-compatible /moderations), prompt_injection_heuristic (pre: weighted
    rules on user and tool turns, threshold 0.8, optional classifier_model). action: block (400 guardrail_blocked), redact (pii and
    regex_deny: placeholders like [EMAIL_1], put back in non-streamed responses), flag (tags the request row),
    route:<model> (pre: serve with that alias or <provider>/<model>). Takes effect within seconds.
    """,
    permission: "ai:write",
    scope: :environment,
    input: Input,
    output: Guardrail,
    http: {:post, "/api/v1/environments/:env_id/ai/guardrails"},
    risk: :write,
    toolset: :ai,
    confirm: :production,
    undo: {:inverse, "ai_guardrails.delete"},
    examples: [
      %{
        input: %{
          env_id: "env_01h455vb4pex5vsknk084sn02q",
          name: "redact PII",
          stage: "pre",
          check_kind: "pii",
          config: %{"detectors" => ["email", "phone", "card"]},
          action: "redact"
        },
        output: Guardrail.example(),
        note: "redact emails, phone and card numbers before the provider sees them"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, g} <- Guardrails.create(opts[:target].env_id, Guardrail.attrs(input)),
         do: {:ok, Guardrail.view(g)}
  end
end

defmodule Ket.Ops.AI.Guardrails.Update do
  @moduledoc "Op `ai_guardrails.update` (04 §14)."
  alias Ket.AI.Guardrails
  alias Ket.Ops.AI.Guardrail
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AiGuardrailsUpdateInput",
      type: :object,
      properties:
        Map.merge(Guardrail.fields(), %{
          env_id: %Schema{type: :string, description: "Environment id (`env_...`)"},
          id: %Schema{type: :string, description: "Guardrail id (`grd_...`)"}
        }),
      required: [:env_id, :id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "ai_guardrails.update",
    summary: "Update an AI guardrail",
    description: """
    Changes fields of an AI proxy guardrail (name, stage, check_kind, config, action, applies_to, stream_mode,
    enabled); omitted fields keep their value and the combination is validated again. Order is changed with
    ai_guardrails.reorder.
    """,
    permission: "ai:write",
    scope: :environment,
    input: Input,
    output: Guardrail,
    http: {:patch, "/api/v1/environments/:env_id/ai/guardrails/:id"},
    risk: :write,
    toolset: :ai,
    confirm: :production,
    examples: [
      %{
        input: %{
          env_id: "env_01h455vb4pex5vsknk084sn02q",
          id: "grd_01h455vb4pex5vsknk084sn02q",
          enabled: false
        },
        output: Guardrail.example(%{enabled: false}),
        note: "turn a guardrail off"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, {g, old}} <-
           Guardrails.update(opts[:target].env_id, input.id, Guardrail.attrs(input)) do
      new = Guardrail.view(g)
      prev = Guardrail.view(old)

      changes =
        for {k, v} <- new, prev[k] != v, k != :updated_at, into: %{}, do: {k, [prev[k], v]}

      {:ok, new, changes}
    end
  end
end

defmodule Ket.Ops.AI.Guardrails.Delete do
  @moduledoc "Op `ai_guardrails.delete` (04 §14)."
  alias Ket.AI.Guardrails
  alias Ket.Ops.AI.Guardrail
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AiGuardrailsDeleteInput",
      type: :object,
      properties: %{
        env_id: %Schema{type: :string, description: "Environment id (`env_...`)"},
        id: %Schema{type: :string, description: "Guardrail id (`grd_...`)"}
      },
      required: [:env_id, :id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "ai_guardrails.delete",
    summary: "Delete an AI guardrail",
    description:
      "Removes an AI proxy guardrail from this environment; the ones after it move up (04 §14).",
    permission: "ai:write",
    scope: :environment,
    input: Input,
    output: Guardrail,
    http: {:delete, "/api/v1/environments/:env_id/ai/guardrails/:id"},
    risk: :destructive,
    toolset: :ai,
    confirm: :destructive,
    undo: :irreversible,
    examples: [
      %{
        input: %{env_id: "env_01h455vb4pex5vsknk084sn02q", id: "grd_01h455vb4pex5vsknk084sn02q"},
        output: Guardrail.example(),
        note: "delete a guardrail"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, g} <- Guardrails.delete(opts[:target].env_id, input.id),
         do: {:ok, Guardrail.view(g), %{id: [g.id, nil]}}
  end
end

defmodule Ket.Ops.AI.Guardrails.Reorder do
  @moduledoc "Op `ai_guardrails.reorder` (04 §14)."
  alias Ket.AI.Guardrails
  alias Ket.Ops.AI.Guardrail
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AiGuardrailsReorderInput",
      type: :object,
      properties: %{
        env_id: %Schema{type: :string, description: "Environment id (`env_...`)"},
        ids: %Schema{
          type: :array,
          items: %Schema{type: :string},
          maxItems: 100,
          description: "every guardrail id of the environment, first runs first"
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
      title: "AiGuardrailsReorderOutput",
      type: :object,
      properties: %{guardrails: %Schema{type: :array, items: Guardrail}}
    })
  end

  use Ket.Op,
    name: "ai_guardrails.reorder",
    summary: "Reorder AI guardrails",
    description: """
    Sets the order AI proxy guardrails run in: ids must list every guardrail of the environment exactly once, first
    runs first. Order matters: a redact before a block check means the block check sees placeholders.
    """,
    permission: "ai:write",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:put, "/api/v1/environments/:env_id/ai/guardrails/order"},
    risk: :write,
    toolset: :ai,
    confirm: :production,
    examples: [
      %{
        input: %{
          env_id: "env_01h455vb4pex5vsknk084sn02q",
          ids: ["grd_01h455vb4pex5vsknk084sn02q"]
        },
        output: %{guardrails: [Guardrail.example()]},
        note: "one guardrail first"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, rows} <- Guardrails.reorder(opts[:target].env_id, input.ids),
         do: {:ok, %{guardrails: Enum.map(rows, &Guardrail.view/1)}}
  end
end
