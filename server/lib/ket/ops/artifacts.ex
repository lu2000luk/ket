defmodule Ket.Ops.Artifacts.Schemas do
  @moduledoc false
  alias OpenApiSpex.Schema

  @prj "prj_01h455vb4pex5vsknk084sn02q"
  @aup "aup_01h455vb4pex5vsknk084sn02q"
  @art "art_01h455vb4pex5vsknk084sn02q"
  @ts "2026-11-20T10:00:00.000000Z"

  def ids, do: %{project_id: @prj, upload_id: @aup, artifact_id: @art}

  def project, do: %Schema{type: :string, description: "Project id (`prj_...`)"}

  def upload,
    do: %Schema{
      type: :object,
      properties: %{
        id: %Schema{type: :string},
        project_id: %Schema{type: :string},
        type: %Schema{type: :string},
        name: %Schema{type: :string, nullable: true},
        release: %Schema{type: :string, nullable: true},
        dist: %Schema{type: :string, nullable: true},
        status: %Schema{type: :string, enum: ~w(pending queued processing done failed)},
        error: %Schema{type: :string, nullable: true},
        size_bytes: %Schema{type: :integer, nullable: true},
        max_bytes: %Schema{type: :integer},
        artifact_count: %Schema{type: :integer},
        created_by: %Schema{type: :string, nullable: true},
        inserted_at: %Schema{type: :string, format: :"date-time"},
        updated_at: %Schema{type: :string, format: :"date-time"}
      }
    }

  def artifact,
    do: %Schema{
      type: :object,
      properties: %{
        id: %Schema{type: :string},
        project_id: %Schema{type: :string},
        upload_id: %Schema{type: :string},
        kind: %Schema{type: :string},
        debug_id: %Schema{type: :string, nullable: true},
        code_id: %Schema{type: :string, nullable: true},
        arch: %Schema{type: :string, nullable: true},
        release: %Schema{type: :string, nullable: true},
        dist: %Schema{type: :string, nullable: true},
        path: %Schema{
          type: :string,
          nullable: true,
          description: "lookup path, e.g. ~/assets/app.js"
        },
        code_file: %Schema{type: :string, nullable: true},
        size_bytes: %Schema{type: :integer},
        features: %Schema{type: :array, items: %Schema{type: :string}},
        cache_format: %Schema{type: :integer, nullable: true},
        last_used_at: %Schema{type: :string, format: :"date-time", nullable: true},
        inserted_at: %Schema{type: :string, format: :"date-time"}
      }
    }

  def upload_view(u),
    do:
      Map.take(u, [
        :id,
        :project_id,
        :type,
        :name,
        :release,
        :dist,
        :status,
        :error,
        :size_bytes,
        :max_bytes,
        :artifact_count,
        :created_by,
        :inserted_at,
        :updated_at
      ])

  def artifact_view(a),
    do:
      Map.take(a, [
        :id,
        :project_id,
        :upload_id,
        :kind,
        :debug_id,
        :code_id,
        :arch,
        :release,
        :dist,
        :path,
        :code_file,
        :size_bytes,
        :features,
        :cache_format,
        :last_used_at,
        :inserted_at
      ])

  def upload_example(extra \\ %{}),
    do:
      Map.merge(
        %{
          id: @aup,
          project_id: @prj,
          type: "bundle",
          name: "web-1.4.2.zip",
          release: "web@1.4.2",
          dist: nil,
          status: "pending",
          error: nil,
          size_bytes: nil,
          max_bytes: 524_288_000,
          artifact_count: 0,
          created_by: "mem_01h455vb4pex5vsknk084sn02q",
          inserted_at: @ts,
          updated_at: @ts
        },
        extra
      )

  def artifact_example,
    do: %{
      id: @art,
      project_id: @prj,
      upload_id: @aup,
      kind: "sourcemap",
      debug_id: "c941d872-b1a3-4e5f-9a1b-2c3d4e5f6a7b",
      code_id: nil,
      arch: nil,
      release: "web@1.4.2",
      dist: nil,
      path: "~/assets/index-4f9a.js",
      code_file: "~/assets/index-4f9a.js",
      size_bytes: 182_044,
      features: ["sourcemap", "sources"],
      cache_format: 1,
      last_used_at: nil,
      inserted_at: @ts
    }
end

