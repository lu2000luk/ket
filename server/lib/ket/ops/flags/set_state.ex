defmodule Ket.Ops.Flags.SetState do
  @moduledoc """
  Op `flags.set_state` (03 §5.4 #17, §7 `flags.flag(k).setState`; 05 §10.3): turn a flag on or off and/or set one
  rule's rollout percentage, with a comment kept in the flag's revision log and the audit entry. Scripts reach it as
  bridge op `flags.set_state` (actor `:script`, audited with the deployer as `on_behalf_of`); an app server or a
  member calls the same Op over REST/MCP (R-3).

  A script actor additionally needs the flag's `allow_script_control` in this environment, and is refused in an
  environment whose `settings.require_approval` lists `flags:write`. A `branch` flag (R-15) also needs
  `scripts:deploy` on the environment (03 §21.7: routing is a deploy).
  """

  alias Ket.{Actor, Authz, Error}
  alias Ket.Flags.Store
  alias Ket.Ops.Flags.{Definition, EnvFlag}
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "FlagsSetStateInput",
      type: :object,
      properties: %{
        env_id: %Schema{type: :string, description: "Environment id (`env_...`)"},
        key: Definition.key_property(),
        enabled: %Schema{type: :boolean, description: "false = kill switch: serve off_variant"},
        rollout: %Schema{
          type: :object,
          description:
            "Percentage of a rule's units that get its split: `rule_id` (a rule id, `$default` for the default " <>
              "serve, or omitted for the only rule with a rollout), `percent` 0..100",
          properties: %{
            rule_id: %Schema{type: :string},
            percent: %Schema{type: :number, minimum: 0, maximum: 100}
          },
          required: [:percent],
          additionalProperties: false
        },
        comment: %Schema{
          type: :string,
          minLength: 1,
          maxLength: 1000,
          description: "Why: kept in the revision log and the audit entry"
        }
      },
      required: [:env_id, :key, :comment],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "flags.set_state",
    summary: "Turn a flag on or off or change a rollout, with a comment",
    description: """
    The scripts' setState on the app API: enabled (false = kill switch) and/or rollout {rule_id?, percent 0..100}
    of one rule, in one new state version whose revision and audit entry keep comment. Without rule_id the rollout
    goes to the only rule that splits traffic; rule_id "$default" is the default serve; a fixed-serve rule becomes a
    rollout of its variant. A change that changes nothing writes nothing. Where the environment requires approval
    for flags:write the change waits for a second member (only turning the flag off is exempt). Scripts need
    allow_script_control on the flag and are refused there.
    """,
    permission: "flags:write",
    scope: :environment,
    input: Input,
    output: EnvFlag,
    http: {:post, "/api/v1/environments/:env_id/flags/:key/state"},
    risk: :write,
    toolset: :flags,
    confirm: :production,
    approval: true,
    examples: [
      %{
        input: %{
          env_id: "env_01h455vb4pex5vsknk084sn02q",
          key: "new-checkout",
          enabled: true,
          rollout: %{rule_id: "r1", percent: 25},
          comment: "ramp to 25 %"
        },
        output: %{
          id: "flg_01h455vb4pex5vsknk084sn02q",
          project_id: "prj_01h455vb4pex5vsknk084sn02q",
          key: "new-checkout",
          name: "New checkout",
          description: nil,
          value_type: "boolean",
          variants: [%{key: "on", value: true}, %{key: "off", value: false}],
          value_schema: nil,
          enum_values: nil,
          lifecycle: "temporary",
          owner_member_id: nil,
          tags: [],
          expires_on: nil,
          client_visible: false,
          archived_at: nil,
          updated_at: "2026-03-01T10:00:00.000Z",
          env_id: "env_01h455vb4pex5vsknk084sn02q",
          version: 4,
          enabled: true,
          off_variant: "off",
          default_serve: %{variant: "off"},
          rules: [%{id: "r1", expr: "true", rollout: 25_000, split: [["on", 100_000]]}],
          targets: %{},
          prerequisites: [],
          bucket_by: "user",
          track_exposures: true,
          hook_enabled: false,
          allow_user_overrides: false,
          allow_script_control: true,
          locality: "local",
          updated_by: "scv_01h455vb4pex5vsknk084sn02q"
        },
        note: "a script ramping its own rollout"
      }
    ]

  # the kill switch alone never waits (as flags.toggle); a rollout change or turning on does
  @impl Ket.Op
  def approval_exempt?(input), do: input.enabled == false and is_nil(input.rollout)

  @impl Ket.Op
  def approval_base(input, t), do: EnvFlag.approval_base(t.env_id, input.key)

  @impl true
  def run(actor, input, opts) do
    target = opts[:target]

    rollout =
      input.rollout && %{percent: input.rollout[:percent], rule_id: input.rollout[:rule_id]}

    patch = %{enabled: input.enabled, rollout: rollout}

    # the lock (held to the Op's commit) makes the gate checks and the change see the same state
    with :ok <- some_change(patch),
         :ok <- Store.serialize(target.env_id, input.key),
         {:ok, old} <- Store.get(target.env_id, input.key),
         :ok <- script_gate(actor, old, target),
         {:ok, new} <- Store.set_state(target.env_id, input.key, patch, input.comment, actor) do
      changes =
        old
        |> Definition.diff(new, [:enabled, :default_serve, :rules, :version])
        |> Map.put(:comment, input.comment)
        |> then(&if(rollout, do: Map.put(&1, :rollout, rollout), else: &1))

      {:ok, EnvFlag.render(new), changes}
    end
  end

  defp some_change(%{enabled: nil, rollout: nil}),
    do: {:error, Error.new(:invalid_input, "pass enabled and/or rollout")}

  defp some_change(_patch), do: :ok

  @doc false
  # the gates a write of a flag's env state passes beyond flags:write; shared with the rollout plan Ops
  def script_gate(actor, key, target) when is_binary(key) do
    with {:ok, flag} <- Store.get(target.env_id, key), do: script_gate(actor, flag, target)
  end

  def script_gate(actor, flag, target) do
    with :ok <- script_allowed(actor, flag, target.env), do: branch_allowed(actor, flag, target)
  end

  defp script_allowed(%Actor{kind: :script}, %{allow_script_control: false, key: key}, _env),
    do:
      forbidden(
        "flag #{key} does not allow script control in this environment (allow_script_control)",
        "script_control_disabled"
      )

  # a non-exempt script call already became an approval request at the gate; a script's kill switch in a
  # protected environment stays refused
  defp script_allowed(%Actor{kind: :script}, _flag, env) do
    if "flags:write" in List.wrap((env.settings || %{})["require_approval"]),
      do:
        forbidden(
          "environment #{env.slug} requires approval for flag changes",
          "approval_required"
        ),
      else: :ok
  end

  defp script_allowed(_actor, _flag, _env), do: :ok

  defp branch_allowed(actor, %{value_type: :branch}, target) do
    if Authz.can?(actor, "scripts:deploy", target),
      do: :ok,
      else: forbidden("a branch flag's state is a deploy: scripts:deploy is needed", "deploy")
  end

  defp branch_allowed(_actor, _flag, _target), do: :ok

  defp forbidden(msg, reason), do: {:error, Error.new(:forbidden, msg, %{reason: reason})}
end
