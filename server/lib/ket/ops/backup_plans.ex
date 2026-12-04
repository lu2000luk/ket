defmodule Ket.Ops.BackupPlans.Schemas do
  @moduledoc false
  # shared schemas of the backup plan Ops (13 §7, §10)
  import Ecto.Query, only: [from: 2]

  alias Ket.Backups.{Backup, Plan, Plans}
  alias Ket.Ops.Backups.Schemas, as: B
  alias OpenApiSpex.Schema

  @bpl "bpl_01jf3s8m4kq2t9x7n4k5m3w2ab"

  @doc false
  def bpl, do: @bpl

  @doc false
  def fields do
    %{
      name: %Schema{type: :string, minLength: 1, maxLength: 120},
      destination: B.destination(),
      include: %Schema{
        type: :object,
        additionalProperties: false,
        properties: %{
          analytics: %Schema{type: :string, enum: ["logical", "native", "skip"]},
          objects: %Schema{type: :boolean},
          request_traces: %Schema{type: :boolean},
          keyring: %Schema{type: :boolean}
        }
      },
      compression: %Schema{
        type: :object,
        additionalProperties: false,
        properties: %{
          algo: %Schema{type: :string, enum: ["zstd", "gzip", "none"]},
          level: %Schema{type: :integer, description: "zstd 1-19, gzip 1-9"}
        }
      },
      encryption: %Schema{
        type: :string,
        enum: ["none", "keyring", "passphrase", "keyring+passphrase"]
      },
      passphrase: %Schema{
        type: :string,
        minLength: 12,
        description: "stored wrapped by the keyring/KMS; needed by scheduled passphrase plans"
      },
      schedule: %Schema{
        type: :string,
        nullable: true,
        description: "5-field cron in timezone; empty = manual only"
      },
      timezone: %Schema{type: :string, description: "IANA name, default UTC"},
      retention: %Schema{
        type: :object,
        additionalProperties: false,
        description:
          "GFS: newest keep_last, plus the newest per day/ISO week/month/year for that many",
        properties: %{
          keep_last: %Schema{type: :integer, minimum: 0},
          daily: %Schema{type: :integer, minimum: 0},
          weekly: %Schema{type: :integer, minimum: 0},
          monthly: %Schema{type: :integer, minimum: 0},
          yearly: %Schema{type: :integer, minimum: 0},
          include_manual: %Schema{
            type: :boolean,
            description: "manual runs count too (default false)"
          }
        }
      },
      verify: %Schema{
        type: :object,
        additionalProperties: false,
        properties: %{
          after_upload: %Schema{type: :string, enum: ["none", "header", "full"]},
          deep_cron: %Schema{
            type: :string,
            nullable: true,
            description: "weekly deep check; empty = off"
          }
        }
      },
      download_ttl_h: %Schema{type: :integer, minimum: 1, maximum: 720},
      enabled: %Schema{type: :boolean}
    }
  end

  @doc false
  def plan do
    %Schema{
      type: :object,
      properties: %{
        id: %Schema{type: :string, description: "`bpl_…`"},
        name: %Schema{type: :string},
        scope: %Schema{type: :string, enum: ["instance", "org", "project", "env"]},
        org_id: %Schema{type: :string, nullable: true},
        project_id: %Schema{type: :string, nullable: true},
        env_id: %Schema{type: :string, nullable: true},
        destination: %Schema{type: :object, additionalProperties: true},
        include: %Schema{type: :object, additionalProperties: true},
        compression: %Schema{type: :object, additionalProperties: true},
        encryption: %Schema{type: :string},
        passphrase_set: %Schema{
          type: :boolean,
          description: "a passphrase is stored (never returned)"
        },
        schedule: %Schema{type: :string, nullable: true},
        timezone: %Schema{type: :string},
        retention: %Schema{type: :object, additionalProperties: true},
        verify: %Schema{type: :object, additionalProperties: true},
        download_ttl_h: %Schema{type: :integer},
        enabled: %Schema{type: :boolean},
        next_run_at: %Schema{type: :string, format: :"date-time", nullable: true},
        next_verify_at: %Schema{type: :string, format: :"date-time", nullable: true},
        last_backup: %Schema{
          type: :object,
          nullable: true,
          description: "the plan's newest backup",
          properties: %{
            id: %Schema{type: :string},
            status: %Schema{type: :string},
            started_at: %Schema{type: :string, format: :"date-time"},
            finished_at: %Schema{type: :string, format: :"date-time", nullable: true},
            processed_bytes: %Schema{type: :integer, nullable: true}
          }
        },
        created_by: %Schema{type: :string},
        inserted_at: %Schema{type: :string, format: :"date-time"},
        updated_at: %Schema{type: :string, format: :"date-time"}
      },
      required: [:id, :name, :scope, :destination, :encryption, :enabled, :timezone]
    }
  end

  @doc false
  def render(%Plan{} = p) do
    last =
      Ket.Repo.one(
        from(b in Backup, where: b.plan_id == ^p.id, order_by: [desc: b.started_at], limit: 1)
      )

    %{
      id: p.id,
      name: p.name,
      scope: p.scope,
      org_id: p.org_id,
      project_id: p.project_id,
      env_id: p.env_id,
      destination: p.destination,
      include: p.include,
      compression: p.compression,
      encryption: p.encryption,
      passphrase_set: p.passphrase_enc != nil,
      schedule: p.schedule,
      timezone: p.timezone,
      retention: p.retention,
      verify: p.verify,
      download_ttl_h: p.download_ttl_h,
      enabled: p.enabled,
      next_run_at: iso(p.next_run_at),
      next_verify_at: iso(p.next_verify_at),
      last_backup:
        last &&
          %{
            id: last.id,
            status: last.status,
            started_at: iso(last.started_at),
            finished_at: iso(last.finished_at),
            processed_bytes: last.processed_bytes
          },
      created_by: p.created_by,
      inserted_at: iso(p.inserted_at),
      updated_at: iso(p.updated_at)
    }
  end

  defp iso(nil), do: nil
  defp iso(t), do: DateTime.to_iso8601(t)

  @doc false
  def example(overrides \\ %{}),
    do:
      Map.merge(
        %{
          id: @bpl,
          name: "Nightly instance backup",
          scope: "instance",
          org_id: B.ids().org,
          project_id: nil,
          env_id: nil,
          destination: %{"kind" => "integration", "integration_id" => "backups-r2"},
          include: %{
            "analytics" => "logical",
            "objects" => true,
            "request_traces" => false,
            "keyring" => false
          },
          compression: %{"algo" => "zstd", "level" => 3},
          encryption: "keyring",
          passphrase_set: false,
          schedule: "0 2 * * *",
          timezone: "Etc/UTC",
          retention: %{
            "keep_last" => 3,
            "daily" => 7,
            "weekly" => 4,
            "monthly" => 6,
            "yearly" => 0,
            "include_manual" => false
          },
          verify: %{"after_upload" => "header", "deep_cron" => "0 4 * * 0"},
          download_ttl_h: 24,
          enabled: true,
          next_run_at: "2026-12-02T02:00:00.000000Z",
          next_verify_at: "2026-12-06T04:00:00.000000Z",
          last_backup: nil,
          created_by: "member:mem_01h455vb4pex5vsknk084sn02q",
          inserted_at: "2026-12-01T10:00:00.000000Z",
          updated_at: "2026-12-01T10:00:00.000000Z"
        },
        overrides
      )

  @doc false
  def get(actor, target, id) do
    with {:ok, plan} <- Plans.get(target.org_id, id),
         :ok <- B.admin(actor, target, plan.scope, plan.destination),
         do: {:ok, plan}
  end
