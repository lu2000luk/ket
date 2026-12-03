defmodule Ket.Ops.Backups.Download do
  @moduledoc "Op `backups.download` (13 §6.6, §10): a presigned download URL of a backup file."
  alias Ket.Backups.Transfer
  alias Ket.Ops.Backups.Schemas
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "BackupsDownloadInput",
      type: :object,
      properties: %{
        org_id: Schemas.org_id(),
        backup_id: %Schema{type: :string, description: "`bkp_…`"}
      },
      required: [:org_id, :backup_id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "BackupsDownloadOutput",
      type: :object,
      properties: %{
        url: %Schema{type: :string, description: "GET it (Range resumes a broken download)"},
        filename: %Schema{type: :string},
        size: %Schema{type: :integer, nullable: true, description: "bytes"},
        expires_at: %Schema{type: :string, format: :"date-time"}
      },
      required: [:url, :filename, :expires_at]
    })
  end

  use Ket.Op,
    name: "backups.download",
    summary: "Get a download link for a backup",
    description: """
    A presigned URL (valid 1 hour, ask again for a new one) that downloads a finished backup's .ketbak file: from
    the node for staging, download and local destinations, streamed from the bucket for s3, r2 and hf_bucket ones.
    The URL supports Range, so a broken download resumes. The file holds all data of its scope (encrypted when the
    backup is): needs data:export besides backups:write.
    """,
    permission: "backups:write",
    scope: :org,
    input: Input,
    output: Output,
    http: {:post, "/api/v1/orgs/:org_id/backups/:backup_id/download"},
    risk: :egress,
    sensitive: true,
    toolset: :projects,
    examples: [
      %{
        input: %{org_id: Schemas.ids().org, backup_id: Schemas.ids().bkp},
        output: %{
          url: "https://ket.example.com/api/v1/objects/eyJr.c2ln",
          filename: "#{Schemas.ids().bkp}.ketbak",
          size: 18_269_649,
          expires_at: "2026-12-01T11:00:00Z"
        },
        note: "fetch a backup to keep offline"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    target = opts[:target]

    with :ok <- Schemas.export(actor, target),
         {:ok, row} <- Schemas.row(actor, target, input.backup_id),
         {:ok, link} <- Transfer.download_url(row) do
      {:ok, %{link | expires_at: DateTime.to_iso8601(link.expires_at)},
       %{"backup_id" => [nil, row.id]}}
    end
  end
end

defmodule Ket.Ops.Backups.UploadUrl do
  @moduledoc "Op `backups.upload_url` (13 §6.6, §10): a presigned chunked upload URL for a backup file."
  alias Ket.Backups.Transfer
  alias Ket.Ops.Backups.Schemas
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "BackupsUploadUrlInput",
      type: :object,
      properties: %{org_id: Schemas.org_id()},
      required: [:org_id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "BackupsUploadUrlOutput",
      type: :object,
      properties: %{
        url: %Schema{type: :string},
        upload_id: %Schema{type: :string, description: "`upl_…`"},
        max_chunk_bytes: %Schema{type: :integer},
        expires_at: %Schema{type: :string, format: :"date-time"}
      },
      required: [:url, :upload_id, :max_chunk_bytes, :expires_at]
    })
  end

  use Ket.Op,
    name: "backups.upload_url",
    summary: "Get an upload link for a backup file",
    description: """
    A presigned URL (valid 24 hours) to upload a .ketbak file, e.g. to restore it here. PUT it in chunks of at most
    max_chunk_bytes with Content-Range: bytes <first>-<last>/<total>, each starting where the previous ended (308
    answers with Range and received); after an interruption, PUT an empty body with Content-Range: bytes */<total>
    to learn how much arrived and continue from there. The last chunk checks the file (magic, version, header,
    processedHash) and answers 201 with the backup_id of its new catalog row (source upload). Needs data:export.
    """,
    permission: "backups:write",
    scope: :org,
    input: Input,
    output: Output,
    http: {:post, "/api/v1/orgs/:org_id/backups/uploads"},
    risk: :write,
    sensitive: true,
    toolset: :projects,
    examples: [
      %{
        input: %{org_id: Schemas.ids().org},
        output: %{
          url: "https://ket.example.com/api/v1/uploads/eyJr.c2ln",
          upload_id: "upl_6f1d0c9a8b7e6d5c4b3a2918",
          max_chunk_bytes: 67_108_864,
          expires_at: "2026-12-02T10:00:00Z"
        },
        note: "bring a backup file from another instance"
      }
    ]

  @impl true
  def run(actor, _input, opts) do
    target = opts[:target]

    with :ok <- Schemas.export(actor, target),
         :ok <- Schemas.admin(actor, target, :instance, nil),
         {:ok, link} <- Transfer.upload_url(target.org_id, Schemas.actor(actor)) do
      {:ok, %{link | expires_at: DateTime.to_iso8601(link.expires_at)},
       %{"upload_id" => [nil, link.upload_id]}}
    end
  end
end

defmodule Ket.Ops.Backups.Verify do
  @moduledoc "Op `backups.verify` (13 §7.4, §10)."
  alias Ket.Backups.Lifecycle
  alias Ket.Ops.Backups.Schemas
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "BackupsVerifyInput",
      type: :object,
      properties: %{
        org_id: Schemas.org_id(),
        backup_id: %Schema{type: :string, description: "`bkp_…`"},
        level: %Schema{
          type: :string,
          enum: ["header", "full", "deep"],
          description: "header (default, now), full or deep (queued)"
        },
        passphrase: %Schema{
          type: :string,
          description: "header: checks the MAC of a passphrase-only file"
        }
      },
      required: [:org_id, :backup_id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "backups.verify",
    summary: "Verify a backup",
    description: """
    Verifies a finished backup and records the result on its catalog row (verified_at, verify_level,
    verify_status ok, failed or no_key; a failure also sends backup.verify_failed). header (now): the plaintext
    header and its MAC. full (queued): also processedHash over the stored body, no key needed. deep (queued): also
    decrypts and decompresses everything and checks rawHash, every entry and the manifest, writing nothing; a
    passphrase-only file needs its plan's stored passphrase. Poll backups.get for queued levels.
    """,
    permission: "backups:write",
    scope: :org,
    input: Input,
    output: Ket.Ops.Backups.Create.Output,
    http: {:post, "/api/v1/orgs/:org_id/backups/:backup_id/verify"},
    risk: :write,
    sensitive: true,
    sensitive_inputs: [:passphrase],
    toolset: :projects,
    examples: [
      %{
        input: %{org_id: Schemas.ids().org, backup_id: Schemas.ids().bkp, level: "deep"},
        output: Schemas.example(%{status: "ok", location: "#{Schemas.ids().bkp}.ketbak"}),
        note: "a full read-back check, queued"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    level = input.level || "header"

    with {:ok, row} <- Schemas.row(actor, opts[:target], input.backup_id) do
      result =
        if level == "header",
          do: Lifecycle.verify(row, "header", passphrase: input.passphrase),
          else: queue(row, level)

      with {:ok, row} <- result,
           do:
             {:ok, Schemas.render(row), %{"backup_id" => [nil, row.id], "level" => [nil, level]}}
    end
  end

  defp queue(%{status: s} = row, level) when s in ["ok", "ok_with_warnings"] do
    :ok = Ket.Backups.verify_later(row, level)
    {:ok, row}
  end

  defp queue(_row, _level),
    do: {:error, Ket.Error.new(:invalid_input, "only finished backups (ok) can be verified")}
end

defmodule Ket.Ops.Backups.Delete do
  @moduledoc "Op `backups.delete` (13 §10)."
  alias Ket.Ops.Backups.Schemas
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "BackupsDeleteInput",
      type: :object,
      properties: %{
        org_id: Schemas.org_id(),
        backup_id: %Schema{type: :string, description: "`bkp_…`"}
      },
      required: [:org_id, :backup_id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "backups.delete",
    summary: "Delete a backup",
    description: """
    Deletes a backup's file from its destination (the node or the bucket) and marks its catalog row deleted. A
    running backup cannot be deleted. There is no undo: the file is gone.
    """,
    permission: "backups:delete",
    scope: :org,
    input: Input,
    output: Ket.Ops.Backups.Create.Output,
    http: {:delete, "/api/v1/orgs/:org_id/backups/:backup_id"},
    risk: :irreversible,
    confirm: :always,
    toolset: :projects,
    examples: [
      %{
        input: %{org_id: Schemas.ids().org, backup_id: Schemas.ids().bkp},
        output: Schemas.example(%{status: "deleted", location: "#{Schemas.ids().bkp}.ketbak"}),
        note: "drop an old manual backup"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    with {:ok, row} <- Schemas.row(actor, opts[:target], input.backup_id),
         {:ok, row} <- Ket.Backups.delete(row) do
      {:ok, Schemas.render(row), %{"backup_id" => [row.id, nil]}}
    end
  end
end

defmodule Ket.Ops.Backups.Inspect do
  @moduledoc "Op `backups.inspect` (13 §8.2 steps 1-3, §10): the header read back from the stored file."
  alias Ket.Backups.{Destination, Format}
  alias Ket.Ops.Backups.Schemas
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "BackupsInspectInput",
      type: :object,
      properties: %{
        org_id: Schemas.org_id(),
        backup_id: %Schema{type: :string, description: "`bkp_…`"}
      },
      required: [:org_id, :backup_id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "BackupsInspectOutput",
      type: :object,
      properties: %{
        format_version: %Schema{type: :integer},
        header: %Schema{type: :object, additionalProperties: true},
        auth: %Schema{
          type: :string,
          description: "verified (MAC checked), unverified (no key at hand) or unauthenticated"
        },
        reason: %Schema{type: :string, nullable: true}
      },
      required: [:format_version, :header, :auth]
    })
  end

  use Ket.Op,
    name: "backups.inspect",
    summary: "Read a backup's header from its file",
    description: """
    Reads the plaintext header region of a backup's stored file (the node or a ranged GET from the bucket) without
    decrypting anything: format version, processedHash, rawHash, compression, encryption recipients (no wrapped
    keys), scope, schema versions and contents. auth says whether the header MAC was checked with the keyring.
    """,
    permission: "backups:read",
    scope: :org,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/orgs/:org_id/backups/:backup_id/header"},
    risk: :read,
    toolset: :projects,
    examples: [
      %{
        input: %{org_id: Schemas.ids().org, backup_id: Schemas.ids().bkp},
        output: %{
          format_version: 1,
          header: %{
            "formatVersion" => 1,
            "encrypted" => true,
            "compression" => %{"compressed" => true, "compAlgo" => "zstd", "compLevel" => 3}
          },
          auth: "verified",
          reason: nil
        },
        note: "check what a file holds before restoring it"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    target = opts[:target]

    with {:ok, row} <- Schemas.row(actor, target, input.backup_id),
         {:ok, region} <- Destination.region(row, Destination.target(row)),
         {:ok, report} <- Format.check_header({:binary, region}) do
      {:ok,
       %{
         format_version: report.format_version,
         header: report.header,
         auth: to_string(report.auth),
         reason: report.reason
       }}
    end
  end
end
