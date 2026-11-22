defmodule Ket.Ops.Policies.Fit do
  @moduledoc "Op `policies.fit` (05 §8.6.3, §16)."

  alias Ket.Ops.Policies.{Model, Policy}
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Policies.Policy

    OpenApiSpex.schema(%{
      title: "PoliciesFitInput",
      type: :object,
      properties:
        Map.put(Policy.ref_properties(), :wait, %Schema{
          type: :boolean,
          default: false,
          description: "fit now and return the model instead of queuing the fit"
        }),
      required: [:env_id, :id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Policies.Model

    OpenApiSpex.schema(%{
      title: "PoliciesFitOutput",
      type: :object,
      properties: %{
        id: %Schema{type: :string},
        queued: %Schema{type: :boolean},
        model: %Schema{allOf: [Model], nullable: true, description: "with wait: the new model"}
      }
    })
  end

  use Ket.Op,
    name: "policies.fit",
    summary: "Fit a policy's deltas now",
    description: """
    Estimates the policy's delta vectors now instead of at the daily fit: per candidate variant the per-dimension
    effect on the behavior vector (post − pre exposure windows) against the flag's control, CUPED on randomized
    units (explore arm, experiments) or, with delta_source observational, inverse-propensity-weighted
    difference-in-differences on non-random switches too (the model is then flagged possibly biased). Below 1000
    units per arm or 7 days the policy stays learning; an explore-arm SRM failure blocks the model. Queued by
    default; `wait: true` runs it in the call (long-running) and returns the model.
    """,
    permission: "experiments:write",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:post, "/api/v1/environments/:env_id/policies/:id/fit"},
    risk: :write,
    toolset: :experiments,
    long_running: true,
    examples: [
      %{
        input: %{env_id: "env_01h455vb4pex5vsknk084sn02q", id: "checkout"},
        output: %{id: "pol_01h455vb4pex5vsknk084sn02q", queued: true, model: nil},
        note: "queue a fit"
      },
      %{
        input: %{env_id: "env_01h455vb4pex5vsknk084sn02q", id: "checkout", wait: true},
        output: %{id: "pol_01h455vb4pex5vsknk084sn02q", queued: false, model: Model.example()},
        note: "fit in the call"
      }
    ]

  # ClickHouse outside the transaction
  @impl true
  def prepare(_actor, %{wait: true} = input, opts) do
    with {:ok, c} <- Ket.Policies.compute_fit(opts[:target].env_id, input.id),
         do: {:ok, Keyword.put(opts, :computed, c)}
  end

  def prepare(_actor, _input, opts), do: {:ok, opts}

  @impl true
  def run(_actor, %{wait: true} = input, opts) do
    computed =
      case opts[:computed] do
        nil -> Ket.Policies.compute_fit(opts[:target].env_id, input.id)
        c -> {:ok, c}
      end

    with {:ok, c} <- computed,
         {:ok, m} <- Ket.Policies.save_fit(c),
         {:ok, p} <- Ket.Policies.get(opts[:target].env_id, c.policy.id) do
      {:ok, %{id: p.id, queued: false, model: Model.render(m, p, false)},
       %{version: [nil, m.version]}}
    end
  end

  def run(_actor, input, opts) do
    with {:ok, p} <- Ket.Policies.get(opts[:target].env_id, input.id) do
      :ok = Ket.Policies.enqueue_fit(p)
      {:ok, %{id: p.id, queued: true, model: nil}, %{queued: [nil, true]}}
    end
  end
end

defmodule Ket.Ops.Policies.Models do
  @moduledoc "Op `policies.models` (05 §8.6.3; added, Milestone C)."

  alias Ket.Ops.Page
  alias Ket.Ops.Policies.{Model, Policy}
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Page
    alias Ket.Ops.Policies.Policy

    OpenApiSpex.schema(%{
      title: "PoliciesModelsInput",
      type: :object,
      properties: Map.merge(Policy.ref_properties(), Page.input()),
      required: [:env_id, :id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Page
    alias Ket.Ops.Policies.Model

    OpenApiSpex.schema(%{
      title: "PoliciesModelsOutput",
      type: :object,
      properties: %{models: %Schema{type: :array, items: Model}, next: Page.next()}
    })
  end

  use Ket.Op,
    name: "policies.models",
    summary: "List a policy's fitted models",
    description: """
    Lists the policy's fitted delta models, newest first, `limit` per page (default 50; `next` as `after`): the
    version, the behavior space model its deltas are in, delta_source, the "possibly biased (observational)"
    badge, the state (ready, learning, blocked by SRM) and which one serving uses. policies.model has the deltas.
    """,
    permission: "experiments:read",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/environments/:env_id/policies/:id/models"},
    risk: :read,
    toolset: :experiments,
    examples: [
      %{
        input: %{env_id: "env_01h455vb4pex5vsknk084sn02q", id: "checkout"},
        output: %{models: [Model.example()], next: nil},
        note: "fit history"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    env = opts[:target].env_id

    with {:ok, p} <- Ket.Policies.get(env, input.id),
         {:ok, {ms, next}} <- Ket.Policies.models(env, p.id, Page.opts(input)) do
      {:ok, %{models: Enum.map(ms, &Model.render(&1, p, false)), next: next}}
    end
  end
end

defmodule Ket.Ops.Policies.ModelGet do
  @moduledoc "Op `policies.model` (05 §8.6.3; added, Milestone C)."

  alias Ket.Ops.Policies.{Model, Policy}
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Policies.Policy

    OpenApiSpex.schema(%{
      title: "PoliciesModelInput",
      type: :object,
      properties:
        Map.put(Policy.ref_properties(), :version, %Schema{
          type: :integer,
          minimum: 1,
          description: "default: the model serving uses, else the latest"
        }),
      required: [:env_id, :id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "policies.model",
    summary: "Get a policy model's deltas",
    description: """
    Returns one fitted model with its deltas: per candidate flag and variant, per behavior space dim, the shrunk
    delta (what scoring uses), the raw estimate and its standard error, the unit counts, the source (randomized
    or observational, then also the naive unadjusted difference) and per-cluster deltas; and the diagnostics
    (SRM, excluded units, overlap trimming, propensity models, learning state with units still needed). Models
    with observational deltas carry the "possibly biased (observational)" badge.
    """,
    permission: "experiments:read",
    scope: :environment,
    input: Input,
    output: Model,
    http: {:get, "/api/v1/environments/:env_id/policies/:id/model"},
    risk: :read,
    toolset: :experiments,
    examples: [
      %{
        input: %{env_id: "env_01h455vb4pex5vsknk084sn02q", id: "checkout"},
        output: Model.example(true),
        note: "the serving model"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    env = opts[:target].env_id

    with {:ok, p} <- Ket.Policies.get(env, input.id),
         {:ok, m} <- Ket.Policies.model(env, p.id, input.version),
         do: {:ok, Model.render(m, p, true)}
  end
end
