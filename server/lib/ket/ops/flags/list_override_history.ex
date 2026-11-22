defmodule Ket.Ops.Flags.ListOverrideHistory do
  @moduledoc """
  Op `flags.list_override_history` (05 §10.4, OD-53): the audited per-user override changes of a flag or a user,
  newest first, from `audit_entries`.
  """

  alias Ket.Flags.Overrides
  alias Ket.Ops.Flags.OverrideView
  alias Ket.Ops.Page
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "FlagsListOverrideHistoryInput",
      type: :object,
      properties:
        OverrideView.user_properties()
        |> Map.merge(Page.input())
        |> Map.merge(%{
          env_id: %Schema{type: :string, description: "Environment id (`env_...`)"},
          key: %Schema{type: :string, description: "only this flag's overrides"}
        }),
      required: [:env_id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    pair = %Schema{
      type: :array,
      nullable: true,
      items: %Schema{nullable: true},
      description: "[old, new]"
    }

    OpenApiSpex.schema(%{
      title: "FlagsListOverrideHistoryOutput",
      type: :object,
      properties: %{
        changes: %Schema{
          type: :array,
          items: %Schema{
            type: :object,
            properties: %{
              id: %Schema{type: :string, description: "the audit entry (`aud_...`)"},
              op: %Schema{type: :string},
              flag_key: %Schema{type: :string, nullable: true},
              user_id: %Schema{type: :string, nullable: true},
              variant: pair,
              expires_at: pair,
              cleared: %Schema{
                type: :array,
                nullable: true,
                items: %Schema{type: :string},
                description: "the users of a flags.clear_flag_overrides call"
              },
              actor_kind: %Schema{type: :string},
              actor_id: %Schema{type: :string},
              on_behalf_of: %Schema{type: :string, nullable: true},
              at: %Schema{type: :string, format: :"date-time"}
            }
          }
        },
        next: Page.next()
      }
    })
  end

  use Ket.Op,
    name: "flags.list_override_history",
    summary: "List per-user override changes",
    description: """
    Lists the audited per-user override changes in this environment, newest first: who (actor_kind, actor_id)
    set or cleared which user's override of which flag, the variant and expiry as [old, new], and bulk clears.
    Filter by flag `key` (the flag's override history) and/or the user (app_user_id or user_id). `limit` per
    page; a sparse filter can return a short page with a `next` to continue.
    """,
    permission: "flags:read",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/environments/:env_id/flag_overrides/history"},
    risk: :read,
    toolset: :flags,
    examples: [
      %{
        input: %{env_id: "env_01h455vb4pex5vsknk084sn02q", key: "new-checkout"},
        output: %{
          changes: [
            %{
              id: "aud_01h455vb4pex5vsknk084sn02q",
              op: "flags.set_user_override",
              flag_key: "new-checkout",
              user_id: "usr_01h455vb4pex5vsknk084sn02q",
              variant: [nil, "on"],
              expires_at: [nil, 1_772_445_600_000],
              cleared: nil,
              actor_kind: "member",
              actor_id: "mem_01h455vb4pex5vsknk084sn02q",
              on_behalf_of: nil,
              at: "2026-03-01T10:00:00.000Z"
            }
          ],
          next: nil
        },
        note: "a flag's override history"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    target = opts[:target]
    user = OverrideView.user(input)

    with {:ok, usr} <- history_user(target.env_id, user),
         {:ok, {changes, next}} <-
           Overrides.history(target.org_id, target.env_id,
             key: input.key,
             user_id: usr,
             limit: input.limit,
             after: input.after
           ),
         do: {:ok, %{changes: changes, next: next}}
  end

  defp history_user(_env_id, user) when map_size(user) == 0, do: {:ok, nil}
  defp history_user(env_id, user), do: Overrides.user_id(env_id, user)
end
