defmodule Ket.Ops.AI.AbortBehavior do
  @moduledoc false
  alias OpenApiSpex.Schema

  @doc ~S|`"cancel"`, `"drain"` or `{"when": "<KEX>"}` (04 §3.6).|
  def schema(extra \\ []) do
    struct!(
      %Schema{
        oneOf: [
          %Schema{type: :string, enum: ["cancel", "drain"]},
          %Schema{
            type: :object,
            properties: %{when: %Schema{type: :string, minLength: 1, maxLength: 4096}},
            required: [:when],
            additionalProperties: false
          }
        ],
        description:
          "cancel (default) | drain | {when: KEX}: a KEX boolean evaluated at abort time, true → drain (04 §3.6)"
      },
      extra
    )
  end
end

defmodule Ket.Ops.AI.DirectModel do
  @moduledoc false
  require OpenApiSpex
  alias Ket.AI.AbortPolicy
  alias Ket.Ops.AI.AbortBehavior
  alias OpenApiSpex.Schema

  OpenApiSpex.schema(%{
    title: "AiDirectModel",
    type: :object,
    description: "direct access to `<provider slug>/<upstream_model>` in one environment (OD-57)",
    properties: %{
      env_id: %Schema{type: :string},
      provider_id: %Schema{type: :string},
      upstream_model: %Schema{type: :string},
      enabled: %Schema{type: :boolean},
      on_client_abort: AbortBehavior.schema(nullable: true),
      updated_at: %Schema{type: :string, format: :"date-time", nullable: true}
    }
  })

  @doc false
  def view(d),
    do: %{
      env_id: d.env_id,
      provider_id: d.provider_id,
      upstream_model: d.upstream_model,
      enabled: true,
      on_client_abort: AbortPolicy.view(d.on_client_abort),
      updated_at: d.updated_at
    }

  @doc false
  def example(extra \\ %{}),
    do:
      Map.merge(
        %{
          env_id: "env_01h455vb4pex5vsknk084sn02q",
          provider_id: "prv_01h455vb4pex5vsknk084sn02q",
          upstream_model: "anthropic/claude-sonnet-5-5",
          enabled: true,
          on_client_abort: "cancel",
          updated_at: "2026-03-01T10:00:00.000Z"
        },
        extra
      )
end

