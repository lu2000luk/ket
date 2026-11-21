defmodule Ket.Ops.Flags.UploadCodeRefs do
  @moduledoc "Op `flags.upload_code_refs` (05 §7.2, §16): what `ket flags scan` uploads from CI."

  alias Ket.Flags.Lifecycle
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "FlagsUploadCodeRefsInput",
      type: :object,
      properties: %{
        project_id: %Schema{type: :string, description: "Project id (`prj_...`)"},
        repo: %Schema{type: :string, maxLength: 500, description: "e.g. github.com/acme/app"},
        branch: %Schema{type: :string, maxLength: 500},
        commit_sha: %Schema{type: :string, maxLength: 500},
        refs: %Schema{
          type: :array,
          maxItems: 50_000,
          items: %Schema{
            type: :object,
            properties: %{
              flag_key: %Schema{type: :string},
              path: %Schema{type: :string},
              line: %Schema{type: :integer, minimum: 1}
            },
            required: [:flag_key, :path, :line],
            additionalProperties: false
          }
        }
      },
      required: [:project_id, :repo, :branch, :commit_sha, :refs],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "FlagsUploadCodeRefsOutput",
      type: :object,
      properties: %{stored: %Schema{type: :integer}}
    })
  end

  use Ket.Op,
    name: "flags.upload_code_refs",
    summary: "Upload where flag keys appear in a repository",
    description: """
    Replaces the code references of one repo + branch with refs (flag_key, path, line; at most 50,000), as
    `ket flags scan` uploads them from CI at commit_sha. flags.stale_report counts them per flag: a stale flag
    with no reference is safe to archive.
    """,
    permission: "flags:write",
    scope: :project,
    input: Input,
    output: Output,
    http: {:post, "/api/v1/projects/:project_id/flag_code_refs"},
    risk: :write,
    toolset: :flags,
    idempotent: true,
    examples: [
      %{
        input: %{
          project_id: "prj_01h455vb4pex5vsknk084sn02q",
          repo: "github.com/acme/app",
          branch: "main",
          commit_sha: "4f2a9c1",
          refs: [%{flag_key: "new-checkout", path: "src/checkout.ts", line: 42}]
        },
        output: %{stored: 1},
        note: "one reference"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, n} <-
           Lifecycle.put_code_refs(
             opts[:target].project_id,
             input.repo,
             input.branch,
             input.commit_sha,
             input.refs
           ) do
      {:ok, %{stored: n},
       %{repo: [nil, input.repo], branch: [nil, input.branch], stored: [nil, n]}}
    end
  end
end
