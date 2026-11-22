defmodule Ket.Ops.Flags.ListFlagOverrides do
  @moduledoc "Op `flags.list_flag_overrides` (05 §10.4): the users holding an override of one flag."

  alias Ket.Flags.{Overrides, Store}
  alias Ket.Ops.Flags.{Definition, OverrideView}
  alias Ket.Ops.Page
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "FlagsListFlagOverridesInput",
      type: :object,
      properties:
        Map.merge(Page.input(), %{
          env_id: %Schema{type: :string, description: "Environment id (`env_...`)"},
          key: Definition.key_property()
        }),
      required: [:env_id, :key],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "FlagsListFlagOverridesOutput",
      type: :object,
      properties: %{
        id: %Schema{type: :string, description: "the flag's `flg_` id"},
        flag_key: %Schema{type: :string},
        allow_user_overrides: %Schema{type: :boolean},
        overrides: %Schema{type: :array, items: OverrideView},
        next: Page.next()
      }
    })
  end

  use Ket.Op,
    name: "flags.list_flag_overrides",
    summary: "List the users overriding one flag",
    description: """
    Lists the users that hold a live per-user override of the flag in this environment, by usr_ id, `limit` per
    page: variant, source, set_at, expires_at. allow_user_overrides says whether evaluation honours them here.
    Read from the stored User Store, so an override set a moment ago may take a flush interval to appear.
    """,
    permission: "flags:read",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/environments/:env_id/flags/:key/overrides"},
    risk: :read,
    toolset: :flags,
    examples: [
      %{
        input: %{env_id: "env_01h455vb4pex5vsknk084sn02q", key: "new-checkout"},
        output: %{
          id: "flg_01h455vb4pex5vsknk084sn02q",
          flag_key: "new-checkout",
          allow_user_overrides: true,
          overrides: [
            %{
              flag_key: "new-checkout",
              user_id: "usr_01h455vb4pex5vsknk084sn02q",
              variant: "on",
              source: "member:mem_01h455vb4pex5vsknk084sn02q",
              set_at: 1_772_359_200_000,
              expires_at: nil
            }
          ],
          next: nil
        },
        note: "who sees a forced variant"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    env_id = opts[:target].env_id

    with {:ok, flag} <- Store.get(env_id, input.key),
         {:ok, {rows, next}} <- Overrides.holders(env_id, input.key, Page.opts(input)) do
      {:ok,
       %{
         id: flag.id,
         flag_key: flag.key,
         allow_user_overrides: flag.allow_user_overrides == true,
         overrides: Enum.map(rows, &Map.put(&1, :flag_key, flag.key)),
         next: next
       }}
    end
  end
end
