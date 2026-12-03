defmodule Ket.Ops.Backups.Schemas do
  @moduledoc false
  # shared schemas of the backup Ops (13 §10)
  alias OpenApiSpex.Schema

  @ids %{
    org: "org_01h455vb4pex5vsknk084sn02q",
    env: "env_01h455vb4pex5vsknk084sn02q",
    bkp: "bkp_01jf3s8m4kq2t9x7n4k5m3w2ab"
  }

  @doc false
  def ids, do: @ids

  @doc false
  def org_id, do: %Schema{type: :string, description: "the org (`org_…`)"}

  @doc false
  def backup do
    %Schema{
      type: :object,
      properties: %{
        id: %Schema{type: :string, description: "`bkp_…`"},
        plan_id: %Schema{
          type: :string,
          nullable: true,
          description: "`bpl_…`, null for ad-hoc backups"
        },
        scope: %Schema{type: :string, enum: ["instance", "org", "project", "env"]},
        org_id: %Schema{type: :string, nullable: true},
        project_id: %Schema{type: :string, nullable: true},
        env_id: %Schema{type: :string, nullable: true},
        source: %Schema{
          type: :string,
          description: "manual, schedule, pre_restore, cli, upload or discovered"
        },
        status: %Schema{
          type: :string,
          description:
            "running, uploading, verifying, ok, ok_with_warnings, failed, cancelled, expired (retention or " <>
              "download TTL) or deleted"
        },
        destination: %Schema{type: :object, additionalProperties: true},
        location: %Schema{
          type: :string,
          nullable: true,
          description: "file name or path of the .ketbak file"
        },
        processed_bytes: %Schema{
          type: :integer,
          nullable: true,
          description: "file body size as stored"
        },
        raw_bytes: %Schema{
          type: :integer,
          nullable: true,
          description: "payload size before compression"
        },
        consistency: %Schema{
          type: :string,
          nullable: true,
          description: "strict or fuzzy (13 §4)"
        },
        cut_at: %Schema{type: :string, format: :"date-time", nullable: true},
        verified_at: %Schema{type: :string, format: :"date-time", nullable: true},
        verify_level: %Schema{type: :string, nullable: true, description: "header, full or deep"},
        verify_status: %Schema{type: :string, nullable: true, description: "ok, failed or no_key"},
        started_at: %Schema{type: :string, format: :"date-time"},
        finished_at: %Schema{type: :string, format: :"date-time", nullable: true},
        error: %Schema{type: :string, nullable: true},
        created_by: %Schema{type: :string},
        header: %Schema{
          type: :object,
          nullable: true,
          additionalProperties: true,
          description:
            "the file's public header (hashes, compression, encryption recipients without keys, contents)"
        }
      },
      required: [:id, :scope, :status, :destination, :started_at, :created_by]
    }
  end

  @doc false
  def render(b),
    do: %{
      id: b.id,
      plan_id: b.plan_id,
      scope: b.scope,
      org_id: b.org_id,
      project_id: b.project_id,
      env_id: b.env_id,
      source: b.source,
      status: b.status,
      destination: b.destination,
      location: b.location,
      processed_bytes: b.processed_bytes,
      raw_bytes: b.raw_bytes,
      consistency: b.consistency,
      cut_at: b.cut_at && DateTime.to_iso8601(b.cut_at),
      verified_at: b.verified_at && DateTime.to_iso8601(b.verified_at),
      verify_level: b.verify_level,
      verify_status: b.verify_status,
      started_at: DateTime.to_iso8601(b.started_at),
      finished_at: b.finished_at && DateTime.to_iso8601(b.finished_at),
      error: b.error,
      created_by: b.created_by,
      header: b.header
    }

  @doc false
  def example(overrides \\ %{}),
    do:
      Map.merge(
        %{
          id: @ids.bkp,
          plan_id: nil,
          scope: "env",
          org_id: @ids.org,
          project_id: "prj_01h455vb4pex5vsknk084sn02q",
          env_id: @ids.env,
          source: "manual",
          status: "running",
          destination: %{"kind" => "staging"},
          location: nil,
          processed_bytes: nil,
          raw_bytes: nil,
          consistency: nil,
          cut_at: nil,
          verified_at: nil,
          verify_level: nil,
          verify_status: nil,
          started_at: "2026-12-01T02:00:00.000000Z",
          finished_at: nil,
          error: nil,
          created_by: "member:mem_01h455vb4pex5vsknk084sn02q",
          header: nil
        },
        overrides
      )

  @doc false
  def actor(%{kind: kind, id: id}), do: "#{kind}:#{id}"

  @doc false
  # the input's destination schema (backups.create, backup_plans.*)
  def destination do
    %Schema{
      type: :object,
      additionalProperties: false,
      properties: %{
        kind: %Schema{
          type: :string,
          enum: ["staging", "download", "local", "integration"],
          description:
            "staging (node, kept), download (node, deleted after download_ttl_h), local (a directory on the " <>
              "node, instance admin) or integration (an s3, r2 or hf_bucket install)"
        },
        path: %Schema{type: :string, description: "local: an absolute directory on the node"},
        integration_id: %Schema{
          type: :string,
          description: "integration: the install (`int_…` or name)"
        },
        prefix: %Schema{
          type: :string,
          description: "integration: a folder under the install's prefix"
        }
      },
      required: [:kind]
    }
  end

  @doc false
  def scope(%{scope: "instance"}, t), do: {:ok, %{kind: :instance, org_id: t.org_id}}

  def scope(%{scope: "org"} = i, t) when is_nil(i.project_id) and is_nil(i.env_id),
    do: {:ok, %{kind: :org, org_id: t.org_id}}

  def scope(%{scope: "project", project_id: p} = i, t) when is_binary(p) and is_nil(i.env_id),
    do: {:ok, %{kind: :project, org_id: t.org_id, project_id: t.project_id}}

  def scope(%{scope: "env", env_id: e}, t) when is_binary(e),
    do: {:ok, %{kind: :env, org_id: t.org_id, project_id: t.project_id, env_id: t.env_id}}

  def scope(_input, _t),
    do:
      {:error,
       Ket.Error.new(
         :invalid_input,
         "scope: instance and org take no project_id/env_id, project needs project_id, env needs env_id"
       )}

  @doc false
  # the instance scope and a directory on the node are instance-admin matters (13 §6.6, §10)
  def admin(actor, target, scope_kind, destination) do
    needs? =
      scope_kind in [:instance, "instance"] or get_in(destination || %{}, ["kind"]) == "local"

    if needs? and not Ket.Authz.can?(actor, "instance:admin", %{org_id: target.org_id}),
      do:
        {:error,
         Ket.Error.new(:forbidden, "instance scope and local destinations need instance admin")},
      else: :ok
  end

  @doc false
  # Ops hand out every byte of the scope's data: data:export on top of backups:write (13 §10)
  def export(actor, target) do
    if Ket.Authz.can?(actor, "data:export", %{org_id: target.org_id}),
      do: :ok,
      else:
        {:error, Ket.Error.new(:forbidden, "downloading or uploading backups needs data:export")}
  end

  @doc false
  def stringify(%{} = m) when not is_struct(m),
    do: for({k, v} <- m, v != nil, into: %{}, do: {to_string(k), stringify(v)})

  def stringify(%_{} = s), do: s |> Map.from_struct() |> stringify()
  def stringify(v), do: v

  @doc false
  # the catalog row, checked against the instance scope rule
  def row(actor, target, id) do
    with {:ok, row} <- Ket.Backups.get(target.org_id, id),
         :ok <- admin(actor, target, row.scope, nil),
         do: {:ok, row}
  end
