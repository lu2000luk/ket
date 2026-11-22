defmodule Ket.Ops.Flags.Diff do
  @moduledoc """
  Op `flags.diff` (05 §1: revisions diff, per-environment compare): two revisions of a flag, a revision against
  the current state, or this environment's state against another environment's.
  """

  alias Ket.Flags.Store
  alias Ket.Ops.Flags.Definition
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "FlagsDiffInput",
      type: :object,
      properties: %{
        env_id: %Schema{type: :string, description: "Environment id (`env_...`)"},
        key: Definition.key_property(),
        from_version: %Schema{
          type: :integer,
          minimum: 1,
          description: "default: the version before to_version"
        },
        to_version: %Schema{
          type: :integer,
          minimum: 1,
          description: "default: the current version"
        },
        other_env_id: %Schema{
          type: :string,
          description: "compare the current state here (from) with the current state there (to)"
        },
        definition: %Schema{type: :boolean, description: "diff definition revisions instead"}
      },
      required: [:env_id, :key],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "FlagsDiffOutput",
      type: :object,
      properties: %{
        from: %Schema{type: :object, description: "{env_id, version}"},
        to: %Schema{type: :object, description: "{env_id, version}"},
        changes: %Schema{
          type: :object,
          description: "field -> [from, to] for every field that differs"
        }
      }
    })
  end

  use Ket.Op,
    name: "flags.diff",
    summary: "Compare two states of a flag",
    description: """
    Shows what differs between two states of a flag as field -> [from, to] (enabled, off_variant,
    default_serve, rules without their compiled form, targets, prerequisites, bucket_by, switches). Compare two
    revisions (from_version, to_version; to_version defaults to the current version, from_version to the one
    before it), or this environment with other_env_id (current states). definition: true diffs definition
    revisions (name, variants, schema, lifecycle...).
    """,
    permission: "flags:read",
    resource_key: {:flag, :key},
    scope: :environment,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/environments/:env_id/flags/:key/diff"},
    risk: :read,
    toolset: :flags,
    examples: [
      %{
        input: %{env_id: "env_01h455vb4pex5vsknk084sn02q", key: "new-checkout", from_version: 3},
        output: %{
          from: %{env_id: "env_01h455vb4pex5vsknk084sn02q", version: 3},
          to: %{env_id: "env_01h455vb4pex5vsknk084sn02q", version: 4},
          changes: %{enabled: [false, true], default_serve: [%{variant: "off"}, %{variant: "on"}]}
        },
        note: "what changed since version 3"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    if input.other_env_id,
      do: envs(actor, opts[:target], input),
      else: versions(opts[:target].env_id, input, input.definition == true)
  end

  defp envs(actor, t, input) do
    with :ok <- Definition.can_read(actor, t, input.other_env_id, input.key),
         {:ok, a} <- Store.get(t.env_id, input.key),
         {:ok, b} <- Store.get(input.other_env_id, input.key) do
      {:ok,
       %{
         from: %{env_id: a.env_id, version: a.version},
         to: %{env_id: b.env_id, version: b.version},
         changes: Store.diff(a, b)
       }}
    end
  end

  defp versions(env_id, input, defn) do
    with {:ok, to} <- to_version(env_id, input, defn),
         from = input.from_version || max(to - 1, 1),
         {:ok, a} <- state(env_id, input.key, from, defn),
         {:ok, b} <- state(env_id, input.key, to, defn) do
      env = if defn, do: nil, else: env_id

      {:ok,
       %{
         from: %{env_id: env, version: from},
         to: %{env_id: env, version: to},
         changes: if(defn, do: map_diff(a, b), else: Store.diff(a, b))
       }}
    end
  end

  defp to_version(_env_id, %{to_version: v}, _defn) when is_integer(v), do: {:ok, v}

  defp to_version(env_id, input, defn) do
    case Store.revisions(env_id, input.key, definition: defn, limit: 1) do
      {:ok, [r]} -> {:ok, r.version}
      {:ok, []} -> {:ok, 1}
      error -> error
    end
  end

  defp state(env_id, key, version, false), do: Store.state_at(env_id, key, version)

  defp state(env_id, key, version, true) do
    with {:ok, r} <- Store.revision(env_id, key, version, definition: true), do: {:ok, r.state}
  end

  defp map_diff(a, b) do
    for k <- Enum.uniq(Map.keys(a) ++ Map.keys(b)),
        Map.get(a, k) != Map.get(b, k),
        into: %{},
        do: {k, [Map.get(a, k), Map.get(b, k)]}
  end
end
