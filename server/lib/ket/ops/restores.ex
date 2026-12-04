defmodule Ket.Ops.Restores.Schemas do
  @moduledoc false
  # shared schemas of the restore and maintenance Ops (13 §8, §10)
  alias Ket.Ops.Backups.Schemas, as: B
  alias OpenApiSpex.Schema

  @rst "rst_01jf3t2b8n5m7q9x4k2h6w3cde"

  @doc false
  def rst, do: @rst

  @doc false
  def restore do
    %Schema{
      type: :object,
      properties: %{
        id: %Schema{type: :string, description: "`rst_…`"},
        backup_id: %Schema{
          type: :string,
          nullable: true,
          description: "`bkp_…` of a catalog source"
        },
        org_id: %Schema{type: :string, nullable: true},
        source: %Schema{
          type: :object,
          additionalProperties: true,
          description:
            "the backup restored: a catalog row (backup_id), a destination URL or a file"
        },
        target_scope: %Schema{type: :object, additionalProperties: true},
        mode: %Schema{type: :string, enum: ["dry_run", "empty", "replace"]},
        status: %Schema{
          type: :string,
          enum: ["validating", "running", "verifying", "ok", "failed", "cancelled"]
        },
        stats: %Schema{type: :object, additionalProperties: true},
        report: %Schema{
          type: :object,
          nullable: true,
          additionalProperties: true,
          description:
            "per-table counts (backup, kept for the scope, target before), schema steps, objects, config keys " <>
              "that differ, warnings, mismatches and the pre_restore backup id"
        },
        started_at: %Schema{type: :string, format: :"date-time"},
        finished_at: %Schema{type: :string, format: :"date-time", nullable: true},
        error: %Schema{type: :string, nullable: true},
        created_by: %Schema{type: :string}
      },
      required: [:id, :mode, :status, :started_at, :created_by]
    }
  end

  @doc false
  def render(r),
    do: %{
      id: r.id,
      backup_id: r.backup_id,
      org_id: r.org_id,
      source: r.source,
      target_scope: r.target_scope,
      mode: r.mode,
      status: r.status,
      stats: r.stats,
      report: r.report,
      started_at: DateTime.to_iso8601(r.started_at),
      finished_at: r.finished_at && DateTime.to_iso8601(r.finished_at),
      error: r.error,
      created_by: r.created_by
    }

  @doc false
  def example(overrides \\ %{}),
    do:
      Map.merge(
        %{
          id: @rst,
          backup_id: B.ids().bkp,
          org_id: B.ids().org,
          source: %{"kind" => "manual", "backup_id" => B.ids().bkp},
          target_scope: %{"kind" => "env", "env_id" => B.ids().env},
          mode: "dry_run",
          status: "validating",
          stats: %{},
          report: nil,
          started_at: "2026-12-02T09:00:00.000000Z",
          finished_at: nil,
          error: nil,
          created_by: "member:mem_01h455vb4pex5vsknk084sn02q"
        },
        overrides
      )

  @doc false
  def maintenance do
    info = %Schema{
      type: :object,
      nullable: true,
      properties: %{
        by: %Schema{type: :string, description: "a member, restore:rst_…, cli or KET_MAINTENANCE"},
        reason: %Schema{type: :string, nullable: true},
        since: %Schema{type: :string, nullable: true}
      }
    }

    %Schema{
      type: :object,
      properties: %{
        instance: info,
        envs: %Schema{
          type: :object,
          additionalProperties: info,
          description: "environments in maintenance, by `env_…` id"
        },
        retry_after: %Schema{type: :integer, description: "seconds clients are told to wait"}
      },
      required: [:instance, :envs, :retry_after]
    }
  end

  @doc false
  def render_maintenance(s),
    do: %{instance: s.instance, envs: s.envs, retry_after: Ket.Maintenance.retry_after()}

  @doc false
  # instance scope and empty mode are instance-admin matters (13 §10)
  def instance_admin(actor, target, needs?) do
    if needs? and not Ket.Authz.can?(actor, "instance:admin", %{org_id: target.org_id}),
      do:
        {:error, Ket.Error.new(:forbidden, "instance scope and empty mode need instance admin")},
      else: :ok
  end
