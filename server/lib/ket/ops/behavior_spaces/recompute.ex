defmodule Ket.Ops.BehaviorSpaces.Recompute do
  @moduledoc "Op `behavior_spaces.recompute` (02 §9.6, 05 §16)."

  alias Ket.Ops.BehaviorSpaces.Space
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.BehaviorSpaces.Space

    OpenApiSpex.schema(%{
      title: "BehaviorSpacesRecomputeInput",
      type: :object,
      properties:
        Map.merge(Space.env_properties(), %{
          mode: %Schema{type: :string, enum: ["full", "incremental"], default: "full"},
          new_model: %Schema{
            type: :boolean,
            default: false,
            description: "full only: fit a new model version (fresh normalization, PCA, clusters)"
          }
        }),
      required: [:env_id, :id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "BehaviorSpacesRecomputeOutput",
      type: :object,
      properties: %{
        id: %Schema{type: :string},
        env_id: %Schema{type: :string},
        mode: %Schema{type: :string},
        new_model: %Schema{type: :boolean},
        queued: %Schema{type: :boolean}
      }
    })
  end

  use Ket.Op,
    name: "behavior_spaces.recompute",
    summary: "Recompute a behavior space now",
    description: """
    Queues a run of the space in this environment now instead of at the nightly (full) or hourly (incremental)
    run. A full run keeps the current model's frozen normalization unless the definition changed, the model is a
    week old or `new_model` is true; an incremental run rescores users active since the last run. It runs in the
    background; behavior_spaces.status shows when it finished or why it failed.
    """,
    permission: "experiments:write",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:post, "/api/v1/environments/:env_id/behavior_spaces/:id/recompute"},
    risk: :write,
    toolset: :experiments,
    idempotent: true,
    examples: [
      %{
        input: %{env_id: "env_01h455vb4pex5vsknk084sn02q", id: "core", new_model: true},
        output: %{
          id: "bsp_01h455vb4pex5vsknk084sn02q",
          env_id: "env_01h455vb4pex5vsknk084sn02q",
          mode: "full",
          new_model: true,
          queued: true
        },
        note: "refit now"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    target = opts[:target]
    mode = input.mode || "full"
    new_model = mode == "full" and input.new_model == true

    with {:ok, s} <- Ket.Behavior.get(target.project_id, input.id) do
      :ok = Ket.Behavior.enqueue(s, [target.env_id], mode: mode, new_model: new_model)
      out = %{id: s.id, env_id: target.env_id, mode: mode, new_model: new_model, queued: true}
      {:ok, out, %{mode: [nil, mode], new_model: [nil, new_model]}}
    end
  end
end
