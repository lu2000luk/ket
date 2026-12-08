defmodule Ket.Ops.UiKit.PreviewView do
  @moduledoc false
  # the preview link schema, render and example of the ui_kit.preview_* Ops (19 §13.6, roadmap #375)
  alias Ket.Ops.UiKit.View
  alias OpenApiSpex.Schema

  @uip "uip_01h455vb4pex5vsknk084sn02q"

  defmodule Link do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "UiPreviewLink",
      type: :object,
      properties: %{
        id: %Schema{type: :string, description: "`uip_` id, also the token"},
        env_id: %Schema{type: :string},
        item_id: %Schema{type: :string, nullable: true},
        item_path: %Schema{type: :string, nullable: true},
        version_id: %Schema{type: :string},
        variant: %Schema{type: :string, nullable: true},
        created_by: %Schema{type: :string},
        expires_at: %Schema{type: :string, format: :"date-time"},
        param: %Schema{
          type: :string,
          description: "the query parameter to add to a page that runs the SDK"
        },
        bookmarklet: %Schema{
          type: :string,
          description: "a javascript: URL that reloads the current page with the parameter"
        }
      }
    })
  end

  def render(p, item) do
    %{
      id: p.id,
      env_id: p.env_id,
      item_id: item && item.id,
      item_path: item && item.path,
      version_id: p.version_id,
      variant: p.variant,
      created_by: p.created_by,
      expires_at: p.expires_at,
      param: "ket_ui_preview=" <> p.id,
      bookmarklet: bookmarklet(p.id)
    }
  end

  # the id is a fixed-shape token (`uip_` + Crockford base32): nothing to escape
  defp bookmarklet(id),
    do:
      "javascript:(function(){var u=new URL(location.href);u.searchParams.set('ket_ui_preview','#{id}');" <>
        "location.href=u.href})()"

  def example do
    %{
      id: @uip,
      env_id: View.ids().env,
      item_id: View.ids().uik,
      item_path: "ui/survey/calm-nps",
      version_id: View.ids().uiv,
      variant: nil,
      created_by: View.ids().mem,
      expires_at: "2026-12-02T10:00:00.000000Z",
      param: "ket_ui_preview=" <> @uip,
      bookmarklet: bookmarklet(@uip)
    }
  end

  def uip, do: @uip
end

