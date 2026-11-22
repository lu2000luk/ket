defmodule Ket.Ops.Flags.ListCodeRefs do
  @moduledoc "Op `flags.list_code_refs` (05 §7.2): where a flag key appears, as `ket flags scan` uploaded it."

  alias Ket.Flags.Lifecycle
  alias Ket.Ops.Flags.Definition
  alias Ket.Ops.Page
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "FlagsListCodeRefsInput",
      type: :object,
      properties:
        Map.merge(Page.input(), %{
          project_id: %Schema{type: :string, description: "Project id (`prj_...`)"},
          key: Definition.key_property()
        }),
      required: [:project_id, :key],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "FlagsListCodeRefsOutput",
      type: :object,
      properties: %{
        refs: %Schema{
          type: :array,
          items: %Schema{
            type: :object,
            properties: %{
              repo: %Schema{type: :string},
              branch: %Schema{type: :string},
              path: %Schema{type: :string},
              line: %Schema{type: :integer},
              commit_sha: %Schema{type: :string},
              uploaded_at: %Schema{type: :string, format: :"date-time"}
            }
          }
        },
        next: Page.next()
      }
    })
  end

  use Ket.Op,
    name: "flags.list_code_refs",
    summary: "List where a flag key appears in code",
    description: """
    Lists the code references of one flag key in the project (repo, branch, path, line and the commit_sha of the
    upload), as flags.upload_code_refs stored them from `ket flags scan` in CI, sorted by repo, branch, path and
    line, `limit` per page (default 50; pass `next` as `after`). The key does not need to be a live flag, so
    references to an archived or deleted flag still show up.
    """,
    permission: "flags:read",
    scope: :project,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/projects/:project_id/flags/:key/code_refs"},
    risk: :read,
    toolset: :flags,
    examples: [
      %{
        input: %{project_id: "prj_01h455vb4pex5vsknk084sn02q", key: "new-checkout"},
        output: %{
          refs: [
            %{
              repo: "github.com/acme/app",
              branch: "main",
              path: "src/checkout.ts",
              line: 42,
              commit_sha: "4f2a9c1",
              uploaded_at: "2026-03-01T10:00:00.000Z"
            }
          ],
          next: nil
        },
        note: "one reference"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, {refs, next}} <-
           Lifecycle.code_refs_page(opts[:target].project_id, input.key, input.limit, input.after) do
      {:ok, %{refs: Enum.map(refs, &render/1), next: next}}
    end
  end

  defp render(r),
    do: %{
      repo: r.repo,
      branch: r.branch,
      path: r.path,
      line: r.line,
      commit_sha: r.commit_sha,
      uploaded_at: r.inserted_at
    }
end
