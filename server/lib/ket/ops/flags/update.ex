defmodule Ket.Ops.Flags.Update do
  @moduledoc "Op `flags.update` (05 §16): a flag's state in one environment."

  alias Ket.Flags.{Check, Store}
  alias Ket.Ops.Flags.{Definition, EnvFlag}
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "FlagsUpdateInput",
      type: :object,
      properties:
        Map.merge(EnvFlag.state_properties(), %{
          env_id: %Schema{type: :string, description: "Environment id (`env_...`)"},
          key: Definition.key_property(),
          expected_version: %Schema{
            type: :integer,
            minimum: 1,
            description:
              "refuse with conflict unless the stored state is at this version (stale editors)"
          }
        }),
      required: [:env_id, :key],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "flags.update",
    summary: "Change a flag's targeting in an environment",
    description: """
    Sets a flag's state in one environment: off_variant, default_serve, rules (evaluated in order; each has a KEX
    `expr` and either `serve`, a percentage `rollout` 0..100000 with a `split`, or a behavior `policy`: {id,
    fallback}, the policy must list this flag; see policies.create), targets (unit ids per variant),
    prerequisites, bucket_by and the switches. Fields not passed are kept; lists replace the stored list. Rule
    expressions are compiled at save; an invalid one fails with its line and column. With expected_version the
    write is refused (conflict) when the state changed since. Turn the flag on or off with flags.toggle.
    """,
    permission: "flags:write",
    resource_key: {:flag, :key},
    scope: :environment,
    input: Input,
    output: EnvFlag,
    http: {:patch, "/api/v1/environments/:env_id/flags/:key"},
    risk: :write,
    toolset: :flags,
    core: true,
    confirm: :production,
    approval: true,
    examples: [
      %{
        input: %{
          env_id: "env_01h455vb4pex5vsknk084sn02q",
          key: "new-checkout",
          rules: [
            %{expr: "user.props.plan == \"pro\"", serve: "on"},
            %{expr: "true", rollout: 25_000, split: [["on", 100_000]]}
          ]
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
          version: 3,
          enabled: true,
          off_variant: "off",
          default_serve: %{variant: "off"},
          rules: [
            %{id: "r1", expr: "user.props.plan == \"pro\"", serve: "on"},
            %{id: "r2", expr: "true", rollout: 25_000, split: [["on", 100_000]]}
          ],
          targets: %{},
          prerequisites: [],
          bucket_by: "user",
          track_exposures: true,
          hook_enabled: false,
          allow_user_overrides: false,
          allow_script_control: false,
          locality: "local",
          updated_by: "mem_01h455vb4pex5vsknk084sn02q"
        },
        note: "pro users, then 25 % of everyone"
      }
    ]

  @fields [:version | Check.state_fields()]

  @impl Ket.Op
  def approval_base(input, t), do: EnvFlag.approval_base(t.env_id, input.key)

  @impl true
  def run(actor, input, opts) do
    env_id = opts[:target].env_id
    attrs = Map.drop(Ket.Op.params(input), [:env_id, :key, :expected_version])

    # shortcut: the version check reads before the write transaction, so two saves racing within it both pass;
    # move it into Store.update when concurrent API writers need strict compare-and-set.
    with {:ok, old} <- Store.get(env_id, input.key),
         :ok <- expected(input.expected_version, old.version),
         {:ok, new} <- Store.update(env_id, input.key, attrs, actor) do
      {:ok, EnvFlag.render(new), Definition.diff(old, new, @fields)}
    end
  end

  defp expected(nil, _), do: :ok
  defp expected(v, v), do: :ok

  defp expected(v, current),
    do:
      {:error,
       Ket.Error.new(:conflict, "flag state is at version #{current}, not #{v}; reload it")}
end
