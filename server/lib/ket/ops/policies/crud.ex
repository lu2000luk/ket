defmodule Ket.Ops.Policies.Fields do
  @moduledoc false
  alias OpenApiSpex.Schema

  @doc false
  def patch,
    do: %{
      preset: %Schema{
        type: :string,
        enum: ~w(conservative balanced aggressive),
        description: "fill explore_bp, holdout_bp and min_margin_z from a preset"
      },
      explore_bp: %Schema{type: :integer, minimum: 0, maximum: 5000},
      holdout_bp: %Schema{type: :integer, minimum: 0, maximum: 5000},
      delta_source: %Schema{type: :string, enum: ["randomized", "observational"]},
      min_margin_z: %Schema{type: :number, minimum: 0, maximum: 10},
      caps: %Schema{
        type: :object,
        additionalProperties: %Schema{type: :number, minimum: 0, maximum: 1},
        description: "{\"flag.variant\": max share of assigned users}"
      },
      target_weights: %Schema{
        type: :object,
        additionalProperties: %Schema{type: :number},
        description: "{target key: new weight}"
      }
    }
end

defmodule Ket.Ops.Policies.Create do
  @moduledoc "Op `policies.create` (05 §8.6.1, §16)."

  alias Ket.Ops.Policies.Policy
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Policies.Policy

    OpenApiSpex.schema(%{
      title: "PoliciesCreateInput",
      type: :object,
      properties: %{
        env_id: %Schema{type: :string, description: "Environment id (`env_...`)"},
        key: %Schema{type: :string, minLength: 1, maxLength: 64, description: "a-z, 0-9, _ and -"},
        name: %Schema{type: :string, minLength: 1, maxLength: 200},
        definition: Policy.definition_schema()
      },
      required: [:env_id, :key, :name, :definition],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "policies.create",
    summary: "Create a behavior policy",
    description: """
    Creates a draft behavior policy (05 §8.6): candidate flags and variants whose delta vectors Ket estimates in
    a behavior space, weighted targets in that space, explore/holdout shares (default Balanced: 10 % explore, 5 %
    holdout; presets conservative, balanced, aggressive) and delta_source: randomized (default; only explore-arm
    and experiment splits) or observational (also non-random switches, propensity adjusted, flagged possibly
    biased). policies.fit estimates the deltas; policies.model shows them.
    """,
    permission: "experiments:write",
    scope: :environment,
    input: Input,
    output: Policy,
    http: {:post, "/api/v1/environments/:env_id/policies"},
    risk: :write,
    toolset: :experiments,
    undo: {:inverse, "policies.delete"},
    examples: [
      %{
        input: %{
          env_id: "env_01h455vb4pex5vsknk084sn02q",
          key: "checkout",
          name: "Checkout personalization",
          definition: %{
            space: "core",
            candidates: [%{flag: "discount-banner", variants: ["off", "ten", "twenty"]}],
            targets: [%{key: "buyer", weight: 1, kind: "conditioned", event: "purchase"}],
            preset: "balanced"
          }
        },
        output: Policy.example(),
        note: "one candidate flag, the buyer target, Balanced shares"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    attrs = %{key: input.key, name: input.name, definition: input.definition}

    with {:ok, p} <- Ket.Policies.create(opts[:target].env_id, attrs),
         do: {:ok, Policy.render(p), %{key: [nil, p.key], definition: [nil, p.definition]}}
  end
end

defmodule Ket.Ops.Policies.Update do
  @moduledoc "Op `policies.update` (05 §8.6.1, §16)."

  alias Ket.Ops.Policies.Policy

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Policies.{Fields, Policy}
    alias OpenApiSpex.Schema

    OpenApiSpex.schema(%{
      title: "PoliciesUpdateInput",
      type: :object,
      properties:
        Policy.ref_properties()
        |> Map.merge(Fields.patch())
        |> Map.merge(%{
          name: %Schema{type: :string, minLength: 1, maxLength: 200},
          definition: Policy.definition_schema()
        }),
      required: [:env_id, :id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "policies.update",
    summary: "Update a behavior policy",
    description: """
    Changes a policy: `definition` replaces it; `preset`, `explore_bp`, `holdout_bp`, `delta_source`,
    `min_margin_z`, `caps` and `target_weights` patch the current one (shares 0..5000 bp each, sum <= 5000, at
    least one > 0: the guardrails need a comparison arm). The key and bucketing salt are fixed. A new
    delta_source takes effect at the next fit.
    """,
    permission: "experiments:write",
    scope: :environment,
    input: Input,
    output: Policy,
    http: {:patch, "/api/v1/environments/:env_id/policies/:id"},
    risk: :write,
    confirm: :production,
    toolset: :experiments,
    examples: [
      %{
        input: %{env_id: "env_01h455vb4pex5vsknk084sn02q", id: "checkout", preset: "conservative"},
        output: Policy.example(),
        note: "switch to the Conservative shares (5 % explore, 10 % holdout)"
      },
      %{
        input: %{
          env_id: "env_01h455vb4pex5vsknk084sn02q",
          id: "checkout",
          delta_source: "observational",
          target_weights: %{buyer: 2}
        },
        output: Policy.example(),
        note: "use non-random switches too, double the buyer target"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    env = opts[:target].env_id

    attrs =
      input
      |> Ket.Op.params()
      |> Map.drop([:env_id, :id])

    with {:ok, old} <- Ket.Policies.get(env, input.id, lock: true),
         {:ok, p} <- Ket.Policies.update(env, input.id, attrs) do
      changes =
        for k <- [:name, :definition],
            Map.get(old, k) != Map.get(p, k),
            into: %{},
            do: {k, [Map.get(old, k), Map.get(p, k)]}

      {:ok, Policy.render(p), changes}
    end
  end
end

defmodule Ket.Ops.Policies.Delete do
  @moduledoc "Op `policies.delete` (05 §8.6, §16)."

  alias Ket.Ops.Policies.Policy

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Policies.Policy

    OpenApiSpex.schema(%{
      title: "PoliciesDeleteInput",
      type: :object,
      properties: Policy.ref_properties(),
      required: [:env_id, :id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "policies.delete",
    summary: "Delete a behavior policy",
    description: """
    Deletes a policy: it stops being fitted and its key can be reused. Its models stay in the database until the
    environment is purged.
    """,
    permission: "experiments:write",
    scope: :environment,
    input: Input,
    output: Policy,
    http: {:delete, "/api/v1/environments/:env_id/policies/:id"},
    risk: :destructive,
    confirm: :destructive,
    toolset: :experiments,
    undo: :soft_delete,
    examples: [
      %{
        input: %{env_id: "env_01h455vb4pex5vsknk084sn02q", id: "checkout"},
        output: Policy.example(),
        note: "delete"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, p} <- Ket.Policies.delete(opts[:target].env_id, input.id),
         do: {:ok, Policy.render(p), %{deleted_at: [nil, p.deleted_at]}}
  end
end

defmodule Ket.Ops.Policies.Get do
  @moduledoc "Op `policies.get` (05 §8.6, §16)."

  alias Ket.Ops.Policies.Policy

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Policies.Policy

    OpenApiSpex.schema(%{
      title: "PoliciesGetInput",
      type: :object,
      properties: Policy.ref_properties(),
      required: [:env_id, :id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "policies.get",
    summary: "Get a behavior policy",
    description: """
    Returns a policy (by `pol_` id or key): its definition with defaults filled, the preset its shares match,
    its status and the model version serving uses. policies.model has the fitted deltas.
    """,
    permission: "experiments:read",
    scope: :environment,
    input: Input,
    output: Policy,
    http: {:get, "/api/v1/environments/:env_id/policies/:id"},
    risk: :read,
    toolset: :experiments,
    examples: [
      %{
        input: %{env_id: "env_01h455vb4pex5vsknk084sn02q", id: "checkout"},
        output: Policy.example("learning"),
        note: "by key"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, p} <- Ket.Policies.get(opts[:target].env_id, input.id), do: {:ok, Policy.render(p)}
  end
end

defmodule Ket.Ops.Policies.List do
  @moduledoc "Op `policies.list` (05 §8.6, §16)."

  alias Ket.Ops.Page
  alias Ket.Ops.Policies.Policy
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Page

    OpenApiSpex.schema(%{
      title: "PoliciesListInput",
      type: :object,
      properties:
        Map.merge(Page.search_input("key or name"), %{
          env_id: %Schema{type: :string, description: "Environment id (`env_...`)"},
          status: %Schema{type: :string, enum: ~w(draft learning active paused halted)}
        }),
      required: [:env_id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Page
    alias Ket.Ops.Policies.Policy

    OpenApiSpex.schema(%{
      title: "PoliciesListOutput",
      type: :object,
      properties: %{
        policies: %Schema{type: :array, items: Policy},
        next: Page.next(),
        total: Page.total()
      }
    })
  end

  use Ket.Op,
    name: "policies.list",
    summary: "List behavior policies",
    description: """
    Lists the environment's behavior policies (or only one `status`), oldest first, `limit` per page (default
    50); pass `next` as `after` for the following page. `q` searches key and name; `total` counts the matches.
    """,
    permission: "experiments:read",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/environments/:env_id/policies"},
    risk: :read,
    toolset: :experiments,
    examples: [
      %{
        input: %{env_id: "env_01h455vb4pex5vsknk084sn02q"},
        output: %{policies: [Policy.example()], next: nil, total: 1},
        note: "every policy"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    status = input.status && String.to_existing_atom(input.status)
    page = Keyword.put(Page.opts(input), :status, status)

    with {:ok, {ps, next, total}} <- Ket.Policies.page(opts[:target].env_id, page),
         do: {:ok, %{policies: Enum.map(ps, &Policy.render/1), next: next, total: total}}
  end
end