defmodule Ket.Ops.AI.DirectModels.List do
  @moduledoc "Op `ai_direct_models.list` (OD-57, 04 §2.2)."
  alias Ket.AI.Providers
  alias Ket.Ops.AI.DirectModel
  alias Ket.Ops.Page
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AiDirectModelsListInput",
      type: :object,
      properties:
        Map.merge(
          %{
            env_id: %Schema{type: :string, description: "Environment id (`env_...`)"},
            provider_id: %Schema{
              type: :string,
              description: "only this provider's models (`prv_...`)"
            }
          },
          Page.input()
        ),
      required: [:env_id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AiDirectModelsListOutput",
      type: :object,
      properties: %{models: %Schema{type: :array, items: DirectModel}, next: Page.next()}
    })
  end

  use Ket.Op,
    name: "ai_direct_models.list",
    summary: "List AI models with direct access",
    description: """
    Lists the `<provider slug>/<upstream_model>` names that may be requested directly in this environment (the
    per-model direct access toggle, default off, OD-57), with their client-abort behaviour. Paged by provider then
    model, `limit` (default 50) and `after`; `provider_id` narrows to one provider.
    """,
    permission: "ai:read",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/environments/:env_id/ai/direct-models"},
    risk: :read,
    toolset: :ai,
    examples: [
      %{
        input: %{env_id: "env_01h455vb4pex5vsknk084sn02q"},
        output: %{models: [DirectModel.example()], next: nil},
        note: "every direct model of the environment"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, {rows, next}} <-
           Providers.list_direct(opts[:target].env_id, input.provider_id, Page.opts(input)),
         do: {:ok, %{models: Enum.map(rows, &DirectModel.view/1), next: next}}
  end
end

defmodule Ket.Ops.AI.DirectModels.Set do
  @moduledoc "Op `ai_direct_models.set` (OD-57, 04 §2.2, §3.6)."
  alias Ket.AI.AbortPolicy
  alias Ket.AI.Providers
  alias Ket.Ops.AI.AbortBehavior
  alias Ket.Ops.AI.DirectModel
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AiDirectModelsSetInput",
      type: :object,
      properties: %{
        env_id: %Schema{type: :string, description: "Environment id (`env_...`)"},
        provider_id: %Schema{
          type: :string,
          description: "a provider of the environment's effective set (`prv_...`)"
        },
        upstream_model: %Schema{
          type: :string,
          minLength: 1,
          maxLength: 256,
          description: "the provider's model id"
        },
        enabled: %Schema{type: :boolean, description: "true turns direct access on, false off"},
        on_client_abort: AbortBehavior.schema()
      },
      required: [:env_id, :provider_id, :upstream_model, :enabled],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "ai_direct_models.set",
    summary: "Turn direct access to an AI model on or off",
    description: """
    Turns direct access to `<provider slug>/<upstream_model>` on or off in this environment (default off, OD-57).
    While on, a request naming that model goes straight to the provider instead of through an alias. The provider
    must be usable in the environment (a project provider serving it, or an org provider the project has not
    disabled or overridden). on_client_abort sets what happens when the app's client disconnects mid-stream: cancel
    (default, upstream closed, usage estimated), drain (read to the end, exact usage), or {when: "<KEX>"} evaluated
    at abort time, true → drain. Variables: request.model/format/stream/est_input_tokens/messages_length/has_tools,
    request.properties.<k>, client, key.id/kind, provider.slug/api_type, upstream_model, stream.elapsed_ms,
    stream.output_tokens_est (04 §3.6). Left out, the stored value is kept.
    """,
    permission: "ai:admin",
    scope: :environment,
    input: Input,
    output: DirectModel,
    http: {:put, "/api/v1/environments/:env_id/ai/direct-models"},
    risk: :write,
    toolset: :ai,
    confirm: :production,
    undo: :none,
    examples: [
      %{
        input: %{
          env_id: "env_01h455vb4pex5vsknk084sn02q",
          provider_id: "prv_01h455vb4pex5vsknk084sn02q",
          upstream_model: "anthropic/claude-sonnet-5-5",
          enabled: true
        },
        output: DirectModel.example(),
        note: "allow one model directly"
      },
      %{
        input: %{
          env_id: "env_01h455vb4pex5vsknk084sn02q",
          provider_id: "prv_01h455vb4pex5vsknk084sn02q",
          upstream_model: "anthropic/claude-sonnet-5-5",
          enabled: true,
          on_client_abort: %{
            when: "stream.output_tokens_est > 2000 || request.properties.resumable == \"1\""
          }
        },
        output:
          DirectModel.example(%{
            on_client_abort: %{
              when: "stream.output_tokens_est > 2000 || request.properties.resumable == \"1\""
            }
          }),
        note: "drain long or resumable generations, cancel the rest"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, abort} <- abort(input.on_client_abort),
         {:ok, {row, prev}} <-
           Providers.set_direct(
             opts[:target].env_id,
             input.provider_id,
             input.upstream_model,
             input.enabled,
             abort
           ) do
      view =
        if row,
          do: DirectModel.view(row),
          else:
            Map.merge(Map.take(input, [:env_id, :provider_id, :upstream_model]), %{
              enabled: false,
              on_client_abort: nil,
              updated_at: nil
            })

      {:ok, view,
       %{
         model: [nil, "#{input.provider_id}/#{input.upstream_model}"],
         enabled: [prev != nil, input.enabled],
         on_client_abort: [
           prev && AbortPolicy.view(prev.on_client_abort),
           view.on_client_abort
         ]
       }}
    end
  end

  defp abort(nil), do: {:ok, nil}
  defp abort(v), do: AbortPolicy.parse(v)
end
