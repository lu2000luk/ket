defmodule Ket.Ops.BehaviorSpaces.Models do
  @moduledoc "Op `behavior_spaces.models` (02 §9.6; added, Milestone B)."

  alias Ket.Ops.BehaviorSpaces.{Model, Space}
  alias Ket.Ops.Page
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.BehaviorSpaces.Space
    alias Ket.Ops.Page

    OpenApiSpex.schema(%{
      title: "BehaviorSpacesModelsInput",
      type: :object,
      properties:
        Space.env_properties()
        |> Map.merge(Page.input())
        |> Map.put(:artifacts, %Schema{
          type: :boolean,
          default: false,
          description: "include PCA components and cluster centroids"
        }),
      required: [:env_id, :id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.BehaviorSpaces.Model
    alias Ket.Ops.Page

    OpenApiSpex.schema(%{
      title: "BehaviorSpacesModelsOutput",
      type: :object,
      properties: %{models: %Schema{type: :array, items: Model}, next: Page.next()}
    })
  end

  use Ket.Op,
    name: "behavior_spaces.models",
    summary: "List a behavior space's model versions",
    description: """
    Lists the space's model versions in this environment, newest first, `limit` per page (default 50; `next` as
    `after` for the following page). A model freezes the normalization (mu/sigma), the PCA and the clusters its
    vectors were computed with; vectors and policy deltas are comparable only within one model version.
    """,
    permission: "experiments:read",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/environments/:env_id/behavior_spaces/:id/models"},
    risk: :read,
    toolset: :experiments,
    examples: [
      %{
        input: %{env_id: "env_01h455vb4pex5vsknk084sn02q", id: "core"},
        output: %{models: [Model.example()], next: nil},
        note: "model history"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    target = opts[:target]

    with {:ok, s} <- Ket.Behavior.get(target.project_id, input.id),
         {:ok, {models, next}} <- Ket.Behavior.models(target.env_id, s.id, Page.opts(input)) do
      {:ok, %{models: Enum.map(models, &Model.render(&1, input.artifacts == true)), next: next}}
    end
  end
end