end

defmodule Ket.Ops.Restores.Create do
  @moduledoc "Op `restores.create` (13 §8, §10): restore a backup into a scope (dry run, empty or replace)."
  alias Ket.Backups.Restore
  alias Ket.Ops.Backups.Schemas, as: B
  alias Ket.Ops.Restores.Schemas
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "RestoresCreateInput",
      type: :object,
      properties: %{
        org_id: B.org_id(),
        backup_id: %Schema{
          type: :string,
          description: "the catalog backup (`bkp_…`, also uploads); or url"
        },
        url: %Schema{
          type: :string,
          description:
            "a destination URL (s3://, r2://, hf://buckets/…) read with the node's KET_BACKUP_* credentials"
        },
        mode: %Schema{
          type: :string,
          enum: ["dry_run", "empty", "replace"],
          description:
            "dry_run: validate and report only; empty: into a target without the scope (instance admin); " <>
              "replace: the scope is replaced after a pre_restore backup"
        },
        scope: %Schema{
          type: :string,
          enum: ["instance", "org", "project", "env"],
          description: "default the backup's own scope; any narrower scope the backup contains"
        },
        project_id: %Schema{type: :string},
        env_id: %Schema{type: :string},
        passphrase: %Schema{type: :string, description: "for a passphrase-encrypted backup"},
        accept_unauthenticated: %Schema{
          type: :boolean,
          description: "accept a backup whose header is not authenticated (auth none)"
        },
        skip_preverify: %Schema{
          type: :boolean,
          description:
            "skip the full verify read before writing (replace keeps the pre_restore backup)"
        },
        skip_pre_restore: %Schema{
          type: :boolean,
          description: "replace without the pre_restore backup; needs confirm_scope"
        },
        confirm_scope: %Schema{
          type: :string,
          description: "typed confirmation of skip_pre_restore: the scope's id (or instance)"
        },
        keep_maintenance: %Schema{
          type: :boolean,
          description: "leave the scope in maintenance mode after the restore"
        },
        resume_id: %Schema{
          type: :string,
          description: "`rst_…` of a killed restore to resume (its checkpoints are kept)"
        }
      },
      required: [:org_id, :mode],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Restores.Schemas
    OpenApiSpex.schema(Map.put(Schemas.restore(), :title, "Restore"))
  end

  use Ket.Op,
    name: "restores.create",
    summary: "Restore a backup (dry run, empty or replace)",
    description: """
    Restores a .ketbak backup (a catalog row or a destination URL) into a scope it contains and returns the restore
    row (status validating; poll restores.get). Validation first: header, key and MAC (a wrong key is refused
    before any write), schema version (newer refused; a :contract migration in between refuses replace and scoped
    restores), a full verify read. dry_run writes nothing and reports per-table counts, schema steps and warnings.
    empty loads into a target without the scope. replace takes a pre_restore backup, puts the scope in maintenance,
    deletes the scope (audit rows kept), loads, verifies and ends maintenance. Resumable with resume_id.
    """,
    permission: "backups:admin",
    scope: :org,
    input: Input,
    output: Output,
    http: {:post, "/api/v1/orgs/:org_id/restores"},
    risk: :irreversible,
    confirm: :always,
    sensitive: true,
    sensitive_inputs: [:passphrase],
    maintenance_ok: true,
    toolset: :projects,
    examples: [
      %{
        input: %{
          org_id: B.ids().org,
          backup_id: B.ids().bkp,
          mode: "dry_run",
          scope: "env",
          env_id: B.ids().env
        },
        output: Schemas.example(),
        note: "what a restore of one environment would do"
      },
      %{
        input: %{
          org_id: B.ids().org,
          backup_id: B.ids().bkp,
          mode: "replace",
          scope: "env",
          env_id: B.ids().env
        },
        output: Schemas.example(%{mode: "replace"}),
        note: "replace an environment from last night's backup"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    target = opts[:target]

    with {:ok, scope} <- scope(input, target),
         :ok <-
           Schemas.instance_admin(
             actor,
             target,
             input.mode == "empty" or (scope != nil and scope.kind == :instance)
           ),
         :ok <- confirm_skip(input, scope),
         admin? = Ket.Authz.can?(actor, "instance:admin", %{org_id: target.org_id}),
         {:ok, backup} <- source(target, input, admin?),
         {:ok, row} <-
           Restore.start(
             backup,
             Map.put(params(input, scope), "instance_admin", admin?),
             B.actor(actor),
             target.org_id
           ) do
      {:ok, Schemas.render(row),
       %{
         "mode" => [nil, input.mode],
         "restore_id" => [nil, row.id],
         "backup_id" => [nil, input.backup_id]
       }}
    end
  end

  defp scope(%{scope: nil}, _t), do: {:ok, nil}
  defp scope(input, t), do: B.scope(input, t)

  defp confirm_skip(%{skip_pre_restore: true, mode: "replace"} = input, scope) do
    expected =
      case scope do
        nil -> nil
        %{kind: :instance} -> "instance"
        %{kind: :org} = s -> s.org_id
        %{kind: :project} = s -> s.project_id
        %{kind: :env} = s -> s.env_id
      end

    if expected != nil and input.confirm_scope == expected,
      do: :ok,
      else:
        {:error,
         Ket.Error.new(
           :invalid_input,
           "skip_pre_restore needs scope and confirm_scope set to the scope's id (or instance)"
         )}
  end

  defp confirm_skip(_input, _scope), do: :ok

  defp source(target, %{backup_id: id}, _admin?) when is_binary(id),
    do: Ket.Backups.get(target.org_id, id)

  # the URL is signed with the instance's KET_BACKUP_* credentials: only an instance admin picks the endpoint
  defp source(_target, %{url: url}, admin?) when is_binary(url) do
    endpoint? = Map.has_key?(URI.decode_query(URI.parse(url).query || ""), "endpoint")

    if endpoint? and not admin?,
      do: {:error, Ket.Error.new(:forbidden, "a url with endpoint= needs instance admin")},
      else: {:ok, nil}
  end

  defp source(_target, _input, _admin?),
    do: {:error, Ket.Error.new(:invalid_input, "backup_id or url is required")}

  defp params(input, scope) do
    %{
      "mode" => input.mode,
      "url" => input.url,
      "scope" => scope && B.stringify(scope),
      "passphrase" => input.passphrase,
      "accept_unauthenticated" => input.accept_unauthenticated == true,
      "skip_preverify" => input.skip_preverify == true,
      "skip_pre_restore" => input.skip_pre_restore == true,
      "keep_maintenance" => input.keep_maintenance == true,
      "resume" => input.resume_id != nil,
      "resume_id" => input.resume_id
    }
  end
end

defmodule Ket.Ops.Restores.List do
  @moduledoc "Op `restores.list` (13 §10): the org's restores, newest first."
  alias Ket.Backups.Restore
  alias Ket.Ops.Backups.Schemas, as: B
  alias Ket.Ops.Page
  alias Ket.Ops.Restores.Schemas
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "RestoresListInput",
      type: :object,
      properties: Map.merge(%{org_id: B.org_id()}, Page.input()),
      required: [:org_id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "RestoresListOutput",
      type: :object,
      properties: %{
        restores: %Schema{type: :array, items: Schemas.restore()},
        next: Page.next()
      },
      required: [:restores, :next]
    })
  end

  use Ket.Op,
    name: "restores.list",
    summary: "List restores",
    description: """
    The org's restores (dry runs included), newest first, `limit` per page (pass `next` as `after`): source backup,
    target scope, mode, status (validating, running, verifying, ok, failed, cancelled), the report with per-table
    counts, schema steps, warnings and mismatches, and the pre_restore backup id. Works during maintenance.
    """,
    permission: "backups:read",
    scope: :org,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/orgs/:org_id/restores"},
    risk: :read,
    maintenance_ok: true,
    toolset: :projects,
    examples: [
      %{
        input: %{org_id: B.ids().org},
        output: %{restores: [Schemas.example(%{status: "ok"})], next: nil},
        note: "recent restores"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, {rows, next}} <-
           Restore.list(opts[:target].org_id, input.limit, input.after) do
      {:ok, %{restores: Enum.map(rows, &Schemas.render/1), next: next}}
    end
  end
end

defmodule Ket.Ops.Restores.Get do
  @moduledoc "Op `restores.get` (13 §10): one restore with its report."
  alias Ket.Backups.Restore
  alias Ket.Ops.Backups.Schemas, as: B
  alias Ket.Ops.Restores.Schemas
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "RestoresGetInput",
      type: :object,
      properties: %{
        org_id: B.org_id(),
        restore_id: %Schema{type: :string, description: "`rst_…`"}
      },
      required: [:org_id, :restore_id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "restores.get",
    summary: "Get a restore",
    description: """
    One restore: status, the report (per-table counts backup, kept and target before; schema steps; objects; config
    keys that differ; warnings; mismatches found by the verification; the pre_restore backup to undo it) and the
    error of a failed one. Poll it after restores.create; works during maintenance.
    """,
    permission: "backups:read",
    scope: :org,
    input: Input,
    output: Ket.Ops.Restores.Create.Output,
    http: {:get, "/api/v1/orgs/:org_id/restores/:restore_id"},
    risk: :read,
    maintenance_ok: true,
    toolset: :projects,
    examples: [
      %{
        input: %{org_id: B.ids().org, restore_id: Schemas.rst()},
        output: Schemas.example(%{status: "ok", finished_at: "2026-12-02T09:01:12.000000Z"}),
        note: "a finished dry run"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, row} <- Restore.get(opts[:target].org_id, input.restore_id),
         do: {:ok, Schemas.render(row)}
  end
end

defmodule Ket.Ops.Restores.Cancel do
  @moduledoc "Op `restores.cancel` (13 §10): cancels a queued restore."
  alias Ket.Backups.Restore
  alias Ket.Ops.Backups.Schemas, as: B
  alias Ket.Ops.Restores.Schemas

  use Ket.Op,
    name: "restores.cancel",
    summary: "Cancel a queued restore",
    description: """
    Cancels a restore that has not started writing (status validating). A running restore is refused: stopping it
    halfway would leave the scope half restored; let it finish and restore its pre_restore backup instead.
    """,
    permission: "backups:admin",
    scope: :org,
    input: Ket.Ops.Restores.Get.Input,
    output: Ket.Ops.Restores.Create.Output,
    http: {:post, "/api/v1/orgs/:org_id/restores/:restore_id/cancel"},
    risk: :irreversible,
    confirm: :always,
    maintenance_ok: true,
    toolset: :projects,
    examples: [
      %{
        input: %{org_id: B.ids().org, restore_id: Schemas.rst()},
        output: Schemas.example(%{status: "cancelled"}),
        note: "drop a queued restore"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, row} <- Restore.get(opts[:target].org_id, input.restore_id),
         {:ok, row} <- Restore.cancel(row) do
      {:ok, Schemas.render(row), %{"status" => ["validating", "cancelled"]}}
    end
  end
end

defmodule Ket.Ops.Maintenance.Get do
  @moduledoc "Op `maintenance.get` (13 §8.6, §10): the maintenance state."
  alias Ket.Ops.Backups.Schemas, as: B
  alias Ket.Ops.Restores.Schemas

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "MaintenanceGetInput",
      type: :object,
      properties: %{org_id: B.org_id()},
      required: [:org_id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Restores.Schemas
    OpenApiSpex.schema(Map.put(Schemas.maintenance(), :title, "Maintenance"))
  end

  use Ket.Op,
    name: "maintenance.get",
    summary: "Get the maintenance state",
    description: """
    Whether the instance or environments are in maintenance mode (who set it, why, since when). During instance
    maintenance the public API answers 503 with Retry-After except sign-in, the instance info and Ops that work in
    maintenance; during environment maintenance that environment's keys and Ops answer 503.
    """,
    permission: "backups:read",
    scope: :org,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/orgs/:org_id/maintenance"},
    risk: :read,
    maintenance_ok: true,
    toolset: :projects,
    examples: [
      %{
        input: %{org_id: B.ids().org},
        output: %{instance: nil, envs: %{}, retry_after: 60},
        note: "nothing in maintenance"
      }
    ]

  @impl true
  def run(_actor, _input, _opts), do: {:ok, Schemas.render_maintenance(Ket.Maintenance.state())}
end

defmodule Ket.Ops.Maintenance.Set do
  @moduledoc "Op `maintenance.set` (13 §8.6, §10): turns maintenance of the instance or an environment on or off."
  alias Ket.Ops.Backups.Schemas, as: B
  alias Ket.Ops.Restores.Schemas
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "MaintenanceSetInput",
      type: :object,
      properties: %{
        org_id: B.org_id(),
        scope: %Schema{
          type: :string,
          enum: ["instance", "env"],
          description: "instance needs instance admin; env needs env_id"
        },
        env_id: %Schema{type: :string},
        on: %Schema{type: :boolean},
        reason: %Schema{
          type: :string,
          maxLength: 500,
          description: "shown in the dashboard banner"
        }
      },
      required: [:org_id, :scope, :on],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "maintenance.set",
    summary: "Turn maintenance mode on or off",
    description: """
    Puts the instance or one environment in maintenance mode, or ends it. Instance: every public request but
    sign-in, the instance info and maintenance-safe Ops answers 503 with Retry-After 60 and this node's job queues
    pause (backups keep running). Environment: requests with that environment's keys and its Ops answer 503.
    Restores set and end it themselves.
    """,
    permission: "backups:admin",
    scope: :org,
    input: Input,
    output: Ket.Ops.Maintenance.Get.Output,
    http: {:post, "/api/v1/orgs/:org_id/maintenance"},
    risk: :irreversible,
    confirm: :always,
    sensitive: true,
    maintenance_ok: true,
    toolset: :projects,
    examples: [
      %{
        input: %{
          org_id: B.ids().org,
          scope: "env",
          env_id: B.ids().env,
          on: true,
          reason: "data fix"
        },
        output: %{
          instance: nil,
          envs: %{
            B.ids().env => %{
              "by" => "member:mem_01h455vb4pex5vsknk084sn02q",
              "reason" => "data fix",
              "since" => "2026-12-02T09:00:00.000Z"
            }
          },
          retry_after: 60
        },
        note: "hold one environment while fixing its data"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    target = opts[:target]

    with {:ok, scope} <- scope(input, target),
         :ok <- Schemas.instance_admin(actor, target, scope == :instance),
         {:ok, state} <- Ket.Maintenance.set(scope, input.on, B.actor(actor), input.reason) do
      {:ok, Schemas.render_maintenance(state),
       %{"scope" => [nil, input.scope], "on" => [nil, input.on]}}
    end
  end

  defp scope(%{scope: "instance"}, _t), do: {:ok, :instance}
  defp scope(%{scope: "env", env_id: e}, t) when is_binary(e), do: {:ok, {:env, t.env_id}}

  defp scope(_input, _t),
    do: {:error, Ket.Error.new(:invalid_input, "scope env needs env_id")}
end
