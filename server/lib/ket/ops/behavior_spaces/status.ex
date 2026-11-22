defmodule Ket.Ops.BehaviorSpaces.Status do
  @moduledoc "Op `behavior_spaces.status` (02 §9.6, 05 §16)."

  alias Ket.Ops.BehaviorSpaces.{Model, Space}
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.BehaviorSpaces.Space

    OpenApiSpex.schema(%{
      title: "BehaviorSpacesStatusInput",
      type: :object,
      properties:
        Map.put(Space.env_properties(), :artifacts, %Schema{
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

    OpenApiSpex.schema(%{
      title: "BehaviorSpacesStatusOutput",
      type: :object,
      properties: %{
        id: %Schema{type: :string},
        key: %Schema{type: :string},
        env_id: %Schema{type: :string},
        state: %Schema{
          type: :object,
          nullable: true,
          description:
            "model_version, users (last full run), incremental_users, last_full_at, last_incremental_at, " <>
              "attempted_at, last_mode, last_error; null before the first run"
        },
        model: %Schema{allOf: [Model], nullable: true, description: "the current model"},
        vectors: %Schema{
          type: :integer,
          nullable: true,
          description: "stored vectors (null when ClickHouse cannot be read)"
        }
      }
    })
  end

  use Ket.Op,
    name: "behavior_spaces.status",
    summary: "Behavior space status in an environment",
    description: """
    The space's runs in this environment: the current model version (fit window, users, dim names, normalization
    mu/sigma, PCA explained variance, cluster sizes; `artifacts: true` adds components and centroids), the users
    scored by the last full and incremental runs, when they started, the last error, and how many vectors are
    stored.
    """,
    permission: "experiments:read",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/environments/:env_id/behavior_spaces/:id/status"},
    risk: :read,
    toolset: :experiments,
    examples: [
      %{
        input: %{env_id: "env_01h455vb4pex5vsknk084sn02q", id: "core"},
        output: %{
          id: "bsp_01h455vb4pex5vsknk084sn02q",
          key: "core",
          env_id: "env_01h455vb4pex5vsknk084sn02q",
          state: %{
            model_version: 2,
            users: 12_000,
            incremental_users: 140,
            last_full_at: "2026-03-01T02:23:00.000Z",
            last_incremental_at: "2026-03-01T10:41:00.000Z",
            attempted_at: "2026-03-01T10:41:00.000Z",
            last_mode: "incremental",
            last_error: nil
          },
          model: Model.example(),
          vectors: 12_140
        },
        note: "current model and runs"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    target = opts[:target]

    with {:ok, s} <- Ket.Behavior.get(target.project_id, input.id) do
      st = Ket.Behavior.state(target.env_id, s.id)
      m = Ket.Behavior.current_model(s.id, target.env_id)

      {:ok,
       %{
         id: s.id,
         key: s.key,
         env_id: target.env_id,
         state:
           st &&
             Map.take(st, [
               :model_version,
               :users,
               :incremental_users,
               :last_full_at,
               :last_incremental_at,
               :attempted_at,
               :last_mode,
               :last_error
             ]),
         model: m && Model.render(m, input.artifacts == true),
         vectors: Ket.Behavior.vector_count(target.env_id, s)
       }}
    end
  end
end
