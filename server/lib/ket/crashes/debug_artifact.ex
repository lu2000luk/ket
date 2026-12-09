defmodule Ket.Crashes.DebugArtifact do
  @moduledoc """
  A processed debug artifact (`debug_artifacts`, `art_`, 06 §2.12.2): project-level, one row per symbolication
  cache the sidecar built. `kind` is the original's (`sourcemap`, `dsym`, `macho`, `elf`, `pe`, `pdb`, `breakpad`,
  `wasm`, `proguard`); `storage_key` is the uploaded original, `cache_key` the cache (`.smc` / `.symc` / `.pgc`).
  JS rows are found by `debug_id` or by `release` + `dist` + `path` (`~/assets/app.js`), native and JVM rows by
  `debug_id` (a lowercase UUID, `-<age>` appended for a non-zero Breakpad age; the ProGuard mapping UUID for JVM).
  """
  use Ket.ID.Schema, prefix: "art"

  @type t :: %__MODULE__{}

  schema "debug_artifacts" do
    field :project_id, Ket.ID.Type, prefix: "prj"
    field :upload_id, Ket.ID.Type, prefix: "aup"
    field :kind, :string
    field :debug_id, :string
    field :code_id, :string
    field :arch, :string
    field :release, :string
    field :dist, :string
    field :path, :string
    field :code_file, :string
    field :storage_key, :string
    field :cache_key, :string
    field :cache_format, :integer
    field :size_bytes, :integer
    field :features, Ket.Types.JSON, default: []
    field :last_used_at, :utc_datetime_usec
    field :inserted_at, :utc_datetime_usec
    field :deleted_at, :utc_datetime_usec
  end
end

defmodule Ket.Crashes.DebugArtifactUpload do
  @moduledoc """
  One debug artifact upload (`debug_artifact_uploads`, `aup_`, added #86): created by `artifacts.create_upload`
  (`pending`), its bytes `PUT` to the presigned link, `artifacts.finalize` queues it (`queued`), then
  `Ket.Crashes.Jobs.ProcessArtifact` builds the caches (`processing` → `done`, or `failed` with `error`).
  `type` is `bundle` (a JS artifact bundle zip with `manifest.json`), `sourcemap`, `proguard` or a native debug
  file type (`dsym`, `macho`, `elf`, `pe`, `pdb`, `breakpad`, `wasm`). `source` is `api` or `forge` (14 §6, with
  `sha256` of the bytes for dedupe and `created_by` `forge:<fsr_ id>`).
  """
  use Ket.ID.Schema, prefix: "aup"

  @type t :: %__MODULE__{}

  schema "debug_artifact_uploads" do
    field :project_id, Ket.ID.Type, prefix: "prj"
    field :type, :string
    field :name, :string
    field :release, :string
    field :dist, :string
    field :storage_key, :string
    field :max_bytes, :integer
    field :size_bytes, :integer
    field :status, :string, default: "pending"
    field :error, :string
    field :artifact_count, :integer, default: 0
    field :sha256, :string
    field :source, :string, default: "api"
    field :created_by, :string
    timestamps()
  end
end
