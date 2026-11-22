defmodule Ket.Ops.AI.Settings do
  @moduledoc false
  require OpenApiSpex
  alias OpenApiSpex.Schema

  OpenApiSpex.schema(%{
    title: "AISettings",
    type: :object,
    properties: %{
      env_id: %Schema{type: :string},
      drain_max_ms: %Schema{
        type: :integer,
        nullable: true,
        description:
          "longest a drain runs after the client left (ms); null = the node default (300 s)"
      }
    }
  })

  @doc false
  def view(env) do
    ms =
      case env.settings do
        %{"ai" => %{"drain_max_ms" => ms}} when is_integer(ms) and ms > 0 -> ms
        _ -> nil
      end

    %{env_id: env.id, drain_max_ms: ms}
  end
end

defmodule Ket.Ops.AI.Settings.Get do
  @moduledoc "Op `ai_settings.get` (04 §3.6): an environment's AI proxy settings."

  alias Ket.Ops.AI.Settings
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AISettingsGetInput",
      type: :object,
      properties: %{env_id: %Schema{type: :string, description: "Environment id (`env_...`)"}},
      required: [:env_id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "ai_settings.get",
    summary: "Read an environment's AI proxy settings",
    description: """
    Reads the per-environment AI proxy settings: drain_max_ms, the longest a `drain` client-abort policy keeps
    reading after the client left (null = the node default, 300 s).
    """,
    permission: "ai:read",
    scope: :environment,
    input: Input,
    output: Settings,
    http: {:get, "/api/v1/environments/:env_id/ai/settings"},
    risk: :read,
    toolset: :ai,
    examples: [
      %{
        input: %{env_id: "env_01h455vb4pex5vsknk084sn02q"},
        output: %{env_id: "env_01h455vb4pex5vsknk084sn02q", drain_max_ms: nil},
        note: "the node default"
      }
    ]

  @impl true
  def run(_actor, _input, opts), do: {:ok, Settings.view(opts[:target].env)}
end

defmodule Ket.Ops.AI.Settings.Update do
  @moduledoc "Op `ai_settings.update` (04 §3.6): change an environment's AI proxy settings."

  alias Ket.Ops.AI.Settings
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AISettingsUpdateInput",
      type: :object,
      properties: %{
        env_id: %Schema{type: :string, description: "Environment id (`env_...`)"},
        drain_max_ms: %Schema{
          type: :integer,
          minimum: 0,
          maximum: 3_600_000,
          description: "1..3600000 ms; 0 restores the node default"
        }
      },
      required: [:env_id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "ai_settings.update",
    summary: "Change an environment's AI proxy settings",
    description: """
    Sets drain_max_ms (1..3600000 ms, 0 restores the node default of 300 s): how long a `drain` client-abort policy keeps
    reading the upstream after the client left before it is cut (abort_action drain_cut). Omitted fields are kept.
    Proxy nodes apply the change within the snapshot TTL (60 s), this node at once.
    """,
    permission: "ai:admin",
    scope: :environment,
    input: Input,
    output: Settings,
    http: {:patch, "/api/v1/environments/:env_id/ai/settings"},
    risk: :write,
    toolset: :ai,
    idempotent: true,
    examples: [
      %{
        input: %{env_id: "env_01h455vb4pex5vsknk084sn02q", drain_max_ms: 60_000},
        output: %{env_id: "env_01h455vb4pex5vsknk084sn02q", drain_max_ms: 60_000},
        note: "cut drains after a minute"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    # re-read under lock: `settings` is rewritten whole, a stale copy would revert a concurrent change
    env = Ket.Tenancy.lock_environment(opts[:target].env)
    old = Map.get(env.settings || %{}, "ai", %{})

    new =
      case Map.fetch(Ket.Op.params(input), :drain_max_ms) do
        {:ok, 0} -> Map.delete(old, "drain_max_ms")
        {:ok, ms} -> Map.put(old, "drain_max_ms", ms)
        :error -> old
      end

    with {:ok, env} <-
           Ket.Tenancy.update_environment(env, %{
             settings: Map.put(env.settings || %{}, "ai", new)
           }) do
      Ket.Repo.after_commit(fn -> Ket.AI.Snapshot.flush(env.id, nil) end)
      {:ok, Settings.view(env), %{ai: [old, new]}}
    end
  end
end
