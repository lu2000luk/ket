defmodule Ket.Ops.AI.RateLimit do
  @moduledoc false
  require OpenApiSpex
  alias OpenApiSpex.Schema

  @env "env_01h455vb4pex5vsknk084sn02q"
  @id "rtl_01h455vb4pex5vsknk084sn02q"

  OpenApiSpex.schema(%{
    title: "AiRateLimit",
    type: :object,
    description: "an AI rate limit (04 §10.3)",
    properties: %{
      id: %Schema{type: :string},
      env_id: %Schema{type: :string},
      name: %Schema{type: :string},
      scope: %Schema{type: :string, enum: ["env", "key", "user"]},
      scope_id: %Schema{type: :string, nullable: true},
      rpm: %Schema{type: :integer, nullable: true},
      tpm: %Schema{type: :integer, nullable: true},
      concurrency: %Schema{type: :integer, nullable: true},
      global: %Schema{type: :boolean},
      enabled: %Schema{type: :boolean},
      inserted_at: %Schema{type: :string, format: :"date-time"},
      updated_at: %Schema{type: :string, format: :"date-time"}
    }
  })

  @keys [:name, :scope, :scope_id, :rpm, :tpm, :concurrency, :global, :enabled]

  @doc false
  def view(r),
    do: %{
      id: r.id,
      env_id: r.env_id,
      name: r.name,
      scope: to_string(r.scope),
      scope_id: r.scope_id,
      rpm: r.rpm,
      tpm: r.tpm,
      concurrency: r.concurrency,
      global: r.global,
      enabled: r.enabled,
      inserted_at: r.inserted_at,
      updated_at: r.updated_at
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
          name: "per user",
          scope: "user",
          scope_id: nil,
          rpm: 20,
          tpm: 40_000,
          concurrency: 2,
          global: false,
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
      scope: %Schema{type: :string, enum: ["env", "key", "user"]},
      scope_id: %Schema{
        type: :string,
        nullable: true,
        description:
          "env: empty; key: key_ id (empty = each key on its own); user: app user id or usr_ id (empty = each " <>
            "user on its own)"
      },
      rpm: %Schema{
        type: :integer,
        minimum: 1,
        nullable: true,
        description: "requests per rolling minute"
      },
      tpm: %Schema{
        type: :integer,
        minimum: 1,
        nullable: true,
        description: "tokens per rolling minute"
      },
      concurrency: %Schema{
        type: :integer,
        minimum: 1,
        nullable: true,
        description: "requests in flight"
      },
      global: %Schema{type: :boolean, description: "count rpm/tpm in Valkey (KET_VALKEY_URL)"},
      enabled: %Schema{type: :boolean}
    }

  @doc false
  def env_id, do: %Schema{type: :string, description: "Environment id (`env_...`)"}

  @doc false
  def id, do: %Schema{type: :string, description: "rate limit id (`rtl_...`)"}

  @doc false
  def changes(old, new) do
    for k <- @keys,
        Map.get(old, k) != Map.get(new, k),
        into: %{},
        do: {k, [Map.get(old, k), Map.get(new, k)]}
  end
end

