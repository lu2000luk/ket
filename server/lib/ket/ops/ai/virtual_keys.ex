defmodule Ket.Ops.AI.VirtualKey do
  @moduledoc false
  require OpenApiSpex
  alias OpenApiSpex.Schema

  @env "env_01h455vb4pex5vsknk084sn02q"
  @id "key_01h455vb4pex5vsknk084sn02q"
  @ts "2026-03-01T10:00:00.000Z"

  @limits %Schema{
    type: :object,
    additionalProperties: false,
    description: "this key's own rate limits",
    properties: %{
      rpm: %Schema{type: :integer, minimum: 1},
      tpm: %Schema{type: :integer, minimum: 1},
      concurrency: %Schema{type: :integer, minimum: 1}
    }
  }

  OpenApiSpex.schema(%{
    title: "AiVirtualKey",
    type: :object,
    description:
      "a ket_vk_ key and its AI settings (04 §10.4); the token itself is shown only by create",
    properties: %{
      id: %Schema{type: :string},
      env_id: %Schema{type: :string},
      name: %Schema{type: :string},
      display_prefix: %Schema{type: :string},
      revoked: %Schema{type: :boolean},
      expires_at: %Schema{type: :string, format: :"date-time", nullable: true},
      last_used_at: %Schema{type: :string, format: :"date-time", nullable: true},
      inserted_at: %Schema{type: :string, format: :"date-time"},
      allowed_aliases: %Schema{type: :array, items: %Schema{type: :string}},
      allow_raw_models: %Schema{type: :boolean},
      budget_id: %Schema{type: :string, nullable: true},
      allowed_origins: %Schema{type: :array, items: %Schema{type: :string}},
      require_user_token: %Schema{type: :boolean},
      bound_user_id: %Schema{type: :string, nullable: true},
      rate_limits: @limits,
      callback_hosts: %Schema{type: :array, items: %Schema{type: :string}},
      store_conversations: %Schema{type: :boolean, nullable: true},
      updated_at: %Schema{type: :string, format: :"date-time"}
    }
  })

  @settings [
    :allowed_aliases,
    :allow_raw_models,
    :budget_id,
    :allowed_origins,
    :require_user_token,
    :bound_user_id,
    :rate_limits,
    :callback_hosts,
    :store_conversations
  ]

  @doc false
  def view(key, vk),
    do: %{
      id: key.id,
      env_id: key.env_id,
      name: key.name,
      display_prefix: key.display_prefix,
      revoked: key.revoked_at != nil,
      expires_at: key.expires_at,
      last_used_at: key.last_used_at,
      inserted_at: key.inserted_at,
      allowed_aliases: vk.allowed_aliases,
      allow_raw_models: vk.allow_raw_models,
      budget_id: vk.budget_id,
      allowed_origins: vk.allowed_origins,
      require_user_token: vk.require_user_token,
      bound_user_id: vk.bound_user_id,
      rate_limits: vk.rate_limits,
      callback_hosts: vk.callback_hosts,
      store_conversations: vk.store_conversations,
      updated_at: vk.updated_at
    }

  @doc false
  def ids, do: %{env_id: @env, id: @id}

  @doc false
  def example(extra \\ %{}),
    do:
      Map.merge(
        %{
          id: @id,
          env_id: @env,
          name: "web app",
          display_prefix: "ket_vk_4Fq2a",
          revoked: false,
          expires_at: nil,
          last_used_at: nil,
          inserted_at: @ts,
          allowed_aliases: ["default", "cheaper"],
          allow_raw_models: false,
          budget_id: nil,
          allowed_origins: ["https://app.example.com"],
          require_user_token: true,
          bound_user_id: nil,
          rate_limits: %{"rpm" => 30},
          callback_hosts: [],
          store_conversations: nil,
          updated_at: @ts
        },
        extra
      )

  @doc false
  def fields,
    do: %{
      name: %Schema{type: :string, minLength: 1, maxLength: 200},
      allowed_aliases: %Schema{
        type: :array,
        maxItems: 100,
        items: %Schema{type: :string},
        description: "model names the key may request (alias slugs, or provider/model names)"
      },
      allow_raw_models: %Schema{
        type: :boolean,
        description: "also every provider/model with direct access on (default false)"
      },
      budget_id: %Schema{
        type: :string,
        nullable: true,
        description: "a budget of the environment enforced on this key's requests"
      },
      allowed_origins: %Schema{
        type: :array,
        maxItems: 50,
        items: %Schema{type: :string},
        description:
          "browser origins (scheme://host[:port], or *) allowed to use the key; enables CORS"
      },
      require_user_token: %Schema{
        type: :boolean,
        description:
          "requests must carry a valid ket-user-token (default: true when origins are set)"
      },
      bound_user_id: %Schema{
        type: :string,
        nullable: true,
        description: "every request is this app user"
      },
      rate_limits: @limits,
      callback_hosts: %Schema{
        type: :array,
        maxItems: 50,
        items: %Schema{type: :string},
        description: "hosts (or *.domain) the key may name in a callback_url"
      },
      store_conversations: %Schema{
        type: :boolean,
        nullable: true,
        description: "overrides the environment's Store conversations for this key; null inherits"
      }
    }

  @doc false
  def changes(old, new) do
    for k <- [:name | @settings],
        Map.get(old, k) != Map.get(new, k),
        into: %{},
        do: {k, [Map.get(old, k), Map.get(new, k)]}
  end

  @doc false
  def env_id, do: %Schema{type: :string, description: "Environment id (`env_...`)"}

  @doc false
  def id, do: %Schema{type: :string, description: "the key's id (`key_...`)"}
