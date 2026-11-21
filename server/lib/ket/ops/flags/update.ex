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
          key: Definition.key_property()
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
    `expr` and either `serve` or a percentage `rollout` 0..100000 with a `split`), targets (unit ids per variant),
    prerequisites, bucket_by and the switches. Fields not passed are kept; lists replace the stored list. Rule
    expressions are compiled at save; an invalid one fails with its line and column. Turn the flag on or off
    with flags.toggle.
    """,
    permission: "flags:write",
    scope: :environment,
    input: Input,
    output: EnvFlag,
    http: {:patch, "/api/v1/environments/:env_id/flags/:key"},
    risk: :write,
    toolset: :flags,
    confirm: :production,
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
        note: "pro users, then 25 % of everyone"
      }
    ]

  @fields [:version | Check.state_fields()]

  @impl true
  def run(actor, input, opts) do
    env_id = opts[:target].env_id
    attrs = Map.drop(Ket.Op.params(input), [:env_id, :key])

    with {:ok, old} <- Store.get(env_id, input.key),
         {:ok, new} <- Store.update(env_id, input.key, attrs, actor) do
      {:ok, EnvFlag.render(new), Definition.diff(old, new, @fields)}
    end
  end
end
