defmodule Ket.Ops.EnvDataKeys.Schemas do
  @moduledoc false
  alias OpenApiSpex.Schema

  @env "env_01h455vb4pex5vsknk084sn02q"

  def env, do: @env
  def env_id, do: %Schema{type: :string, description: "Environment id (`env_...`)"}

  def key,
    do: %Schema{
      type: :object,
      properties: %{
        kid: %Schema{
          type: :string,
          description: "`<env_id>:<n>`, written in each sealed object's header"
        },
        state: %Schema{
          type: :string,
          enum: ["active", "retired", "destroyed"],
          description:
            "active seals new objects; retired still opens old ones; destroyed is crypto-shredded"
        },
        wrap_kid: %Schema{
          type: :string,
          description: "the vault key (keyring kid or kms:…) wrapping it"
        },
        created_at: %Schema{type: :string, format: :"date-time"},
        updated_at: %Schema{type: :string, format: :"date-time"}
      }
    }

  def example(n, state),
    do: %{
      kid: "#{@env}:#{n}",
      state: state,
      wrap_kid: "k1",
      created_at: "2026-03-01T10:00:00.000Z",
      updated_at: "2026-03-01T10:00:00.000Z"
    }

  def render(k), do: %{k | state: to_string(k.state)}
end

defmodule Ket.Ops.EnvDataKeys.List do
  @moduledoc "Op `env_data_keys.list` (06 §5.8): an environment's object encryption keys."
  alias Ket.Ops.EnvDataKeys.Schemas
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "EnvDataKeysListInput",
      type: :object,
      properties: %{env_id: Schemas.env_id()},
      required: [:env_id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "EnvDataKeysListOutput",
      type: :object,
      properties: %{
        keys: %Schema{type: :array, items: Schemas.key()},
        encrypted_kinds: %Schema{
          type: :array,
          items: %Schema{type: :string},
          description: "object kinds sealed at rest"
        }
      }
    })
  end

  use Ket.Op,
    name: "env_data_keys.list",
    summary: "List an environment's object encryption keys",
    description: """
    The AES-256 data keys that seal the environment's personal-data objects at rest (crash dumps, attachments,
    feedback media, replays, exports, AI bodies), newest first: kid, state (active, retired, destroyed) and the
    vault key wrapping each. Key bytes are never returned.
    """,
    permission: "compliance:read",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/environments/:env_id/data_keys"},
    risk: :read,
    toolset: :compliance,
    examples: [
      %{
        input: %{env_id: Schemas.env()},
        output: %{
          keys: [Schemas.example(2, "active"), Schemas.example(1, "retired")],
          encrypted_kinds: [
            "crash-dumps",
            "attachments",
            "feedback-media",
            "replay",
            "exports",
            "ai-bodies"
          ]
        },
        note: "after one rotation"
      }
    ]

  @impl true
  def run(_actor, _input, opts) do
    {:ok,
     %{
       keys: opts[:target].env_id |> Ket.Storage.data_keys() |> Enum.map(&Schemas.render/1),
       encrypted_kinds: Ket.Storage.encrypted_kinds()
     }}
  end
end

defmodule Ket.Ops.EnvDataKeys.Rotate do
  @moduledoc "Op `env_data_keys.rotate` (06 §5.8): a new active object data key."
  alias Ket.Error
  alias Ket.Ops.EnvDataKeys.Schemas
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "EnvDataKeysRotateInput",
      type: :object,
      properties: %{env_id: Schemas.env_id()},
      required: [:env_id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "EnvDataKeysRotateOutput",
      type: :object,
      properties: %{kid: %Schema{type: :string, description: "the new active kid"}}
    })
  end

  use Ket.Op,
    name: "env_data_keys.rotate",
    summary: "Rotate an environment's object encryption key",
    description: """
    Creates a new active data key for the environment's sealed objects; the previous one becomes retired and
    still opens the objects it sealed until they expire (objects are not re-encrypted). Rotating the vault key
    that wraps these keys is vault.rewrap instead.
    """,
    permission: "compliance:admin",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:post, "/api/v1/environments/:env_id/data_keys/rotate"},
    risk: :write,
    confirm: :always,
    toolset: :compliance,
    examples: [
      %{input: %{env_id: Schemas.env()}, output: %{kid: Schemas.env() <> ":2"}, note: "rotate"}
    ]

  @impl true
  def run(_actor, _input, opts) do
    case Ket.Storage.rotate_data_key(opts[:target].env_id) do
      {:ok, kid} ->
        {:ok, %{kid: kid}, %{kid: [nil, kid]}}

      {:error, :destroyed} ->
        {:error, Error.new(:conflict, "the environment's keys were destroyed")}

      {:error, _} ->
        {:error, Error.new(:unavailable, "no encryption key configured")}
    end
  end
end