end

defmodule Ket.Ops.AI.VirtualKeys.List do
  @moduledoc "Op `ai_virtual_keys.list` (04 §10.4, §18.1)."
  alias Ket.AI.Budgets
  alias Ket.Ops.AI.VirtualKey
  alias Ket.Ops.Page
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AiVirtualKeysListInput",
      type: :object,
      properties:
        Map.merge(
          %{
            env_id: VirtualKey.env_id(),
            revoked: %Schema{
              type: :boolean,
              description: "true lists only revoked keys, false only live ones (default: both)"
            }
          },
          Page.search_input("key name or prefix")
        ),
      required: [:env_id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AiVirtualKeysListOutput",
      type: :object,
      properties: %{
        virtual_keys: %Schema{type: :array, items: VirtualKey},
        next: Page.next(),
        total: Page.total()
      }
    })
  end

  use Ket.Op,
    name: "ai_virtual_keys.list",
    summary: "List AI virtual keys",
    description: """
    Lists the environment's AI virtual keys (ket_vk_, revoked ones included) with their AI settings: allowed
    model names, raw model access, linked budget, browser origins, user token requirement, bound user, own rate
    limits and callback hosts. Never returns the token. Paged by id with limit (default 50) and after; q searches
    the key's name and prefix, revoked narrows to revoked (true) or live (false) keys, total counts the matches.
    """,
    permission: "keys:read",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/environments/:env_id/ai/virtual-keys"},
    risk: :read,
    toolset: :ai,
    examples: [
      %{
        input: %{env_id: VirtualKey.ids().env_id},
        output: %{virtual_keys: [VirtualKey.example()], next: nil, total: 1},
        note: "every virtual key"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, {rows, next, total}} <-
           Budgets.list_virtual_keys(
             opts[:target].env_id,
             [revoked: input.revoked] ++ Page.opts(input)
           ),
         do:
           {:ok,
            %{
              virtual_keys: Enum.map(rows, fn {k, v} -> VirtualKey.view(k, v) end),
              next: next,
              total: total
            }}
  end
end

defmodule Ket.Ops.AI.VirtualKeys.Get do
  @moduledoc "Op `ai_virtual_keys.get` (04 §10.4)."
  alias Ket.AI.Budgets
  alias Ket.Ops.AI.VirtualKey

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AiVirtualKeysGetInput",
      type: :object,
      properties: %{env_id: VirtualKey.env_id(), id: VirtualKey.id()},
      required: [:env_id, :id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "ai_virtual_keys.get",
    summary: "Read an AI virtual key",
    description:
      "Reads one AI virtual key and its settings by its key id (`key_...`); never the token.",
    permission: "keys:read",
    scope: :environment,
    input: Input,
    output: VirtualKey,
    http: {:get, "/api/v1/environments/:env_id/ai/virtual-keys/:id"},
    risk: :read,
    toolset: :ai,
    examples: [%{input: VirtualKey.ids(), output: VirtualKey.example(), note: "one key"}]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, {k, v}} <- Budgets.get_virtual_key(opts[:target].env_id, input.id),
         do: {:ok, VirtualKey.view(k, v)}
  end
end

defmodule Ket.Ops.AI.VirtualKeys.Create do
  @moduledoc "Op `ai_virtual_keys.create` (04 §10.4)."
  alias Ket.AI.Budgets
  alias Ket.Ops.AI.VirtualKey
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AiVirtualKeysCreateInput",
      type: :object,
      properties:
        VirtualKey.fields()
        |> Map.put(:env_id, VirtualKey.env_id())
        |> Map.put(:expires_at, %Schema{type: :string, format: :"date-time"}),
      required: [:env_id, :name],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AiVirtualKeysCreateOutput",
      type: :object,
      properties: %{
        token: %Schema{type: :string, description: "the ket_vk_ key; shown only here"},
        virtual_key: VirtualKey
      }
    })
  end

  use Ket.Op,
    name: "ai_virtual_keys.create",
    summary: "Create an AI virtual key",
    description: """
    Issues a ket_vk_ key for the environment: it calls only the AI proxy (/ai/v1), with only the models in
    allowed_aliases (plus every provider/model with direct access on when allow_raw_models). budget_id links a
    budget enforced on the key's requests; rate_limits {rpm, tpm, concurrency} apply to the key alone. For use
    from browsers set allowed_origins: CORS answers those origins and others get 403; require_user_token (default
    on with origins) then makes every request prove its end user with a ket-user-token minted by the customer
    backend (ket.ai.mintUserToken). bound_user_id pins every request to one app user. callback_hosts lists the
    hosts the key may use in callback_url. The token is returned once.
    """,
    permission: "keys:write",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:post, "/api/v1/environments/:env_id/ai/virtual-keys"},
    risk: :write,
    sensitive: true,
    toolset: :ai,
    undo: {:inverse, "ai_virtual_keys.revoke"},
    examples: [
      %{
        input: %{
          env_id: VirtualKey.ids().env_id,
          name: "web app",
          allowed_aliases: ["default", "cheaper"],
          allowed_origins: ["https://app.example.com"],
          rate_limits: %{rpm: 30}
        },
        output: %{
          token: "ket_vk_4Fq2aXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXX",
          virtual_key: VirtualKey.example()
        },
        note: "a browser key with a per-key request limit"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    t = opts[:target]
    by = if is_binary(actor.id) and String.starts_with?(actor.id, "mem_"), do: actor.id

    with {:ok, token, key, vk} <-
           Budgets.create_virtual_key(t.env, t.org_id, attrs(input), by) do
      view = VirtualKey.view(key, vk)
      {:ok, %{token: token, virtual_key: view}, VirtualKey.changes(%{}, view)}
    end
  end

  @doc false
  def attrs(input) do
    p = Map.drop(Ket.Op.params(input), [:env_id])

    case p do
      %{rate_limits: rl} when is_struct(rl) -> %{p | rate_limits: Ket.Op.params(rl)}
      _ -> p
    end
  end
end

defmodule Ket.Ops.AI.VirtualKeys.Update do
  @moduledoc "Op `ai_virtual_keys.update` (04 §10.4)."
  alias Ket.AI.Budgets
  alias Ket.Ops.AI.VirtualKey
  alias Ket.Ops.AI.VirtualKeys.Create

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AiVirtualKeysUpdateInput",
      type: :object,
      properties:
        VirtualKey.fields()
        |> Map.put(:env_id, VirtualKey.env_id())
        |> Map.put(:id, VirtualKey.id()),
      required: [:env_id, :id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "ai_virtual_keys.update",
    summary: "Change an AI virtual key",
    description: """
    Changes a virtual key's name and AI settings; omitted fields are kept, lists and rate_limits are replaced
    whole. Proxy nodes apply the change within seconds; the token stays the same.
    """,
    permission: "keys:write",
    scope: :environment,
    input: Input,
    output: VirtualKey,
    http: {:patch, "/api/v1/environments/:env_id/ai/virtual-keys/:id"},
    risk: :write,
    toolset: :ai,
    idempotent: true,
    examples: [
      %{
        input: Map.put(VirtualKey.ids(), :allow_raw_models, true),
        output: VirtualKey.example(%{allow_raw_models: true}),
        note: "also allow direct provider/model names"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, {key, new, old}} <-
           Budgets.update_virtual_key(
             opts[:target].env_id,
             input.id,
             input
             |> Create.attrs()
             |> Map.drop([:id])
             |> Map.merge(Ket.Op.nulls(opts, [:budget_id, :bound_user_id]))
           ) do
      {:ok, VirtualKey.view(key, new),
       VirtualKey.changes(VirtualKey.view(key, old), VirtualKey.view(key, new))}
    end
  end
end

defmodule Ket.Ops.AI.VirtualKeys.Revoke do
  @moduledoc "Op `ai_virtual_keys.revoke` (04 §10.4)."
  alias Ket.AI.Budgets
  alias Ket.Ops.AI.VirtualKey

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AiVirtualKeysRevokeInput",
      type: :object,
      properties: %{env_id: VirtualKey.env_id(), id: VirtualKey.id()},
      required: [:env_id, :id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "ai_virtual_keys.revoke",
    summary: "Revoke an AI virtual key",
    description: """
    Revokes a virtual key on every node: its requests get 401 at once. Its settings stay readable (revoked:
    true). Cannot be undone; create a new key instead.
    """,
    permission: "keys:write",
    scope: :environment,
    input: Input,
    output: VirtualKey,
    http: {:post, "/api/v1/environments/:env_id/ai/virtual-keys/:id/revoke"},
    risk: :destructive,
    toolset: :ai,
    confirm: :destructive,
    undo: :irreversible,
    examples: [
      %{
        input: VirtualKey.ids(),
        output: VirtualKey.example(%{revoked: true}),
        note: "retire a key"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, {k, v}} <- Budgets.revoke_virtual_key(opts[:target].env_id, input.id),
         do: {:ok, VirtualKey.view(k, v), %{revoked: [false, true]}}
  end
end
