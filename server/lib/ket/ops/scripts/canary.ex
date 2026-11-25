defmodule Ket.Ops.Scripts.CanaryStatus do
  @moduledoc "Op `scripts.canary_status` (added, 03 §9.5): the canary monitor's verdict, without acting on it."
  alias Ket.Ops.Scripts.{Deployment, Schemas}
  alias Ket.Scripts.{Canary, Deployments, Store}
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(
      Schemas.env_input("ScriptsCanaryStatusInput", %{script_id: Schemas.script_ref()}, [
        :script_id
      ])
    )
  end

  defmodule Stats do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "ScriptCanaryVersionStats",
      type: :object,
      nullable: true,
      properties: %{
        version_id: %Schema{type: :string, description: "`scv_` id"},
        n: %Schema{type: :integer, description: "invocations in the window"},
        errors: %Schema{type: :integer, description: "invocations whose status is not ok"},
        err: %Schema{type: :number, description: "error share 0..1"},
        p99_us: %Schema{type: :integer, description: "p99 wall time, microseconds"}
      }
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "ScriptsCanaryStatusOutput",
      type: :object,
      properties: %{
        deployment: Deployment,
        action: %Schema{
          type: :string,
          enum: ["hold", "off", "rollback", "step", "promote"],
          description: "what the monitor does on its next check"
        },
        reason: %Schema{type: :string},
        next_rollout_bp: %Schema{
          type: :integer,
          nullable: true,
          description: "the share a step would set"
        },
        next_step_at: %Schema{
          type: :string,
          format: :"date-time",
          nullable: true,
          description: "earliest time of the next rollout step (null without steps)"
        },
        since: %Schema{type: :string, format: :"date-time", description: "start of the window"},
        policy: %Schema{type: :object, description: "auto_rollback over the defaults"},
        canary: Stats,
        stable: Stats
      }
    })
  end

  use Ket.Op,
    name: "scripts.canary_status",
    summary: "Compare a canary with stable",
    description: """
    The live canary of a script against its stable version over the last 10 minutes of invocations (from the
    canary's start when later): invocations, error share and p99 per version, the effective auto_rollback policy,
    and what the canary monitor does on its next check (every 30 s): hold (too few invocations, or healthy and
    waiting for the next step), rollback (error rate over max(stable x max_error_rate_x, stable + 1 %), or p99 over
    stable x p99_x), step (the next rollout share) or promote (healthy at the last step). Read only.
    """,
    permission: "scripts:read",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/environments/:env_id/scripts/:script_id/canary"},
    risk: :read,
    toolset: :scripts,
    core: true,
    examples: [
      %{
        input: %{env_id: Schemas.ids().env, script_id: "welcome-mail"},
        output: %{
          deployment:
            Schemas.deployment_example(%{
              track: "canary",
              rollout_bp: 500,
              auto_rollback: %{steps: [5, 25, 50, 100]}
            }),
          action: "rollback",
          reason: "error rate 12.0 % over 2.0 % (stable 0.5 %)",
          next_rollout_bp: nil,
          next_step_at: "2026-11-20T10:10:00.000000Z",
          since: "2026-11-20T10:00:00.000000Z",
          policy: Map.merge(Canary.defaults(), %{"steps" => [5, 25, 50, 100]}),
          canary: %{version_id: Schemas.ids().scv, n: 250, errors: 30, err: 0.12, p99_us: 2_100},
          stable: %{
            version_id: Schemas.ids().scv0,
            n: 4_800,
            errors: 24,
            err: 0.005,
            p99_us: 1_900
          }
        },
        note: "a failing canary"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    t = opts[:target]

    with {:ok, s} <- Store.get_script(t.project_id, input.script_id),
         {:ok, d} <- canary(t.env_id, s.id),
         {:ok, st} <- Canary.status(d, Keyword.take(opts, [:conn, :database])) do
      {action, bp} =
        case st.action do
          {:step, bp} -> {"step", bp}
          a -> {Atom.to_string(a), nil}
        end

      {:ok,
       st
       |> Map.take([:reason, :policy, :canary, :stable, :since, :next_step_at])
       |> Map.merge(%{
         deployment: Schemas.render_deployment(d),
         action: action,
         next_rollout_bp: bp
       })}
    end
  end

  defp canary(env_id, script_id) do
    case Deployments.live(env_id, script_id, :canary) do
      nil ->
        {:error, Ket.Error.new(:not_found, "no live canary of this script in the environment")}

      d ->
        {:ok, d}
    end
  end
end