defmodule Ket.Ops.AI.RateLimits.List do
  @moduledoc "Op `ai_rate_limits.list` (04 §10.3, §18.1)."
  alias Ket.AI.Budgets
  alias Ket.Ops.AI.RateLimit
  alias Ket.Ops.Page
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AiRateLimitsListInput",
      type: :object,
      properties: Map.merge(%{env_id: RateLimit.env_id()}, Page.input()),
      required: [:env_id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AiRateLimitsListOutput",
      type: :object,
      properties: %{rate_limits: %Schema{type: :array, items: RateLimit}, next: Page.next()}
    })
  end

  use Ket.Op,
    name: "ai_rate_limits.list",
    summary: "List AI rate limits",
    description: """
    Lists the environment's AI proxy rate limits: rpm (requests) and tpm (tokens) per rolling minute and
    concurrency (requests in flight) on the environment, a key or a user. Paged by id with limit (default 50) and
    after.
    """,
    permission: "ai:read",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/environments/:env_id/ai/rate-limits"},
    risk: :read,
    toolset: :ai,
    examples: [
      %{
        input: %{env_id: RateLimit.ids().env_id},
        output: %{rate_limits: [RateLimit.example()], next: nil},
        note: "every rate limit"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, {rows, next}} <-
           Budgets.list_rate_limits(opts[:target].env_id, Page.opts(input)),
         do: {:ok, %{rate_limits: Enum.map(rows, &RateLimit.view/1), next: next}}
  end
end

defmodule Ket.Ops.AI.RateLimits.Get do
  @moduledoc "Op `ai_rate_limits.get` (04 §10.3)."
  alias Ket.AI.Budgets
  alias Ket.Ops.AI.RateLimit

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AiRateLimitsGetInput",
      type: :object,
      properties: %{env_id: RateLimit.env_id(), id: RateLimit.id()},
      required: [:env_id, :id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "ai_rate_limits.get",
    summary: "Read an AI rate limit",
    description: "Reads one AI rate limit of the environment by id (`rtl_...`).",
    permission: "ai:read",
    scope: :environment,
    input: Input,
    output: RateLimit,
    http: {:get, "/api/v1/environments/:env_id/ai/rate-limits/:id"},
    risk: :read,
    toolset: :ai,
    examples: [%{input: RateLimit.ids(), output: RateLimit.example(), note: "one rate limit"}]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, r} <- Budgets.get_rate_limit(opts[:target].env_id, input.id),
         do: {:ok, RateLimit.view(r)}
  end
end

defmodule Ket.Ops.AI.RateLimits.Create do
  @moduledoc "Op `ai_rate_limits.create` (04 §10.3)."
  alias Ket.AI.Budgets
  alias Ket.Ops.AI.RateLimit

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AiRateLimitsCreateInput",
      type: :object,
      properties: Map.put(RateLimit.fields(), :env_id, RateLimit.env_id()),
      required: [:env_id, :name, :scope],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "ai_rate_limits.create",
    summary: "Create an AI rate limit",
    description: """
    Creates an AI proxy rate limit on scope env, key or user (scope_id empty for key or user = each one on its
    own): rpm (requests per rolling minute), tpm (tokens per rolling minute; the input estimate plus the output cap
    at admission, corrected to the real usage after) and/or concurrency (requests in flight). Each node enforces
    its share (limit divided by the number of ai nodes); global: true counts rpm/tpm in Valkey instead when
    KET_VALKEY_URL is set. Over the limit the request gets 429 rate_limited with retry-after and ratelimit-*
    headers. Applies within seconds.
    """,
    permission: "ai:write",
    scope: :environment,
    input: Input,
    output: RateLimit,
    http: {:post, "/api/v1/environments/:env_id/ai/rate-limits"},
    risk: :write,
    toolset: :ai,
    confirm: :production,
    undo: {:inverse, "ai_rate_limits.delete"},
    examples: [
      %{
        input: %{
          env_id: RateLimit.ids().env_id,
          name: "per user",
          scope: "user",
          rpm: 20,
          tpm: 40_000,
          concurrency: 2
        },
        output: RateLimit.example(),
        note: "every user: 20 requests and 40k tokens a minute, 2 at a time"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, r} <-
           Budgets.create_rate_limit(opts[:target].env_id, Ket.Op.params(input)),
         do: {:ok, RateLimit.view(r), RateLimit.changes(%{}, RateLimit.view(r))}
  end
end

defmodule Ket.Ops.AI.RateLimits.Update do
  @moduledoc "Op `ai_rate_limits.update` (04 §10.3)."
  alias Ket.AI.Budgets
  alias Ket.Ops.AI.RateLimit

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AiRateLimitsUpdateInput",
      type: :object,
      properties:
        RateLimit.fields() |> Map.put(:env_id, RateLimit.env_id()) |> Map.put(:id, RateLimit.id()),
      required: [:env_id, :id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "ai_rate_limits.update",
    summary: "Change an AI rate limit",
    description: """
    Changes an AI rate limit; omitted fields are kept, enabled false pauses it. Applies within seconds on every
    node.
    """,
    permission: "ai:write",
    scope: :environment,
    input: Input,
    output: RateLimit,
    http: {:patch, "/api/v1/environments/:env_id/ai/rate-limits/:id"},
    risk: :write,
    toolset: :ai,
    confirm: :production,
    idempotent: true,
    examples: [
      %{
        input: Map.put(RateLimit.ids(), :rpm, 60),
        output: RateLimit.example(%{rpm: 60}),
        note: "allow more requests"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, {new, old}} <-
           Budgets.update_rate_limit(
             opts[:target].env_id,
             input.id,
             input
             |> Ket.Op.params()
             |> Map.drop([:env_id, :id])
             |> Map.merge(Ket.Op.nulls(opts, [:scope_id, :rpm, :tpm, :concurrency]))
           ),
         do:
           {:ok, RateLimit.view(new), RateLimit.changes(RateLimit.view(old), RateLimit.view(new))}
  end
end

defmodule Ket.Ops.AI.RateLimits.Delete do
  @moduledoc "Op `ai_rate_limits.delete` (04 §10.3)."
  alias Ket.AI.Budgets
  alias Ket.Ops.AI.RateLimit

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AiRateLimitsDeleteInput",
      type: :object,
      properties: %{env_id: RateLimit.env_id(), id: RateLimit.id()},
      required: [:env_id, :id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "ai_rate_limits.delete",
    summary: "Delete an AI rate limit",
    description:
      "Deletes an AI rate limit; requests stop being limited by it within seconds. Cannot be undone.",
    permission: "ai:write",
    scope: :environment,
    input: Input,
    output: RateLimit,
    http: {:delete, "/api/v1/environments/:env_id/ai/rate-limits/:id"},
    risk: :destructive,
    toolset: :ai,
    confirm: :destructive,
    undo: :irreversible,
    examples: [%{input: RateLimit.ids(), output: RateLimit.example(), note: "drop a limit"}]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, r} <- Budgets.delete_rate_limit(opts[:target].env_id, input.id),
         do: {:ok, RateLimit.view(r), %{name: [r.name, nil]}}
  end
end
