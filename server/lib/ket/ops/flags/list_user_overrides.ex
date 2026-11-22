defmodule Ket.Ops.Flags.ListUserOverrides do
  @moduledoc "Op `flags.list_user_overrides` (05 §10.4): the user page's flag overrides panel."

  alias Ket.Flags.Overrides
  alias Ket.Ops.Flags.OverrideView
  alias Ket.Ops.Page
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "FlagsListUserOverridesInput",
      type: :object,
      properties:
        OverrideView.user_properties()
        |> Map.merge(Page.input())
        |> Map.merge(%{env_id: %Schema{type: :string, description: "Environment id (`env_...`)"}}),
      required: [:env_id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "FlagsListUserOverridesOutput",
      type: :object,
      properties: %{
        user_id: %Schema{type: :string},
        overrides: %Schema{type: :array, items: OverrideView},
        available_flags: %Schema{
          type: :array,
          description: "flags that honour user overrides here (the panel's add choices)",
          items: %Schema{
            type: :object,
            properties: %{
              flag_key: %Schema{type: :string},
              flag_name: %Schema{type: :string, nullable: true},
              variants: %Schema{type: :array, items: %Schema{type: :string}},
              enabled: %Schema{type: :boolean}
            }
          }
        },
        can_write: %Schema{type: :boolean, description: "the caller may set and clear overrides"},
        next: Page.next()
      }
    })
  end

  use Ket.Op,
    name: "flags.list_user_overrides",
    summary: "List one user's flag overrides",
    description: """
    Lists the live per-user flag overrides of the user (app_user_id, or user_id usr_...) in this environment, by
    flag key, `limit` per page: variant, the flag's variants, source (member:mem_..., api:key_..., script:scv_...),
    set_at, expires_at, and ignored with ignored_reason (flag_missing, archived, variant_missing,
    overrides_disabled when allow_user_overrides is off here, flag_disabled). available_flags lists the flags
    that honour overrides here; can_write says whether the caller may edit them.
    """,
    permission: "flags:read",
    resource_key: {:flag, :list},
    scope: :environment,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/environments/:env_id/flag_overrides"},
    risk: :read,
    toolset: :flags,
    page_items: :overrides,
    examples: [
      %{
        input: %{env_id: "env_01h455vb4pex5vsknk084sn02q", app_user_id: "u_42"},
        output: %{
          user_id: "usr_01h455vb4pex5vsknk084sn02q",
          overrides: [
            %{
              id: "flg_01h455vb4pex5vsknk084sn02q",
              flag_key: "new-checkout",
              flag_name: "New checkout",
              user_id: "usr_01h455vb4pex5vsknk084sn02q",
              variant: "on",
              variants: ["off", "on"],
              source: "api:key_01h455vb4pex5vsknk084sn02q",
              set_at: 1_772_359_200_000,
              expires_at: 1_772_445_600_000,
              allow_user_overrides: true,
              ignored: false,
              ignored_reason: nil
            }
          ],
          available_flags: [
            %{
              flag_key: "new-checkout",
              flag_name: "New checkout",
              variants: ["off", "on"],
              enabled: true
            }
          ],
          can_write: true,
          next: nil
        },
        note: "by app user id"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    target = opts[:target]
    env_id = target.env_id
    user = OverrideView.user(input)

    with {:ok, usr} <- Overrides.user_id(env_id, user),
         {:ok, list} <- Overrides.list(env_id, user),
         # R-19: a key whose grants match flag keys sees only those overrides
         list = Ket.Authz.filter_keys(actor, "flags:read", target, "flag", list, & &1.flag_key),
         {:ok, {page, next}} <- Ket.Repo.Page.list(list, & &1.flag_key, input.limit, input.after) do
      {:ok,
       %{
         user_id: usr,
         overrides: Enum.map(page, &Map.put(&1, :user_id, usr)),
         available_flags: Overrides.available(env_id),
         can_write: Ket.Authz.can?(actor, "flags:write", target),
         next: next
       }}
    end
  end
end
