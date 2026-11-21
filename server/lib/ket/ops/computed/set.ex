defmodule Ket.Ops.Computed.Set do
  @moduledoc "Op `computed.set` (02 §11.1, §15)."

  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "ComputedSetInput",
      type: :object,
      properties: %{
        env_id: %Schema{type: :string, description: "Environment id (`env_...`)"},
        key: %Schema{type: :string, minLength: 1, maxLength: 200},
        user_id: %Schema{type: :string, description: "`usr_` id, for a user-scoped key"},
        value: %Schema{description: "any JSON value, at most 64 KiB encoded"},
        ttl_ms: %Schema{type: :integer, minimum: 1, maximum: 315_360_000_000},
        public: %Schema{
          type: :boolean,
          description: "visibility public when this write defines the key"
        }
      },
      required: [:env_id, :key, :value],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "computed.set",
    summary: "Write a computed value",
    description: """
    Writes a computed value (JSON, at most 64 KiB): global, or with `user_id` for one user. An undefined key is
    defined on first write (scope from `user_id`, visibility secret, or public with `public: true`). `ttl_ms`
    overrides the key's default lifetime. The version increases on every write; last write wins.
    """,
    permission: "computed:write",
    scope: :environment,
    input: Input,
    output: Ket.Ops.Computed.Entry,
    http: {:put, "/api/v1/environments/:env_id/computed/:key"},
    risk: :write,
    toolset: :computed,
    idempotent: true,
    examples: [
      %{
        input: %{
          env_id: "env_01h455vb4pex5vsknk084sn02q",
          key: "pricing:discount",
          user_id: "usr_01h455vb4pex5vsknk084sn02q",
          value: 10
        },
        output: %{
          key: "pricing:discount",
          user_id: "usr_01h455vb4pex5vsknk084sn02q",
          value: 10,
          version: 1,
          updated_at: "2026-03-01T10:00:00.000Z",
          expires_at: nil
        },
        note: "a per-user value"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    o = Ket.Op.params(input)

    with {:ok, entry} <-
           Ket.Computed.put(actor, opts[:target].env_id, input.key, input.value,
             user_id: o[:user_id],
             ttl_ms: o[:ttl_ms],
             public: o[:public]
           ),
         do: {:ok, entry, %{input.key => [nil, entry.version]}}
  end
end