defmodule Ket.Ops.Artifacts.CreateUpload do
  @moduledoc "Op `artifacts.create_upload` (06 §2.5.4, §2.13)."
  alias Ket.Crashes.Artifacts
  alias Ket.Ops.Artifacts.Schemas, as: S
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Crashes.Artifacts

    OpenApiSpex.schema(%{
      title: "ArtifactsCreateUploadInput",
      type: :object,
      properties: %{
        project_id: S.project(),
        type: %Schema{type: :string, enum: Artifacts.types()},
        name: %Schema{
          type: :string,
          maxLength: 1024,
          description: "file name; for a lone source map, the URL or ~/path of its minified file"
        },
        release: %Schema{type: :string, maxLength: 200},
        dist: %Schema{type: :string, maxLength: 64},
        size_bytes: %Schema{
          type: :integer,
          minimum: 1,
          description: "the exact upload size, if known"
        }
      },
      required: [:project_id, :type],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Artifacts.Schemas, as: S

    OpenApiSpex.schema(%{
      title: "ArtifactsCreateUploadOutput",
      type: :object,
      properties: %{
        upload: S.upload(),
        upload_url: %Schema{type: :string, description: "PUT the bytes here (no other auth)"},
        upload_method: %Schema{type: :string, enum: ["PUT"]},
        expires_at: %Schema{type: :string, format: :"date-time"}
      }
    })
  end

  use Ket.Op,
    name: "artifacts.create_upload",
    summary: "Start a debug artifact upload",
    description: """
    Starts a debug artifact upload for crash symbolication (project-level, used by every environment). type:
    bundle (a zip with manifest.json listing minified_source and source_map files, as `ket sourcemaps upload`
    writes), sourcemap (one map; name = the URL or ~/path of its minified file), proguard (an R8/ProGuard
    mapping.txt), or a native debug file: dsym, macho, elf, pe, pdb, breakpad, wasm. Returns upload_url: PUT the
    raw bytes there within an hour (at most 500 MiB for bundle/sourcemap, 2 GiB otherwise, or exactly size_bytes),
    then call artifacts.finalize. release and dist scope JS lookups by path; debug ids work without them.
    """,
    permission: "artifacts:write",
    scope: :project,
    input: Input,
    output: Output,
    http: {:post, "/api/v1/projects/:project_id/artifacts/uploads"},
    risk: :write,
    toolset: :crashes,
    secret_output: true,
    examples: [
      %{
        input: %{
          project_id: S.ids().project_id,
          type: "bundle",
          release: "web@1.4.2",
          name: "web-1.4.2.zip"
        },
        output: %{
          upload: S.upload_example(),
          upload_url: "https://ket.example.com/api/v1/uploads/eyJrIjoi.c2ln",
          upload_method: "PUT",
          expires_at: "2026-11-20T11:00:00.000000Z"
        },
        note: "a source map bundle for a release"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    attrs = Map.take(Ket.Op.params(input), [:type, :name, :release, :dist, :size_bytes])

    with {:ok, %{upload: u, url: url, expires_at: exp}} <-
           Artifacts.create_upload(opts[:target], attrs, actor.id) do
      {:ok, %{upload: S.upload_view(u), upload_url: url, upload_method: "PUT", expires_at: exp},
       %{upload: [nil, u.id], type: [nil, u.type]}}
    end
  end
end

defmodule Ket.Ops.Artifacts.Finalize do
  @moduledoc "Op `artifacts.finalize` (06 §2.5.4, §2.13)."
  alias Ket.Crashes.Artifacts
  alias Ket.Ops.Artifacts.Schemas, as: S

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Artifacts.Schemas, as: S
    alias OpenApiSpex.Schema

    OpenApiSpex.schema(%{
      title: "ArtifactsFinalizeInput",
      type: :object,
      properties: %{
        project_id: S.project(),
        upload_id: %Schema{type: :string, description: "`aup_...`"}
      },
      required: [:project_id, :upload_id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Artifacts.Schemas, as: S
    OpenApiSpex.schema(S.upload() |> Map.from_struct() |> Map.put(:title, "ArtifactsUpload"))
  end

  use Ket.Op,
    name: "artifacts.finalize",
    summary: "Queue an uploaded debug artifact for processing",
    description: """
    Finishes an upload from artifacts.create_upload once its bytes were PUT: the upload becomes queued and a jobs
    node builds the symbolication caches (status processing, then done with artifact_count, or failed with
    error). Crashes received afterwards use them; poll artifacts.get_upload for the result. Conflict when nothing
    was uploaded yet; an upload already finalized is returned as it is.
    """,
    permission: "artifacts:write",
    scope: :project,
    input: Input,
    output: Output,
    http: {:post, "/api/v1/projects/:project_id/artifacts/uploads/:upload_id/finalize"},
    risk: :write,
    toolset: :crashes,
    idempotent: true,
    examples: [
      %{
        input: %{project_id: S.ids().project_id, upload_id: S.ids().upload_id},
        output: S.upload_example(%{status: "queued", size_bytes: 182_044}),
        note: "after the PUT"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, u} <- Artifacts.finalize(opts[:target].project_id, input.upload_id),
         do: {:ok, S.upload_view(u), %{status: [nil, u.status]}}
  end
end

defmodule Ket.Ops.Artifacts.GetUpload do
  @moduledoc "Op `artifacts.get_upload` (06 §2.5.4)."
  alias Ket.Crashes.Artifacts
  alias Ket.Ops.Artifacts.Finalize
  alias Ket.Ops.Artifacts.Schemas, as: S

  use Ket.Op,
    name: "artifacts.get_upload",
    summary: "Get a debug artifact upload",
    description:
      "Reads a debug artifact upload: status pending, queued, processing, done (artifact_count caches built) or failed (error says why).",
    permission: "artifacts:read",
    scope: :project,
    input: Finalize.Input,
    output: Finalize.Output,
    http: {:get, "/api/v1/projects/:project_id/artifacts/uploads/:upload_id"},
    risk: :read,
    toolset: :crashes,
    examples: [
      %{
        input: %{project_id: S.ids().project_id, upload_id: S.ids().upload_id},
        output: S.upload_example(%{status: "done", size_bytes: 182_044, artifact_count: 3}),
        note: "processed"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, u} <- Artifacts.get_upload(opts[:target].project_id, input.upload_id),
         do: {:ok, S.upload_view(u)}
  end
end

defmodule Ket.Ops.Artifacts.List do
  @moduledoc "Op `artifacts.list` (06 §2.5.4, §2.13)."
  alias Ket.Crashes.Artifacts
  alias Ket.Ops.Artifacts.Schemas, as: S
  alias Ket.Ops.Page
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Artifacts.Schemas, as: S

    OpenApiSpex.schema(%{
      title: "ArtifactsListInput",
      type: :object,
      properties:
        Map.merge(
          %{
            project_id: S.project(),
            kind: %Schema{type: :string, maxLength: 32},
            release: %Schema{type: :string, maxLength: 200},
            debug_id: %Schema{type: :string, maxLength: 64},
            upload_id: %Schema{type: :string, maxLength: 64}
          },
          Page.input()
        ),
      required: [:project_id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Artifacts.Schemas, as: S

    OpenApiSpex.schema(%{
      title: "ArtifactsListOutput",
      type: :object,
      properties: %{artifacts: %Schema{type: :array, items: S.artifact()}, next: Page.next()}
    })
  end

  use Ket.Op,
    name: "artifacts.list",
    summary: "List debug artifacts",
    description: """
    Lists the project's processed debug artifacts (symbolication caches), newest first: kind (sourcemap, dsym,
    macho, elf, pe, pdb, breakpad, wasm, proguard), debug_id, code_id, arch, release, dist, lookup path,
    features (symtab, debug, unwind, sources, line_info, ...), size and last use. Filters: kind, release,
    debug_id, upload_id. Paged by `limit` and `after`.
    """,
    permission: "artifacts:read",
    scope: :project,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/projects/:project_id/artifacts"},
    risk: :read,
    toolset: :crashes,
    examples: [
      %{
        input: %{project_id: S.ids().project_id, release: "web@1.4.2"},
        output: %{artifacts: [S.artifact_example()], next: nil},
        note: "a release's source maps"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    filters = Map.take(Ket.Op.params(input), [:kind, :release, :debug_id, :upload_id])

    with {:ok, {rows, next}} <-
           Artifacts.list(opts[:target].project_id, filters, Page.opts(input)),
         do: {:ok, %{artifacts: Enum.map(rows, &S.artifact_view/1), next: next}}
  end
end

defmodule Ket.Ops.Artifacts.ListUploads do
  @moduledoc "Op `artifacts.list_uploads` (added #103, 06 §2.5.4): the project's uploads and their status."
  alias Ket.Crashes.Artifacts
  alias Ket.Ops.Artifacts.Schemas, as: S
  alias Ket.Ops.Page
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Crashes.Artifacts
    alias Ket.Ops.Artifacts.Schemas, as: S

    OpenApiSpex.schema(%{
      title: "ArtifactsListUploadsInput",
      type: :object,
      properties:
        Map.merge(
          %{
            project_id: S.project(),
            status: %Schema{type: :string, enum: ~w(pending queued processing done failed)},
            type: %Schema{type: :string, enum: Artifacts.types()},
            release: %Schema{type: :string, maxLength: 200}
          },
          Page.input()
        ),
      required: [:project_id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Artifacts.Schemas, as: S

    OpenApiSpex.schema(%{
      title: "ArtifactsListUploadsOutput",
      type: :object,
      properties: %{uploads: %Schema{type: :array, items: S.upload()}, next: Page.next()}
    })
  end

  use Ket.Op,
    name: "artifacts.list_uploads",
    summary: "List debug artifact uploads",
    description: """
    Lists the project's debug artifact uploads, newest first, with their processing status: pending (bytes not
    finalized), queued, processing, done (artifact_count caches built) or failed (error says why), plus type,
    name, release, dist and size. Filters: status, type, release. Paged by `limit` and `after`. The artifacts an
    upload produced: artifacts.list with upload_id.
    """,
    permission: "artifacts:read",
    scope: :project,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/projects/:project_id/artifacts/uploads"},
    risk: :read,
    toolset: :crashes,
    examples: [
      %{
        input: %{project_id: S.ids().project_id, status: "failed"},
        output: %{
          uploads: [
            S.upload_example(%{status: "failed", error: "the bundle has no manifest.json"})
          ],
          next: nil
        },
        note: "failed uploads"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    filters = Map.take(Ket.Op.params(input), [:status, :type, :release])

    with {:ok, {rows, next}} <-
           Artifacts.list_uploads(opts[:target].project_id, filters, Page.opts(input)),
         do: {:ok, %{uploads: Enum.map(rows, &S.upload_view/1), next: next}}
  end
end

defmodule Ket.Ops.Artifacts.Get do
  @moduledoc "Op `artifacts.get` (06 §2.5.4)."
  alias Ket.Crashes.Artifacts
  alias Ket.Ops.Artifacts.Schemas, as: S

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Artifacts.Schemas, as: S
    alias OpenApiSpex.Schema

    OpenApiSpex.schema(%{
      title: "ArtifactsGetInput",
      type: :object,
      properties: %{
        project_id: S.project(),
        artifact_id: %Schema{type: :string, description: "`art_...`"}
      },
      required: [:project_id, :artifact_id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Artifacts.Schemas, as: S
    OpenApiSpex.schema(S.artifact() |> Map.from_struct() |> Map.put(:title, "DebugArtifact"))
  end

  use Ket.Op,
    name: "artifacts.get",
    summary: "Get a debug artifact",
    description: "Reads one processed debug artifact of the project.",
    permission: "artifacts:read",
    scope: :project,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/projects/:project_id/artifacts/:artifact_id"},
    risk: :read,
    toolset: :crashes,
    examples: [
      %{
        input: %{project_id: S.ids().project_id, artifact_id: S.ids().artifact_id},
        output: S.artifact_example(),
        note: "a source map"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, a} <- Artifacts.get(opts[:target].project_id, input.artifact_id),
         do: {:ok, S.artifact_view(a)}
  end
end

defmodule Ket.Ops.Artifacts.Delete do
  @moduledoc "Op `artifacts.delete` (06 §2.13)."
  alias Ket.Crashes.Artifacts
  alias Ket.Ops.Artifacts.Get
  alias Ket.Ops.Artifacts.Schemas, as: S

  use Ket.Op,
    name: "artifacts.delete",
    summary: "Delete a debug artifact",
    description:
      "Deletes a debug artifact and its cache; crashes received afterwards are no longer symbolicated with it (already stored crashes keep their frames).",
    permission: "artifacts:write",
    scope: :project,
    input: Get.Input,
    output: Get.Output,
    http: {:delete, "/api/v1/projects/:project_id/artifacts/:artifact_id"},
    risk: :destructive,
    toolset: :crashes,
    confirm: :destructive,
    undo: :irreversible,
    examples: [
      %{
        input: %{project_id: S.ids().project_id, artifact_id: S.ids().artifact_id},
        output: S.artifact_example(),
        note: "remove"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, a} <- Artifacts.delete(opts[:target].project_id, input.artifact_id),
         do: {:ok, S.artifact_view(a), %{artifact: [a.id, nil]}}
  end
end