end

defmodule Ket.Ops.BackupPlans.List do
  @moduledoc "Op `backup_plans.list` (13 §7, §10)."
  alias Ket.Backups.Plans
  alias Ket.Ops.BackupPlans.Schemas
  alias Ket.Ops.Backups.Schemas, as: B
  alias Ket.Ops.Page
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "BackupPlansListInput",
      type: :object,
      properties:
        Map.merge(
          %{
            org_id: B.org_id(),
            scope: %Schema{type: :string, enum: ["instance", "org", "project", "env"]},
            for_project_id: %Schema{type: :string, description: "only plans of this project"},
            for_env_id: %Schema{type: :string, description: "only plans of this environment"}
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
      title: "BackupPlansListOutput",
      type: :object,
      properties: %{plans: %Schema{type: :array, items: Schemas.plan()}, next: Page.next()},
      required: [:plans, :next]
    })
  end

  use Ket.Op,
    name: "backup_plans.list",
    summary: "List backup plans",
    description: """
    The org's backup plans by name, `limit` per page (pass `next` as `after`): scope, destination (staging,
    download, local or an s3/r2/hf_bucket integration), contents, compression, encryption (whether a passphrase is
    stored, never the passphrase), cron schedule with the next run and the next deep verification, GFS retention,
    and the newest backup. Filters: scope, for_project_id, for_env_id.
    """,
    permission: "backups:read",
    scope: :org,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/orgs/:org_id/backup-plans"},
    risk: :read,
    toolset: :projects,
    examples: [
      %{
        input: %{org_id: B.ids().org},
        output: %{plans: [Schemas.example()], next: nil},
        note: "every plan"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    filters = %{scope: input.scope, project_id: input.for_project_id, env_id: input.for_env_id}

    with {:ok, {rows, next}} <-
           Plans.list(opts[:target].org_id, filters, input.limit, input.after) do
      {:ok, %{plans: Enum.map(rows, &Schemas.render/1), next: next}}
    end
  end
end

defmodule Ket.Ops.BackupPlans.Get do
  @moduledoc "Op `backup_plans.get` (13 §7, §10)."
  alias Ket.Ops.BackupPlans.Schemas
  alias Ket.Ops.Backups.Schemas, as: B
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "BackupPlansGetInput",
      type: :object,
      properties: %{org_id: B.org_id(), plan_id: %Schema{type: :string, description: "`bpl_…`"}},
      required: [:org_id, :plan_id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.BackupPlans.Schemas
    OpenApiSpex.schema(Map.put(Schemas.plan(), :title, "BackupPlan"))
  end

  use Ket.Op,
    name: "backup_plans.get",
    summary: "Get a backup plan",
    description: """
    One backup plan: scope, destination, contents, compression, encryption (passphrase_set says whether one is
    stored), schedule and time zone with the next run, retention, verification with the next deep check, the
    download TTL, enabled, and the newest backup.
    """,
    permission: "backups:read",
    scope: :org,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/orgs/:org_id/backup-plans/:plan_id"},
    risk: :read,
    toolset: :projects,
    examples: [
      %{
        input: %{org_id: B.ids().org, plan_id: Schemas.bpl()},
        output: Schemas.example(),
        note: "a nightly plan to R2"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    with {:ok, plan} <- Schemas.get(actor, opts[:target], input.plan_id),
         do: {:ok, Schemas.render(plan)}
  end
end

defmodule Ket.Ops.BackupPlans.Create do
  @moduledoc "Op `backup_plans.create` (13 §7, §10)."
  alias Ket.Backups.Plans
  alias Ket.Ops.BackupPlans.Schemas
  alias Ket.Ops.Backups.Schemas, as: B
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.BackupPlans.Schemas
    alias Ket.Ops.Backups.Schemas, as: B

    OpenApiSpex.schema(%{
      title: "BackupPlansCreateInput",
      type: :object,
      properties:
        Map.merge(Schemas.fields(), %{
          org_id: B.org_id(),
          scope: %Schema{type: :string, enum: ["instance", "org", "project", "env"]},
          project_id: %Schema{type: :string},
          env_id: %Schema{type: :string}
        }),
      required: [:org_id, :scope, :name, :destination],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "backup_plans.create",
    summary: "Create a backup plan",
    description: """
    Creates a backup plan for the instance, an org, a project or an environment: destination (an s3, r2 or
    hf_bucket integration, download, local, staging), contents (analytics logical/native/skip, objects, request
    traces, keyring), compression (zstd 3 default), encryption (keyring default; a passphrase is stored wrapped by
    the keyring/KMS and is required for a scheduled passphrase plan), schedule (5-field cron in timezone; omit for
    manual runs), retention (GFS: keep_last 3, daily 7, weekly 4, monthly 6, yearly 0 by default; never applied
    after a failed run), verification (after_upload header|full|none, weekly deep_cron) and download_ttl_h.
    Instance scope and local destinations need instance admin. Run it with backup_plans.run_now.
    """,
    permission: "backups:write",
    scope: :org,
    input: Input,
    output: Ket.Ops.BackupPlans.Get.Output,
    http: {:post, "/api/v1/orgs/:org_id/backup-plans"},
    risk: :write,
    sensitive: true,
    sensitive_inputs: [:passphrase],
    toolset: :projects,
    examples: [
      %{
        input: %{
          org_id: B.ids().org,
          scope: "instance",
          name: "Nightly instance backup",
          destination: %{kind: "integration", integration_id: "backups-r2"},
          schedule: "0 2 * * *"
        },
        output: Schemas.example(),
        note: "nightly to an R2 bucket, keyring-encrypted, default retention"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    target = opts[:target]
    attrs = input |> Map.take(Map.keys(Schemas.fields())) |> B.stringify()

    with {:ok, scope} <- B.scope(input, target),
         :ok <- B.admin(actor, target, scope.kind, attrs["destination"]),
         {:ok, plan} <- Plans.create(scope, attrs, B.actor(actor)) do
      {:ok, Schemas.render(plan), %{"plan_id" => [nil, plan.id], "name" => [nil, plan.name]}}
    end
  end
end

defmodule Ket.Ops.BackupPlans.Update do
  @moduledoc "Op `backup_plans.update` (13 §7, §10)."
  alias Ket.Backups.Plans
  alias Ket.Ops.BackupPlans.Schemas
  alias Ket.Ops.Backups.Schemas, as: B
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.BackupPlans.Schemas
    alias Ket.Ops.Backups.Schemas, as: B

    OpenApiSpex.schema(%{
      title: "BackupPlansUpdateInput",
      type: :object,
      properties:
        Map.merge(Schemas.fields(), %{
          org_id: B.org_id(),
          plan_id: %Schema{type: :string, description: "`bpl_…`"}
        }),
      required: [:org_id, :plan_id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "backup_plans.update",
    summary: "Update a backup plan",
    description: """
    Changes a backup plan: only the fields given (name, destination, include, compression, encryption, passphrase,
    schedule, timezone, retention, verify, download_ttl_h, enabled). An empty schedule makes it manual only. A new
    passphrase replaces the stored one; switching to an encryption without a passphrase drops it. The next run and
    deep verification are recomputed. Backups already made are not changed.
    """,
    permission: "backups:write",
    scope: :org,
    input: Input,
    output: Ket.Ops.BackupPlans.Get.Output,
    http: {:patch, "/api/v1/orgs/:org_id/backup-plans/:plan_id"},
    risk: :write,
    sensitive: true,
    sensitive_inputs: [:passphrase],
    toolset: :projects,
    examples: [
      %{
        input: %{org_id: B.ids().org, plan_id: Schemas.bpl(), retention: %{daily: 14}},
        output:
          Schemas.example(%{
            retention: %{
              "keep_last" => 3,
              "daily" => 14,
              "weekly" => 4,
              "monthly" => 6,
              "yearly" => 0,
              "include_manual" => false
            }
          }),
        note: "keep two weeks of dailies"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    target = opts[:target]
    attrs = input |> Map.take(Map.keys(Schemas.fields())) |> B.stringify()

    with {:ok, plan} <- Schemas.get(actor, target, input.plan_id),
         :ok <- B.admin(actor, target, plan.scope, attrs["destination"]),
         {:ok, updated} <- Plans.update(plan, attrs) do
      {:ok, Schemas.render(updated), %{"plan_id" => [plan.id, plan.id]}}
    end
  end
end

defmodule Ket.Ops.BackupPlans.Delete do
  @moduledoc "Op `backup_plans.delete` (13 §7, §10)."
  alias Ket.Backups.Plans
  alias Ket.Ops.BackupPlans.Schemas
  alias Ket.Ops.Backups.Schemas, as: B
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "BackupPlansDeleteInput",
      type: :object,
      properties: %{org_id: B.org_id(), plan_id: %Schema{type: :string, description: "`bpl_…`"}},
      required: [:org_id, :plan_id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "backup_plans.delete",
    summary: "Delete a backup plan",
    description: """
    Deletes a backup plan: it stops running. Its backups stay in the catalog and at their destination (delete them
    with backups.delete).
    """,
    permission: "backups:delete",
    scope: :org,
    input: Input,
    output: Ket.Ops.BackupPlans.Get.Output,
    http: {:delete, "/api/v1/orgs/:org_id/backup-plans/:plan_id"},
    risk: :destructive,
    confirm: :always,
    toolset: :projects,
    examples: [
      %{
        input: %{org_id: B.ids().org, plan_id: Schemas.bpl()},
        output: Schemas.example(%{enabled: false}),
        note: "retire a plan"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    with {:ok, plan} <- Schemas.get(actor, opts[:target], input.plan_id),
         {:ok, deleted} <- Plans.delete(plan) do
      {:ok, Schemas.render(deleted), %{"plan_id" => [plan.id, nil]}}
    end
  end
end

defmodule Ket.Ops.BackupPlans.RunNow do
  @moduledoc "Op `backup_plans.run_now` (13 §7, §10)."
  alias Ket.Ops.BackupPlans.Schemas
  alias Ket.Ops.Backups.Schemas, as: B
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "BackupPlansRunNowInput",
      type: :object,
      properties: %{
        org_id: B.org_id(),
        plan_id: %Schema{type: :string, description: "`bpl_…`"},
        passphrase: %Schema{
          type: :string,
          minLength: 12,
          description: "for a passphrase plan that stores none"
        }
      },
      required: [:org_id, :plan_id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "backup_plans.run_now",
    summary: "Run a backup plan now",
    description: """
    Starts a backup of the plan now (source manual, also when the plan is disabled) and returns its catalog row
    (status running; poll backups.get). It goes to the plan's destination, is verified after upload and counts
    for retention when the plan's retention includes manual runs. One backup runs at a time (conflict otherwise).
    """,
    permission: "backups:write",
    scope: :org,
    input: Input,
    output: Ket.Ops.Backups.Create.Output,
    http: {:post, "/api/v1/orgs/:org_id/backup-plans/:plan_id/run"},
    risk: :write,
    sensitive: true,
    sensitive_inputs: [:passphrase],
    toolset: :projects,
    examples: [
      %{
        input: %{org_id: B.ids().org, plan_id: Schemas.bpl()},
        output:
          B.example(%{
            scope: "instance",
            project_id: nil,
            env_id: nil,
            destination: %{"kind" => "integration", "integration_id" => "backups-r2"}
          }),
        note: "an extra backup before an upgrade"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    with {:ok, plan} <- Schemas.get(actor, opts[:target], input.plan_id),
         {:ok, row} <- Ket.Backups.run_plan(plan, B.actor(actor), passphrase: input.passphrase) do
      {:ok, B.render(row), %{"plan_id" => [nil, plan.id], "backup_id" => [nil, row.id]}}
    end
  end
end

defmodule Ket.Ops.BackupPlans.Rescan do
  @moduledoc "Op `backup_plans.rescan` (13 §7.1, §10)."
  alias Ket.Backups.Lifecycle
  alias Ket.Ops.BackupPlans.Schemas
  alias Ket.Ops.Backups.Schemas, as: B
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "BackupPlansRescanInput",
      type: :object,
      properties: %{org_id: B.org_id(), plan_id: %Schema{type: :string, description: "`bpl_…`"}},
      required: [:org_id, :plan_id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "BackupPlansRescanOutput",
      type: :object,
      properties: %{
        files: %Schema{type: :integer, description: ".ketbak files at the destination"},
        added: %Schema{
          type: :integer,
          description: "files the catalog did not know (source discovered)"
        },
        skipped: %Schema{type: :integer, description: "files whose header could not be read"}
      },
      required: [:files, :added, :skipped]
    })
  end

  use Ket.Op,
    name: "backup_plans.rescan",
    summary: "Rescan a plan's destination",
    description: """
    Lists the plan's integration destination and adds every .ketbak file the catalog does not know as a backup
    with source discovered (its header read from the file, no key needed): after a restore into a new instance, or
    for files copied there by hand. Files whose header cannot be read are counted as skipped.
    """,
    permission: "backups:write",
    scope: :org,
    input: Input,
    output: Output,
    http: {:post, "/api/v1/orgs/:org_id/backup-plans/:plan_id/rescan"},
    risk: :write,
    toolset: :projects,
    examples: [
      %{
        input: %{org_id: B.ids().org, plan_id: Schemas.bpl()},
        output: %{files: 14, added: 2, skipped: 0},
        note: "rebuild the catalog after moving instances"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    with {:ok, plan} <- Schemas.get(actor, opts[:target], input.plan_id),
         {:ok, r} <- Lifecycle.rescan(plan, B.actor(actor)) do
      {:ok, r, %{"plan_id" => [nil, plan.id], "added" => [nil, r.added]}}
    end
  end
end
