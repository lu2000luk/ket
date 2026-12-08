defmodule Ket.Ops.UiKit.Props do
  @moduledoc "Op `ui_kit.props` (19 §8, roadmap #377): the props a custom UI would get for a user, script hook included."
  alias Ket.Ops.UiKit.View
  alias Ket.UiKit.Props
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "UiKitPropsInput",
      type: :object,
      properties: %{
        env_id: %Schema{type: :string, description: "Environment id (`env_...`)"},
        slot: %Schema{
          type: :string,
          minLength: 1,
          maxLength: 200,
          description:
            "the bound slot: consent_banner, feedback_widget, in_app:<message key>, survey:<srv_id>, …"
        },
        context: %Schema{
          type: :object,
          description:
            "Evaluation context of the user (user.appId, user.anonymousId, user.props, locale, …)"
        },
        locale: %Schema{type: :string, maxLength: 35, description: "the user's locale"},
        preview: %Schema{
          type: :string,
          description: "a live `uip_` preview link: its version replaces the slot of its kind"
        }
      },
      required: [:env_id, :slot],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "UiKitPropsOutput",
      type: :object,
      properties: %{
        slot: %Schema{type: :string},
        item_id: %Schema{type: :string, description: "the `uik_` item the user sees in the slot"},
        version_id: %Schema{type: :string, description: "`uiv_` version"},
        variant: %Schema{type: :string, nullable: true, description: "the user's item variant"},
        props: %Schema{
          type: :object,
          description: "the props the UI gets (data merged with the script result)"
        },
        source: %Schema{
          type: :string,
          enum: ["script", "static"],
          description: "script: the ui.props hook answered; static: the static props stand"
        },
        reason: %Schema{
          type: :string,
          nullable: true,
          enum: ["no_handler", "undefined", "failed", "invalid_props", "too_large", nil],
          description: "why the static props stand"
        },
        error: %Schema{type: :string, nullable: true, description: "the props_schema failure"}
      },
      required: [:slot, :props, :source]
    })
  end

  use Ket.Op,
    name: "ui_kit.props",
    summary: "Resolve a custom UI's props",
    description: """
    The props the custom UI bound to a slot would get for one user, as the SDK gets them from POST /f/v1/ui/props
    when the UI is about to show: the binding, the user's variant and a live preview link resolve the item as for
    include: ["ui"]; an item with props: script runs its ui.props:<item path> script hook (fail-open, 200 ms
    default, 1 s max) and the result is merged over the static props and checked against the item's props_schema.
    source says whether the script answered; reason says why the static props stand (no_handler, undefined,
    failed, invalid_props, too_large). Runs the hook for real (its effects and logs); records no exposure.
    """,
    permission: "ui:read",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:post, "/api/v1/environments/:env_id/ui-kit/props"},
    risk: :read,
    toolset: :ui_kit,
    examples: [
      %{
        input: %{
          env_id: View.ids().env,
          slot: "in_app:spring-sale",
          context: %{"user" => %{"appId" => "u_42"}}
        },
        output: %{
          slot: "in_app:spring-sale",
          item_id: View.ids().uik,
          version_id: View.ids().uiv,
          variant: nil,
          props: %{"headline" => "You have 3 unused seats"},
          source: "script",
          reason: nil,
          error: nil
        },
        note: "a script-driven in-app layout for one user"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    env_id = opts[:target].env_id
    ctx = input |> Map.get(:context) |> json()

    with {:ok, out} <-
           Props.for_slot(env_id, input.slot, ctx,
             trusted: true,
             locale: Map.get(input, :locale) || ctx["locale"],
             preview: Map.get(input, :preview)
           ) do
      {:ok,
       %{
         slot: input.slot,
         item_id: out["item_id"],
         version_id: out["version_id"],
         variant: out["variant"],
         props: out["props"],
         source: out["source"],
         reason: out["reason"],
         error: out["error"]
       }}
    end
  end

  # the cast keeps the caller's key types; the evaluation context reads string keys
  defp json(nil), do: %{}
  defp json(ctx), do: ctx |> Jason.encode!() |> Jason.decode!()
end
