defmodule Ket.Ops.Layers.Create do
  @moduledoc "Op `layers.create` (05 §8.1, §16)."

  alias Ket.Ops.Experiments.Layer
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "LayersCreateInput",
      type: :object,
      properties: %{
        env_id: %Schema{type: :string, description: "Environment id (`env_...`)"},
        key: %Schema{type: :string, minLength: 1, maxLength: 64, description: "a-z, 0-9, _ and -"},
        name: %Schema{type: :string, maxLength: 200},
        kind: %Schema{type: :string, enum: ~w(layer holdout)},
        holdout_pct: %Schema{
          type: :integer,
          minimum: 0,
          maximum: 100_000,
          description:
            "holdouts: the share of units kept out of every experiment, in 0.001 % units"
        }
      },
      required: [:env_id, :key, :kind],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "layers.create",
    summary: "Create an experiment layer or holdout",
    description: """
    Creates a layer (mutually exclusive experiments: each experiment in it claims a disjoint [start, end) of the
    layer's 0..100000 bucket, so a unit is in at most one of them) or a holdout (holdout_pct of the env's units are
    kept out of every experiment that does not opt out, a long-term control). A new holdout applies to running
    experiments at once.
    """,
    permission: "experiments:write",
    scope: :environment,
    input: Input,
    output: Layer,
    http: {:post, "/api/v1/environments/:env_id/layers"},
    risk: :write,
    # a new holdout re-gates running experiments at once, like layers.update
    confirm: :production,
    toolset: :experiments,
    undo: {:inverse, "layers.delete"},
    examples: [
      %{
        input: %{env_id: "env_01h455vb4pex5vsknk084sn02q", key: "checkout", kind: "layer"},
        output: Layer.example(),
        note: "a layer"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    attrs = input |> Ket.Op.params() |> Map.delete(:env_id)

    with {:ok, l} <- Ket.Experiments.create_layer(opts[:target].env_id, attrs),
         do: {:ok, Layer.render(l), %{key: [nil, l.key], kind: [nil, l.kind]}}
  end
end

defmodule Ket.Ops.Layers.Update do
  @moduledoc "Op `layers.update` (05 §8.1, §16)."

  alias Ket.Ops.Experiments.Layer

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Experiments.Layer
    alias OpenApiSpex.Schema

    OpenApiSpex.schema(%{
      title: "LayersUpdateInput",
      type: :object,
      properties:
        Map.merge(Layer.ref_properties(), %{
          name: %Schema{type: :string, maxLength: 200},
          holdout_pct: %Schema{type: :integer, minimum: 0, maximum: 100_000}
        }),
      required: [:env_id, :id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "layers.update",
    summary: "Update an experiment layer or holdout",
    description: """
    Renames a layer or changes a holdout's holdout_pct; a new percentage applies to running experiments at once
    (their assignment changes for the units that move in or out of the holdout).
    """,
    permission: "experiments:write",
    scope: :environment,
    input: Input,
    output: Layer,
    http: {:patch, "/api/v1/environments/:env_id/layers/:id"},
    risk: :write,
    confirm: :production,
    toolset: :experiments,
    examples: [
      %{
        input: %{
          env_id: "env_01h455vb4pex5vsknk084sn02q",
          id: "checkout",
          name: "Checkout experiments"
        },
        output: Layer.example(),
        note: "rename"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    env = opts[:target].env_id
    attrs = input |> Ket.Op.params() |> Map.drop([:env_id, :id])

    with {:ok, old} <- Ket.Experiments.get_layer(env, input.id),
         {:ok, l} <- Ket.Experiments.update_layer(env, input.id, attrs),
         do:
           {:ok, Layer.render(l),
            %{name: [old.name, l.name], holdout_pct: [old.holdout_pct, l.holdout_pct]}}
  end
end

defmodule Ket.Ops.Layers.Delete do
  @moduledoc "Op `layers.delete` (05 §8.1, §16)."

  alias Ket.Ops.Experiments.Layer

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Experiments.Layer

    OpenApiSpex.schema(%{
      title: "LayersDeleteInput",
      type: :object,
      properties: Layer.ref_properties(),
      required: [:env_id, :id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "layers.delete",
    summary: "Delete an experiment layer or holdout",
    description: """
    Deletes a layer (refused while a draft, running or stopped experiment claims a range of it) or a holdout
    (running experiments stop excluding its units at once).
    """,
    permission: "experiments:write",
    scope: :environment,
    input: Input,
    output: Layer,
    http: {:delete, "/api/v1/environments/:env_id/layers/:id"},
    risk: :destructive,
    confirm: :destructive,
    toolset: :experiments,
    examples: [
      %{
        input: %{env_id: "env_01h455vb4pex5vsknk084sn02q", id: "checkout"},
        output: Layer.example(),
        note: "delete"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, l} <- Ket.Experiments.delete_layer(opts[:target].env_id, input.id),
         do: {:ok, Layer.render(l), %{id: [l.id, nil]}}
  end
end

defmodule Ket.Ops.Layers.Get do
  @moduledoc "Op `layers.get` (05 §8.1, §16)."

  alias Ket.Ops.Experiments.Layer

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Experiments.Layer

    OpenApiSpex.schema(%{
      title: "LayersGetInput",
      type: :object,
      properties: Layer.ref_properties(),
      required: [:env_id, :id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "layers.get",
    summary: "Get an experiment layer or holdout",
    description: "Returns a layer or holdout of the environment by `lyr_` id or key.",
    permission: "experiments:read",
    scope: :environment,
    input: Input,
    output: Layer,
    http: {:get, "/api/v1/environments/:env_id/layers/:id"},
    risk: :read,
    toolset: :experiments,
    examples: [
      %{
        input: %{env_id: "env_01h455vb4pex5vsknk084sn02q", id: "checkout"},
        output: Layer.example(),
        note: "by key"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, l} <- Ket.Experiments.get_layer(opts[:target].env_id, input.id),
         do: {:ok, Layer.render(l)}
  end
end

defmodule Ket.Ops.Layers.List do
  @moduledoc "Op `layers.list` (05 §8.1, §16)."

  alias Ket.Ops.Experiments.Layer
  alias Ket.Ops.Page
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Page

    OpenApiSpex.schema(%{
      title: "LayersListInput",
      type: :object,
      properties:
        Map.merge(Page.input(), %{
          env_id: %Schema{type: :string, description: "Environment id (`env_...`)"},
          kind: %Schema{type: :string, enum: ~w(layer holdout)}
        }),
      required: [:env_id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Experiments.Layer
    alias Ket.Ops.Page

    OpenApiSpex.schema(%{
      title: "LayersListOutput",
      type: :object,
      properties: %{layers: %Schema{type: :array, items: Layer}, next: Page.next()}
    })
  end

  use Ket.Op,
    name: "layers.list",
    summary: "List experiment layers and holdouts",
    description: """
    Lists the environment's layers and holdouts (or only one `kind`), oldest first, `limit` per page (default
    50); pass `next` as `after` for the following page.
    """,
    permission: "experiments:read",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/environments/:env_id/layers"},
    risk: :read,
    toolset: :experiments,
    examples: [
      %{
        input: %{env_id: "env_01h455vb4pex5vsknk084sn02q"},
        output: %{layers: [Layer.example()], next: nil},
        note: "all layers"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    kind = input.kind && String.to_existing_atom(input.kind)
    page = Keyword.put(Page.opts(input), :kind, kind)

    with {:ok, {ls, next}} <- Ket.Experiments.page_layers(opts[:target].env_id, page),
         do: {:ok, %{layers: Enum.map(ls, &Layer.render/1), next: next}}
  end
end