defmodule Ket.Ops.UiKit.PreviewLink do
  @moduledoc "Op `ui_kit.preview_link` (19 §13.6): a link that shows one UI version on the customer's own site."
  alias Ket.Ops.UiKit.{PreviewView, View}
  alias Ket.UiKit.Delivery
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "UiKitPreviewLinkInput",
      type: :object,
      properties: %{
        env_id: %Schema{type: :string, description: "Environment id (`env_...`)"},
        item: View.item_ref(),
        version: %Schema{
          type: :string,
          description: "`uiv_` version (default: the env's deployed one, else the newest)"
        },
        variant: %Schema{type: :string, maxLength: 64, description: "an item variant key"},
        ttl_minutes: %Schema{
          type: :integer,
          minimum: 1,
          maximum: 1440,
          description: "default 1440"
        }
      },
      required: [:env_id, :item],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "ui_kit.preview_link",
    summary: "Create a UI preview link",
    description: """
    Creates a preview link (uip_ token, at most 24 h) that makes the SDK show one version of a UI Kit item on the
    customer's own pages: open a page that runs the SDK with the returned param (?ket_ui_preview=<token>) or run the
    bookmarklet on it. The version (default: the env's deployed one, else the newest pushed one, so a branch can be
    previewed before it deploys) and variant replace the slot of the item's kind, ignoring eligibility and caps and
    sending no events. Revoke with ui_kit.revoke_preview_link; audited.
    """,
    permission: "ui:write",
    scope: :environment,
    input: Input,
    output: PreviewView.Link,
    http: {:post, "/api/v1/environments/:env_id/ui-kit/preview-links"},
    risk: :write,
    toolset: :ui_kit,
    examples: [
      %{
        input: %{env_id: View.ids().env, item: "ui/survey/calm-nps"},
        output: PreviewView.example(),
        note: "preview the deployed survey template"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    attrs = Map.take(input, [:version, :variant, :ttl_minutes])

    with {:ok, p, item} <-
           Delivery.create_preview_link(opts[:target].env, actor.id, input.item, attrs) do
      {:ok, PreviewView.render(p, item),
       %{id: [nil, p.id], version_id: [nil, p.version_id], variant: [nil, p.variant]}}
    end
  end
end

defmodule Ket.Ops.UiKit.RevokePreviewLink do
  @moduledoc "Op `ui_kit.revoke_preview_link` (19 §13.6)."
  alias Ket.Ops.UiKit.{PreviewView, View}
  alias Ket.UiKit
  alias Ket.UiKit.Delivery
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "UiKitRevokePreviewLinkInput",
      type: :object,
      properties: %{
        env_id: %Schema{type: :string, description: "Environment id (`env_...`)"},
        id: %Schema{type: :string, description: "`uip_` id"}
      },
      required: [:env_id, :id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "ui_kit.revoke_preview_link",
    summary: "Revoke a UI preview link",
    description: """
    Revokes a preview link before it expires: pages opened with its token show the env's own UI again. Returns the
    removed link; audited.
    """,
    permission: "ui:write",
    scope: :environment,
    input: Input,
    output: PreviewView.Link,
    http: {:delete, "/api/v1/environments/:env_id/ui-kit/preview-links/:id"},
    risk: :write,
    toolset: :ui_kit,
    examples: [
      %{
        input: %{env_id: View.ids().env, id: PreviewView.uip()},
        output: PreviewView.example(),
        note: "end a preview"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, p} <- Delivery.revoke_preview_link(opts[:target].env_id, input.id) do
      item =
        case [p.version_id] |> Delivery.version_items() |> Map.values() |> UiKit.items() do
          [i] -> i
          _ -> nil
        end

      {:ok, PreviewView.render(p, item), %{id: [p.id, nil]}}
    end
  end
end

defmodule Ket.Ops.UiKit.PreviewLinks do
  @moduledoc "Op `ui_kit.preview_links` (19 §13.6): an env's live preview links."
  alias Ket.Ops.Page
  alias Ket.Ops.UiKit.{PreviewView, View}
  alias Ket.UiKit
  alias Ket.UiKit.Delivery
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "UiKitPreviewLinksInput",
      type: :object,
      properties:
        Map.put(Page.input(), :env_id, %Schema{
          type: :string,
          description: "Environment id (`env_...`)"
        }),
      required: [:env_id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "UiKitPreviewLinksOutput",
      type: :object,
      properties: %{links: %Schema{type: :array, items: PreviewView.Link}, next: Page.next()}
    })
  end

  use Ket.Op,
    name: "ui_kit.preview_links",
    summary: "List UI preview links",
    description: """
    The env's preview links that have not expired, newest first: the version and variant each shows and its param
    and bookmarklet.
    """,
    permission: "ui:read",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/environments/:env_id/ui-kit/preview-links"},
    risk: :read,
    toolset: :ui_kit,
    examples: [
      %{
        input: %{env_id: View.ids().env},
        output: %{links: [PreviewView.example()], next: nil},
        note: "one live link"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, {links, next}} <- Delivery.preview_links(opts[:target].env_id, Page.opts(input)) do
      versions =
        links |> Enum.map(& &1.version_id) |> Enum.uniq() |> Delivery.version_items()

      items = versions |> Map.values() |> UiKit.items() |> Map.new(&{&1.id, &1})

      {:ok,
       %{
         links: Enum.map(links, &PreviewView.render(&1, items[versions[&1.version_id]])),
         next: next
       }}
    end
  end
end
