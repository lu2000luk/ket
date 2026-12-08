defmodule Ket.Ops.UiKit.PreviewFiles do
  @moduledoc """
  Op `ui_kit.preview_files` (19 §9.2, §14, #376): the descriptors of UI Kit items plus a short-lived member-only base
  URL that serves the project's compiled files (`KetWeb.UiPreview`), so the dashboard (the survey editor's preview)
  mounts a compiled template and kit without a publishable key.
  """
  alias Ket.Error
  alias Ket.Ops.UiKit.View
  alias Ket.UiKit
  alias Ket.UiKit.Delivery
  alias OpenApiSpex.Schema

  @ttl_s 3_600

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "UiKitPreviewFilesInput",
      type: :object,
      properties: %{
        project_id: %Schema{type: :string, description: "Project id (`prj_...`)"},
        items: %Schema{type: :array, minItems: 1, maxItems: 10, items: View.item_ref()},
        env_id: %Schema{
          type: :string,
          description: "the version this env runs (default: each item's newest version)"
        },
        locale: %Schema{type: :string, maxLength: 35, description: "strings locale, e.g. de-AT"}
      },
      required: [:project_id, :items],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "UiKitPreviewFilesOutput",
      type: :object,
      properties: %{
        base: %Schema{
          type: :string,
          description: "path prefix of the files (relative to the API origin), valid for one hour"
        },
        expires_at: %Schema{type: :string, format: :"date-time"},
        items: %Schema{
          type: :array,
          items: %Schema{
            type: :object,
            properties: %{
              ref: %Schema{type: :string},
              id: %Schema{type: :string},
              kind: %Schema{type: :string},
              descriptor: %Schema{
                type: :object,
                nullable: true,
                additionalProperties: true,
                description:
                  "the SDK descriptor (js, css, str, pre…); null without a compiled version"
              }
            }
          }
        }
      }
    })
  end

  use Ket.Op,
    name: "ui_kit.preview_files",
    summary: "Load UI Kit items for a preview",
    description: """
    Returns the SDK descriptors of up to 10 UI Kit items (the version env_id runs, else each item's newest) and a
    base path, valid for one hour, that serves the project's compiled UI files to the caller, so a dashboard
    preview imports base + descriptor.js and mounts it with its __ket_mount export (the survey editor's template
    and kit preview). A descriptor is null when the item has no compiled version.
    """,
    permission: "ui:read",
    scope: :project,
    input: Input,
    output: Output,
    http: {:post, "/api/v1/projects/:project_id/ui-kit/preview-files"},
    risk: :read,
    toolset: :ui_kit,
    examples: [
      %{
        input: %{project_id: View.ids().prj, items: ["ui/survey/calm-nps"]},
        output: %{
          base: "/api/v1/ui-preview/eyJrIjoidWkvcHJqXzAxIn0.c2ln/",
          expires_at: "2026-12-01T11:00:00Z",
          items: [
            %{
              ref: "ui/survey/calm-nps",
              id: View.ids().uik,
              kind: "survey",
              descriptor: %{
                "id" => View.ids().uik,
                "kind" => "survey",
                "v" => View.ids().uiv,
                "js" => String.duplicate("a", 64) <> ".js",
                "pre" => []
              }
            }
          ]
        },
        note: "the survey editor's template preview"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    pid = opts[:target].project_id

    with :ok <- env_in_project(input.env_id, pid),
         {:ok, items} <- items(pid, input.items),
         {:ok, url} <- Ket.Storage.presign_get("ui/#{pid}/preview", @ttl_s) do
      [_, token] = String.split(url, "/api/v1/objects/", parts: 2)

      {:ok,
       %{
         base: "/api/v1/ui-preview/#{token}/",
         expires_at: DateTime.utc_now() |> DateTime.add(@ttl_s) |> DateTime.truncate(:second),
         items:
           for {ref, i} <- items do
             %{
               ref: ref,
               id: i.id,
               kind: i.kind,
               descriptor: descriptor(i, input.env_id, input.locale)
             }
           end
       }}
    else
      {:error, %Error{}} = e -> e
      {:error, _} -> {:error, Error.new(:internal, "could not sign the preview path")}
    end
  end

  defp env_in_project(nil, _pid), do: :ok

  defp env_in_project(env_id, pid) do
    case Ket.Tenancy.get_environment(env_id) do
      %{project_id: ^pid} -> :ok
      _ -> {:error, Error.new(:not_found, "no such environment in this project")}
    end
  end

  defp items(pid, refs) do
    Enum.reduce_while(refs, {:ok, []}, fn ref, {:ok, acc} ->
      case UiKit.get(pid, ref) do
        {:ok, i} -> {:cont, {:ok, [{ref, i} | acc]}}
        e -> {:halt, e}
      end
    end)
    |> case do
      {:ok, l} -> {:ok, Enum.reverse(l)}
      e -> e
    end
  end

  defp descriptor(item, env_id, locale) do
    v =
      (env_id && UiKit.env_version(env_id, item.id)) || List.first(UiKit.versions(item.id, 1))

    v && Delivery.descriptor(item, v, nil, locale)
  end
end
