defmodule Ket.Ops.Users.SetProperties do
  @moduledoc """
  Op `users.set_properties` (02 §15): sets a user's properties by writing a `$set` event through
  `Ket.Ingest.append_server/3` (limits, governance, WAL; the properties land in ClickHouse within seconds).
  """

  alias Ket.Error
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "UsersSetPropertiesInput",
      type: :object,
      properties: %{
        env_id: %Schema{type: :string, description: "Environment id (`env_...`)"},
        app_user_id: %Schema{
          type: :string,
          minLength: 1,
          maxLength: 200,
          description: "the app's user id"
        },
        anonymous_id: %Schema{
          type: :string,
          minLength: 1,
          maxLength: 200,
          description: "or an anonymous id"
        },
        set: %Schema{type: :object, additionalProperties: true, description: "properties to set"},
        set_once: %Schema{
          type: :object,
          additionalProperties: true,
          description: "set only where not set yet"
        },
        unset: %Schema{
          type: :array,
          maxItems: 100,
          items: %Schema{type: :string, minLength: 1, maxLength: 200},
          description: "property keys to remove"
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
      title: "UsersSetPropertiesOutput",
      type: :object,
      properties: %{
        accepted: %Schema{type: :integer},
        rejected: %Schema{
          type: :array,
          items: %Schema{type: :object, additionalProperties: true},
          description: "why the event was refused (limits, governance)"
        }
      }
    })
  end

  use Ket.Op,
    name: "users.set_properties",
    summary: "Set a user's properties",
    description: """
    Sets, sets once or removes properties of one end user, named by `app_user_id` or `anonymous_id` (the ids the
    app sends; the `usr_` id derives from them). Writes a `$set` event as a server key would (limits, PII
    governance and hooks apply), so the change shows in reads within seconds and later events keep it.
    `accepted` is 1 when the event was stored, else `rejected` says why.
    """,
    permission: "users:write",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:post, "/api/v1/environments/:env_id/users/properties"},
    risk: :write,
    toolset: :users,
    examples: [
      %{
        input: %{
          env_id: "env_01h455vb4pex5vsknk084sn02q",
          app_user_id: "42",
          set: %{"plan" => "pro"},
          unset: ["trial_ends"]
        },
        output: %{accepted: 1, rejected: []},
        note: "upgrade a user to pro"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    ids = input |> Map.take([:app_user_id, :anonymous_id]) |> Map.reject(&is_nil(elem(&1, 1)))

    cond do
      map_size(ids) != 1 ->
        {:error, Error.new(:invalid_input, "give app_user_id or anonymous_id")}

      is_nil(input.set) and is_nil(input.set_once) and input.unset in [nil, []] ->
        {:error, Error.new(:invalid_input, "nothing to change: give set, set_once or unset")}

      true ->
        event =
          ids
          |> Map.new(fn {k, v} -> {Atom.to_string(k), v} end)
          |> Map.put("event", "$set")
          |> put("set", input.set)
          |> put("set_once", input.set_once)
          |> put("unset", input.unset)

        with {:ok, r} <- Ket.Ingest.append_server(opts[:target].env_id, [event]) do
          # keys only: values can be PII the governance would hash or drop
          {:ok, %{accepted: r.accepted, rejected: r.rejected},
           %{
             set: [nil, input.set && Map.keys(input.set)],
             set_once: [nil, input.set_once && Map.keys(input.set_once)],
             unset: [nil, input.unset]
           }}
        end
    end
  end

  defp put(map, _k, nil), do: map
  defp put(map, k, v), do: Map.put(map, k, v)
end
