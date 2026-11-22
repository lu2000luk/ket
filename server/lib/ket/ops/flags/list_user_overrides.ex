defmodule Ket.Ops.Flags.ListUserOverrides do
  @moduledoc "Op `flags.list_user_overrides` (05 §10.4): the user page's flag overrides panel."

  alias Ket.Flags.Overrides
  alias Ket.Ops.Flags.OverrideView
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "FlagsListUserOverridesInput",
      type: :object,
      properties:
        Map.merge(OverrideView.user_properties(), %{
          env_id: %Schema{type: :string, description: "Environment id (`env_...`)"}
        }),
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
        overrides: %Schema{type: :array, items: OverrideView}
      }
    })
  end

  use Ket.Op,
    name: "flags.list_user_overrides",
    summary: "List one user's flag overrides",
    description: """
    Lists every per-user flag override of the user (app_user_id, or user_id usr_...) in this environment, by flag
    key: variant, source (who set it: member, API key, script), set_at, expires_at, and ignored (true when the
    flag no longer exists, lacks the variant or does not allow user overrides here).
    """,
    permission: "flags:read",
    resource_key: {:flag, :list},
    scope: :environment,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/environments/:env_id/flag_overrides"},
    risk: :read,
    toolset: :flags,
    examples: [
      %{
        input: %{env_id: "env_01h455vb4pex5vsknk084sn02q", app_user_id: "u_42"},
        output: %{
          user_id: "usr_01h455vb4pex5vsknk084sn02q",
          overrides: [
            %{
              id: "flg_01h455vb4pex5vsknk084sn02q",
              flag_key: "new-checkout",
              user_id: "usr_01h455vb4pex5vsknk084sn02q",
              variant: "on",
              source: "api",
              set_at: 1_772_359_200_000,
              expires_at: 1_772_445_600_000
            }
          ]
        },
        note: "by app user id"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    env_id = opts[:target].env_id
    user = OverrideView.user(input)

    with {:ok, usr} <- Overrides.user_id(env_id, user),
         {:ok, list} <- Overrides.list(env_id, user) do
      # R-19: a key whose grants match flag keys sees only those overrides
      list =
        Ket.Authz.filter_keys(actor, "flags:read", opts[:target], "flag", list, & &1.flag_key)

      {:ok, %{user_id: usr, overrides: Enum.map(list, &Map.put(&1, :user_id, usr))}}
    end
  end
end