end

defmodule Ket.Ops.Backups.Create do
  @moduledoc "Op `backups.create` (13 §3, §4, §10): a full backup of a scope into a `.ketbak` file."
  alias Ket.Ops.Backups.Schemas
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "BackupsCreateInput",
      type: :object,
      properties: %{
        org_id: Schemas.org_id(),
        scope: %Schema{
          type: :string,
          enum: ["instance", "org", "project", "env"],
          description: "instance needs instance admin; project needs project_id, env needs env_id"
        },
        project_id: %Schema{type: :string},
        env_id: %Schema{type: :string},
        include: %Schema{
          type: :object,
          additionalProperties: false,
          properties: %{
            analytics: %Schema{
              type: :string,
              enum: ["logical", "native", "skip"],
              description: "default logical; native: instance scope on ClickHouse/Doris"
            },
            objects: %Schema{type: :boolean, description: "default true"},
            request_traces: %Schema{type: :boolean, description: "default false"},
            keyring: %Schema{
              type: :boolean,
              description:
                "put the encryption keyring inside the file (needs a passphrase recipient)"
            }
          }
        },
        compression: %Schema{
          type: :object,
          additionalProperties: false,
          properties: %{
            algo: %Schema{
              type: :string,
              enum: ["zstd", "gzip", "none"],
              description: "default zstd"
            },
            level: %Schema{
              type: :integer,
              description: "zstd 1-19 (default 3), gzip 1-9 (default 6)"
            }
          }
        },
        encryption: %Schema{
          type: :string,
          enum: ["none", "keyring", "passphrase", "keyring+passphrase"],
          description: "default keyring when a keyring or KMS is configured, else none"
        },
        passphrase: %Schema{
          type: :string,
          minLength: 12,
          description: "for a passphrase recipient"
        },
        destination: Schemas.destination()
      },
      required: [:org_id, :scope],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Backups.Schemas
    OpenApiSpex.schema(Map.put(Schemas.backup(), :title, "Backup"))
  end

  use Ket.Op,
    name: "backups.create",
    summary: "Start a backup of the instance, an org, a project or an environment",
    description: """
    Starts a full backup of a scope into one self-describing .ketbak file and returns its catalog row (status
    running; poll backups.get). The file holds the app database read in one snapshot (cutAt), the analytics data
    (logical rows, or a native ClickHouse/Doris snapshot for instance scope), git data, stored objects as stored
    (sealed ones stay sealed), the redacted config (instance scope) and, on request, the keyring. Secrets stay
    wrapped by the keyring or KMS. Compression zstd/gzip/none; encryption keyring, passphrase or both (none is
    allowed). Destination: the node's staging directory, a download file (backups.download), a local directory
    (instance admin) or an s3, r2 or hf_bucket integration. One backup runs at a time (conflict otherwise).
    Instance scope needs instance admin. Plans (backup_plans.*) schedule backups.
    """,
    permission: "backups:write",
    scope: :org,
    input: Input,
    output: Output,
    http: {:post, "/api/v1/orgs/:org_id/backups"},
    risk: :write,
    sensitive: true,
    sensitive_inputs: [:passphrase],
    toolset: :projects,
    examples: [
      %{
        input: %{org_id: Schemas.ids().org, scope: "env", env_id: Schemas.ids().env},
        output: Schemas.example(),
        note: "an environment, keyring-encrypted, zstd 3, into staging"
      },
      %{
        input: %{
          org_id: Schemas.ids().org,
          scope: "instance",
          encryption: "keyring+passphrase",
          passphrase: "correct horse battery staple",
          include: %{analytics: "logical", keyring: false},
          destination: %{kind: "local", path: "/mnt/backups"}
        },
        output:
          Schemas.example(%{
            scope: "instance",
            project_id: nil,
            env_id: nil,
            destination: %{"kind" => "local", "path" => "/mnt/backups"}
          }),
        note: "the whole instance to a mounted volume, openable by the keyring or the passphrase"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    target = opts[:target]

    raw =
      Schemas.stringify(
        Map.take(input, [:include, :compression, :encryption, :passphrase, :destination])
      )

    with {:ok, scope} <- Schemas.scope(input, target),
         :ok <- Schemas.admin(actor, target, scope.kind, raw["destination"]),
         {:ok, spec} <- Ket.Backups.normalize(raw),
         {:ok, row} <- Ket.Backups.create(scope, spec, Schemas.actor(actor)) do
      {:ok, Schemas.render(row), %{"scope" => [nil, input.scope], "backup_id" => [nil, row.id]}}
    end
  end
end

defmodule Ket.Ops.Backups.List do
  @moduledoc "Op `backups.list` (13 §10): the backup catalog of an org, newest first."
  alias Ket.Ops.Backups.Schemas
  alias Ket.Ops.Page
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "BackupsListInput",
      type: :object,
      properties:
        Map.merge(
          %{
            org_id: Schemas.org_id(),
            scope: %Schema{type: :string, enum: ["instance", "org", "project", "env"]},
            status: %Schema{type: :string, description: "e.g. ok, failed, running"},
            for_env_id: %Schema{type: :string, description: "only backups of this environment"},
            plan_id: %Schema{type: :string, description: "only backups of this plan (`bpl_…`)"}
          },
          Page.input()
        ),
      required: [:org_id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "BackupsListOutput",
      type: :object,
      properties: %{
        backups: %Schema{type: :array, items: Schemas.backup()},
        next: Page.next()
      },
      required: [:backups, :next]
    })
  end

  use Ket.Op,
    name: "backups.list",
    summary: "List backups",
    description: """
    The org's backup catalog, newest first, `limit` per page (pass `next` as `after`): every backup Ket made of the
    instance, the org, its projects and environments, with its status (running, ok, ok_with_warnings, failed),
    destination and file location, sizes raw and as stored, consistency (strict or fuzzy) and cut time, and the
    file's public header, its plan and verification state. Filters: scope, status, for_env_id, plan_id. Never
    returns keys or passphrases.
    """,
    permission: "backups:read",
    scope: :org,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/orgs/:org_id/backups"},
    risk: :read,
    toolset: :projects,
    examples: [
      %{
        input: %{org_id: Schemas.ids().org, status: "ok"},
        output: %{backups: [Schemas.example(%{status: "ok"})], next: nil},
        note: "finished backups"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    filters = %{
      scope: input.scope,
      status: input.status,
      env_id: input.for_env_id,
      plan_id: input.plan_id
    }

    with {:ok, {rows, next}} <-
           Ket.Backups.list(opts[:target].org_id, filters, input.limit, input.after) do
      {:ok, %{backups: Enum.map(rows, &Schemas.render/1), next: next}}
    end
  end
end

defmodule Ket.Ops.Backups.Get do
  @moduledoc "Op `backups.get` (13 §10): one catalog row with the file's public header."
  alias Ket.Ops.Backups.Schemas
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "BackupsGetInput",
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
    name: "backups.get",
    summary: "Get a backup",
    description: """
    One backup of the catalog: scope, status, destination and location, sizes raw and as stored, processedHash and
    rawHash in the header, compression and encryption settings (recipients without their wrapped keys), the counts
    per source (app DB tables and rows, analytics, git, objects with missing ones) and the consistency with its cut
    time. Poll it after backups.create until the status is no longer running.
    """,
    permission: "backups:read",
    scope: :org,
    input: Input,
    output: Ket.Ops.Backups.Create.Output,
    http: {:get, "/api/v1/orgs/:org_id/backups/:backup_id"},
    risk: :read,
    toolset: :projects,
    examples: [
      %{
        input: %{org_id: Schemas.ids().org, backup_id: Schemas.ids().bkp},
        output:
          Schemas.example(%{
            status: "ok",
            location: "#{Schemas.ids().bkp}.ketbak",
            processed_bytes: 18_204_113,
            raw_bytes: 96_112_933,
            consistency: "strict",
            cut_at: "2026-12-01T02:00:01.204000Z",
            finished_at: "2026-12-01T02:03:07.312000Z"
          }),
        note: "a finished environment backup"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, row} <- Ket.Backups.get(opts[:target].org_id, input.backup_id),
         do: {:ok, Schemas.render(row)}
  end
end
