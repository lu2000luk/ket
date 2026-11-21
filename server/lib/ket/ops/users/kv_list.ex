defmodule Ket.Ops.Users.KvList do
  @moduledoc "Op `users.kv_list` (02 §15)."

  alias Ket.Ops.Page

  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "UsersKvListInput",
      type: :object,
      properties:
        Map.merge(Page.input(), %{
          env_id: %Schema{type: :string, description: "Environment id (`env_...`)"},
          user_id: %Schema{type: :string, description: "User id (`usr_...`)"},
          prefix: %Schema{
            type: :string,
            maxLength: 200,
            description: "only keys starting with this"
          }
        }),
      required: [:env_id, :user_id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "UsersKvListOutput",
      type: :object,
      properties: %{
        entries: %Schema{type: :array, items: Ket.Ops.Users.KvEntry},
        next: Page.next()
      },
      required: [:entries]
    })
  end

  use Ket.Op,
    name: "users.kv_list",
    summary: "List a user's User Store keys",
    description: """
    Lists the user's live User Store entries (at most 1000), optionally only the keys starting with `prefix`, sorted
    by key, `limit` per page (default 50; pass `next` as `after`). Reserved `$` keys are included.
    """,
    permission: "users:read",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/environments/:env_id/users/:user_id/kv"},
    risk: :read,
    toolset: :users,
    examples: [
      %{
        input: %{
          env_id: "env_01h455vb4pex5vsknk084sn02q",
          user_id: "usr_01h455vb4pex5vsknk084sn02q",
          prefix: "suggested"
        },
        output: %{
          entries: [%{key: "suggested.tab", value: "reports", version: 3}],
          next: nil
        },
        note: "keys with a prefix"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, entries} <-
           Ket.UserKV.list(opts[:target].env_id, input.user_id, input.prefix || ""),
         {:ok, {entries, next}} <-
           Ket.Repo.Page.list(entries, & &1.key, input.limit, input.after) do
      {:ok, %{entries: entries, next: next}}
    end
  end
end
