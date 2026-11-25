defmodule Ket.Ops.Flags.Evaluate do
  @moduledoc "Op `flags.evaluate` (05 §6.2 as an Op, R-3): remote evaluation with secret-key semantics, no exposures."

  alias Ket.Flags.Eval.Result
  alias Ket.Flags.Snapshot
  alias Ket.Scripts.FlagHook
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "FlagsEvaluateInput",
      type: :object,
      properties: %{
        env_id: %Schema{type: :string, description: "Environment id (`env_...`)"},
        context: %Schema{
          type: :object,
          description:
            "Evaluation context (05 §3.5): user.appId, user.anonymousId, user.props, device, app, ctx, ..."
        },
        keys: %Schema{
          type: :array,
          items: %Schema{type: :string},
          maxItems: 1000,
          description: "Flag keys to evaluate (default all)"
        },
        hooks: %Schema{
          type: :boolean,
          description: "Run flags.evaluate:<key> hooks of hook_enabled flags (default true)"
        }
      },
      required: [:env_id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "FlagsEvaluateOutput",
      type: :object,
      properties: %{
        version: %Schema{
          type: :integer,
          description: "environments.config_version of the snapshot"
        },
        flags: %Schema{
          type: :object,
          description:
            "key -> {value, variant, reason, reasonDetail?, ruleId?, fv, errorCode?, members? (enum flags)}"
        }
      },
      required: [:version, :flags]
    })
  end

  use Ket.Op,
    name: "flags.evaluate",
    summary: "Evaluate flags for a context",
    description: """
    Evaluates the environment's flags (or only keys) for an evaluation context, exactly as an app server with a
    secret key gets them from POST /f/v1/evaluate: every flag including server-locality and non-client-visible
    ones, the user's per-user overrides and User Store data filled from user.appId. Returns the snapshot version
    and per flag value, variant, reason (TARGETING_MATCH, SPLIT, DEFAULT, DISABLED, STATIC, ERROR), reasonDetail
    (TARGET, OVERRIDE, PREREQUISITE_FAILED, MISSING_UNIT, HOOK), ruleId and fv (state version). Flags with
    hook_enabled run their flags.evaluate:<key> script hook (fail-open, 20 ms each, 50 ms per call) unless hooks
    is false. Records no exposure. Unknown keys are left out.
    """,
    permission: "flags:read",
    resource_key: {:flag, :list},
    scope: :environment,
    input: Input,
    output: Output,
    http: {:post, "/api/v1/environments/:env_id/flags/evaluate"},
    risk: :read,
    toolset: :flags,
    core: true,
    examples: [
      %{
        input: %{
          env_id: "env_01h455vb4pex5vsknk084sn02q",
          context: %{"user" => %{"appId" => "u_42", "props" => %{"plan" => "pro"}}},
          keys: ["new-checkout"]
        },
        output: %{
          version: 7,
          flags: %{
            "new-checkout" => %{
              value: true,
              variant: "on",
              reason: "TARGETING_MATCH",
              ruleId: "r1",
              fv: 3
            }
          }
        },
        note: "one flag for a pro user"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    with {:ok, version, results} <-
           Snapshot.evaluate_all(opts[:target].env_id, json(input.context),
             keys: input.keys,
             hook: hook(opts[:target].env_id, input)
           ) do
      # R-19: a key whose grants match flag keys evaluates only those
      results =
        Ket.Authz.filter_keys(actor, "flags:read", opts[:target], "flag", results, &elem(&1, 0))

      {:ok, %{version: version, flags: Map.new(results, fn {k, r} -> {k, Result.json(r)} end)}}
    end
  end

  @doc false
  # 05 §4.4 step 9 unless the caller turned hooks off
  def hook(env_id, input, opts \\ []) do
    if Map.get(input, :hooks) != false, do: FlagHook.fun(env_id, opts)
  end

  @doc false
  # the cast keeps the caller's key types; KIR reads string keys
  def json(nil), do: %{}
  def json(ctx), do: ctx |> Jason.encode!() |> Jason.decode!()
end
