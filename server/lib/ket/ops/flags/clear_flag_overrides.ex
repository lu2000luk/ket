defmodule Ket.Ops.Flags.ClearFlagOverrides do
  @moduledoc """
  Op `flags.clear_flag_overrides` (05 §10.4): removes the per-user overrides of one flag, a batch of users per call.
  The writes go through each user's shard owner outside the Op transaction, synced after the commit.
  """

  alias Ket.Flags.{Overrides, Store}
  alias Ket.Ops.Flags.Definition
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "FlagsClearFlagOverridesInput",
      type: :object,
      properties: %{
        env_id: %Schema{type: :string, description: "Environment id (`env_...`)"},
        key: Definition.key_property(),
        limit: %Schema{
          type: :integer,
          minimum: 1,
          maximum: 500,
          description: "users per call (default 200)"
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
      title: "FlagsClearFlagOverridesOutput",
      type: :object,
      properties: %{
        id: %Schema{type: :string, description: "the flag's `flg_` id"},
        flag_key: %Schema{type: :string},
        cleared: %Schema{type: :array, items: %Schema{type: :string}, description: "usr_ ids"},
        more: %Schema{type: :boolean, description: "more users hold an override: call again"}
      }
    })
  end

  use Ket.Op,
    name: "flags.clear_flag_overrides",
    summary: "Remove every user's override of a flag",
    description: """
    Removes the per-user overrides of the flag in this environment for up to `limit` users (default 200) and
    returns their usr_ ids; while `more` is true, call again. Those users are evaluated by the flag's rules
    again. One audit row lists the cleared users (flags.list_override_history). Reads the flushed User Store, so
    an override set within the last flush interval (about a second) can survive: list again after a moment.
    """,
    permission: "flags:write",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:post, "/api/v1/environments/:env_id/flags/:key/overrides/clear_all"},
    risk: :write,
    toolset: :flags,
    examples: [
      %{
        input: %{env_id: "env_01h455vb4pex5vsknk084sn02q", key: "new-checkout"},
        output: %{
          id: "flg_01h455vb4pex5vsknk084sn02q",
          flag_key: "new-checkout",
          cleared: ["usr_01h455vb4pex5vsknk084sn02q"],
          more: false
        },
        note: "before removing a variant"
      }
    ]

  # up to `limit` shard writes: all before the audit transaction opens
  @impl true
  def prepare(_actor, input, opts),
    do: with({:ok, w} <- clear(input, opts), do: {:ok, Keyword.put(opts, :written, w)})

  @impl true
  def run(_actor, input, opts) do
    env_id = opts[:target].env_id

    with {:ok, {flag, ids, more}} <- written(input, opts) do
      Ket.Repo.after_commit(fn -> Enum.each(ids, &Overrides.sync(env_id, %{user_id: &1})) end)

      {:ok, %{id: flag.id, flag_key: flag.key, cleared: ids, more: more},
       %{flag_key: flag.key, cleared: ids}}
    end
  end

  defp written(input, opts) do
    case Keyword.fetch(opts, :written) do
      {:ok, w} -> {:ok, w}
      :error -> clear(input, opts)
    end
  end

  defp clear(input, opts) do
    env_id = opts[:target].env_id

    with {:ok, flag} <- Store.get(env_id, input.key),
         {:ok, ids, more} <- Overrides.clear_flag(env_id, input.key, input.limit || 200),
         do: {:ok, {flag, ids, more}}
  end
end
