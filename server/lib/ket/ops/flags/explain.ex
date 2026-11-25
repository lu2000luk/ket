defmodule Ket.Ops.Flags.Explain do
  @moduledoc """
  Op `flags.explain` (05 §16): one flag for a context or a real user, with every result field and the step trace
  of 05 §4.4 (`Ket.Flags.Eval.explain/4`: each prerequisite, the override, each target list and rule tried, with
  its outcome, up to the deciding step).
  """

  alias Ket.Flags.Snapshot
  alias Ket.Ops.Flags.{Definition, Evaluate}
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "FlagsExplainInput",
      type: :object,
      properties: %{
        env_id: %Schema{type: :string, description: "Environment id (`env_...`)"},
        key: Definition.key_property(),
        context: %Schema{type: :object, description: "Evaluation context (05 §3.5)"},
        app_user_id: %Schema{
          type: :string,
          description:
            "A real user: sets context.user.appId, so overrides and User Store data are used"
        },
        hooks: %Schema{
          type: :boolean,
          description:
            "Run the flag's flags.evaluate hook (default true; never cached, no .background)"
        }
      },
      required: [:env_id, :key],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "FlagsExplainOutput",
      type: :object,
      properties: %{
        version: %Schema{type: :integer},
        key: %Schema{type: :string},
        value: %Schema{description: "the served value", nullable: true},
        variant: %Schema{type: :string, nullable: true},
        reason: %Schema{type: :string},
        reason_detail: %Schema{type: :string, nullable: true},
        rule_id: %Schema{type: :string, nullable: true},
        flag_version: %Schema{type: :integer, nullable: true},
        error_code: %Schema{type: :string, nullable: true},
        flag_id: %Schema{type: :string, nullable: true},
        experiment_id: %Schema{type: :string, nullable: true},
        policy_model: %Schema{
          type: :integer,
          nullable: true,
          description: "a policy rule (05 §8.6.4): the model version that decided"
        },
        unit: %Schema{type: :string, nullable: true, description: "the bucketing unit used"},
        track: %Schema{type: :boolean, description: "an SDK read would log an exposure"},
        members: %Schema{type: :array, items: %Schema{type: :string}, nullable: true},
        steps: %Schema{
          type: :array,
          items: %Schema{type: :object},
          description:
            "the 05 §4.4 steps tried, in order: {step, outcome, ...} (see Ket.Flags.Eval.explain/4)"
        }
      },
      required: [:version, :key, :reason]
    })
  end

  use Ket.Op,
    name: "flags.explain",
    summary: "Explain one flag's value for a context or user",
    description: """
    Evaluates one flag like flags.evaluate (secret-key semantics: overrides and User Store data of the user are
    used) and returns every result field: value, variant, reason and reason_detail, the matching rule_id, the
    bucketing unit, flag_version, flag_id, experiment_id and whether an SDK read would log an exposure. Pass
    app_user_id to explain it for a real user, or a full context. steps lists every evaluation step tried in
    order (enabled, each prerequisite with its variant, the per-user override, each target list, each rule
    with match / no_match / not_in_rollout (bucket vs rollout) / missing_unit / error, the default) up to the
    deciding one, then for a flag with hook_enabled the flags.evaluate hook: match (it chose variant, reason_detail
    HOOK), keep or skip (hooks: false, or a result the hook does not see). An unknown key gives reason ERROR,
    error_code FLAG_NOT_FOUND.
    """,
    permission: "flags:read",
    resource_key: {:flag, :key},
    scope: :environment,
    input: Input,
    output: Output,
    http: {:post, "/api/v1/environments/:env_id/flags/:key/explain"},
    risk: :read,
    toolset: :flags,
    core: true,
    examples: [
      %{
        input: %{
          env_id: "env_01h455vb4pex5vsknk084sn02q",
          key: "new-checkout",
          app_user_id: "u_42"
        },
        output: %{
          version: 7,
          key: "new-checkout",
          value: true,
          variant: "on",
          reason: "TARGETING_MATCH",
          reason_detail: nil,
          rule_id: "r1",
          flag_version: 3,
          error_code: nil,
          flag_id: "flg_01h455vb4pex5vsknk084sn02q",
          experiment_id: nil,
          unit: "u_42",
          track: true,
          members: nil
        },
        note: "why does u_42 get this value"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    ctx = Evaluate.json(input.context)

    ctx =
      if input.app_user_id,
        do:
          Map.update(ctx, "user", %{"appId" => input.app_user_id}, &user(&1, input.app_user_id)),
        else: ctx

    with {:ok, version, {r, steps}} <-
           Snapshot.evaluate_all(opts[:target].env_id, ctx,
             explain: input.key,
             hook: Evaluate.hook(opts[:target].env_id, input, peek: true)
           ) do
      {:ok, r |> Map.from_struct() |> Map.merge(%{version: version, steps: steps})}
    end
  end

  defp user(%{} = u, app), do: Map.put(u, "appId", app)
  defp user(_, app), do: %{"appId" => app}
end
