defmodule Ket.Ops.Scripts.Schemas do
  @moduledoc false
  # shared inputs, examples and renders of the scripts.*, script_versions.* and script_deployments.* Ops (03 §18)
  alias Ket.Scripts.Store
  alias OpenApiSpex.Schema

  def project_input(title, extra, required \\ []) do
    %{
      title: title,
      type: :object,
      properties:
        Map.merge(
          %{project_id: %Schema{type: :string, description: "Project id (`prj_...`)"}},
          extra
        ),
      required: [:project_id | required],
      additionalProperties: false
    }
  end

  def env_input(title, extra, required \\ []) do
    %{
      title: title,
      type: :object,
      properties:
        Map.merge(
          %{env_id: %Schema{type: :string, description: "Environment id (`env_...`)"}},
          extra
        ),
      required: [:env_id | required],
      additionalProperties: false
    }
  end

  def script_ref, do: %Schema{type: :string, description: "`scr_` id or slug of the script"}

  @doc false
  # R-19 `resource_key`: the slug of the script an input names (`id` or `script_id`, a `scr_` id or a slug)
  def slug(input, target) do
    ref = Map.get(input, :script_id) || Map.get(input, :id)

    case is_binary(ref) && Store.get_script(target.project_id, ref) do
      {:ok, s} -> s.slug
      _ -> ref
    end
  end

  def track, do: %Schema{type: :string, enum: ["stable", "canary"], description: "default stable"}

  def reason,
    do: %Schema{
      type: :string,
      maxLength: 500,
      description: "why, kept on the deployment and in audit"
    }

  @t "2026-11-20T10:00:00.000000Z"
  def ids,
    do: %{
      prj: "prj_01h455vb4pex5vsknk084sn02q",
      env: "env_01h455vb4pex5vsknk084sn02q",
      scr: "scr_01h455vb4pex5vsknk084sn02q",
      scv: "scv_01h455vb4pex5vsknk084sn02q",
      scv0: "scv_01h455vb4pex5vsknk084sn02r",
      dpl: "dpl_01h455vb4pex5vsknk084sn02q",
      dpl0: "dpl_01h455vb4pex5vsknk084sn02r",
      mem: "mem_01h455vb4pex5vsknk084sn02q"
    }

  def script_example,
    do: %{
      id: ids().scr,
      project_id: ids().prj,
      slug: "welcome-mail",
      name: "Welcome mail",
      description: nil,
      runtime: "js",
      origin: "dashboard",
      created_by: ids().mem,
      created_at: @t,
      updated_at: @t
    }

  def version_example(status \\ "ready"),
    do: %{
      id: ids().scv,
      script_id: ids().scr,
      project_id: ids().prj,
      number: 3,
      status: status,
      api_version: "2026-11",
      compat_date: "2026-11-01",
      bundle_sha256: "9f86d081884c7d659a2feaa0c55ad015a3bf4f1b2b0b822cd15d6c15b0f00a08",
      bundle_bytes: 48_211,
      source_sha256: "60303ae22b998861bce3b28f33eec1be758a213c86c93c076dbe9f558c11c752",
      sourcemap_sha256: "fd61a03af4f77d870fc21e05e7e80678095c92d808cfb3b5c279ee04c74aca13",
      manifest: %{
        hooks: [%{id: "events.trigger:signup", options: %{}}],
        capabilities: %{kv: "write"},
        schedules: []
      },
      deps: %{
        "nanoid" => %{
          "version" => "5.1.6",
          "range" => "^5",
          "entries" => %{"nanoid" => "/nanoid@5.1.6?target=es2024"},
          "files" => %{
            "/nanoid@5.1.6?target=es2024" =>
              "4b2ae1d1d0a87a5f4d0c4c3e0e0d1f0c9a1b2c3d4e5f60718293a4b5c6d7e8f9"
          },
          "types" => nil
        }
      },
      diagnostics: [],
      message: "send the welcome mail on signup",
      git_sha: nil,
      build_ms: 412,
      created_by: ids().mem,
      created_at: @t
    }

  def deployment_example(over \\ %{}),
    do:
      Map.merge(
        %{
          id: ids().dpl,
          env_id: ids().env,
          script_id: ids().scr,
          version_id: ids().scv,
          track: "stable",
          branch: "",
          rollout_bp: 10_000,
          rollout_at: nil,
          status: "active",
          granted_caps: %{kv: "write"},
          auto_rollback: %{},
          previous_id: ids().dpl0,
          reason: nil,
          created_by: ids().mem,
          approved_by: nil,
          created_at: @t,
          ended_at: nil
        },
        over
      )

  # --- renders -----------------------------------------------------------------------------------------------

  def render_script(s),
    do:
      s
      |> Map.take([:id, :project_id, :slug, :name, :description, :runtime, :origin, :created_by])
      |> Map.merge(%{created_at: s.inserted_at, updated_at: s.updated_at})

  def render_version(v) do
    v
    |> Map.take([
      :id,
      :script_id,
      :project_id,
      :number,
      :status,
      :api_version,
      :compat_date,
      :bundle_bytes,
      :manifest,
      :deps,
      :diagnostics,
      :message,
      :git_sha,
      :build_ms,
      :created_by
    ])
    |> Map.merge(%{
      bundle_sha256: hex(v.bundle_sha256),
      source_sha256: hex(v.source_sha256),
      sourcemap_sha256: hex(v.sourcemap_sha256),
      created_at: v.inserted_at
    })
  end

  def render_hook(h), do: Map.take(h, [:hook_id, :durable, :timeout_ms, :priority, :options])

  def render_deployment(d),
    do:
      d
      |> Map.take([
        :id,
        :env_id,
        :script_id,
        :track,
        :branch,
        :rollout_bp,
        :rollout_at,
        :status,
        :granted_caps,
        :auto_rollback,
        :previous_id,
        :reason,
        :created_by,
        :approved_by,
        :ended_at
      ])
      |> Map.merge(%{version_id: d.script_version_id, created_at: d.inserted_at})

  defp hex(nil), do: nil
  defp hex(b), do: Base.encode16(b, case: :lower)
end

defmodule Ket.Ops.Scripts.Script do
  @moduledoc false
  require OpenApiSpex
  alias OpenApiSpex.Schema

  OpenApiSpex.schema(%{
    title: "Script",
    type: :object,
    properties: %{
      id: %Schema{type: :string, description: "`scr_` id"},
      project_id: %Schema{type: :string},
      slug: %Schema{type: :string},
      name: %Schema{type: :string},
      description: %Schema{type: :string, nullable: true},
      runtime: %Schema{type: :string, enum: ["js", "elixir", "external"]},
      origin: %Schema{type: :string, enum: ["dashboard", "cli", "agent", "template", "git"]},
      created_by: %Schema{type: :string},
      created_at: %Schema{type: :string, format: :"date-time"},
      updated_at: %Schema{type: :string, format: :"date-time"},
      live: %Schema{
        type: :array,
        description: "scripts.get only: live deployments per environment",
        items: Ket.Ops.Scripts.Deployment
      }
    }
  })
end

defmodule Ket.Ops.Scripts.Version do
  @moduledoc false
  require OpenApiSpex
  alias OpenApiSpex.Schema

  OpenApiSpex.schema(%{
    title: "ScriptVersion",
    type: :object,
    properties: %{
      id: %Schema{type: :string, description: "`scv_` id"},
      script_id: %Schema{type: :string},
      project_id: %Schema{type: :string},
      number: %Schema{type: :integer, description: "1, 2, 3... per script"},
      status: %Schema{type: :string, enum: ["building", "ready", "failed"]},
      api_version: %Schema{type: :string, description: "script API version, e.g. 2026-11"},
      compat_date: %Schema{
        type: :string,
        description: "workerd compatibility date baked into the version"
      },
      bundle_sha256: %Schema{type: :string, nullable: true},
      bundle_bytes: %Schema{type: :integer, nullable: true},
      source_sha256: %Schema{type: :string, nullable: true},
      sourcemap_sha256: %Schema{type: :string, nullable: true},
      manifest: %Schema{
        type: :object,
        description:
          "{hooks: [{id, options}], capabilities (the capability map, or {all: true} for capabilities(\"all\")), schedules: [{name, cron, tz}], flag_overrides?: [flag keys the script sets per-user overrides of], external?: {integration, path | url, target?, mode, timeout_ms, pii} of an external script}"
      },
      deps: %Schema{
        type: :object,
        description:
          "pinned npm imports: {pkg: {version, range, entries: {specifier: esm path}, files: {esm path: sha256}, types}}"
      },
      diagnostics: %Schema{
        type: :array,
        description:
          "{source: esbuild|tsc|deps|manifest|build, severity, message, file?, line?, column?, hook?, package?}",
        items: %Schema{type: :object}
      },
      message: %Schema{type: :string, nullable: true},
      git_sha: %Schema{type: :string, nullable: true},
      build_ms: %Schema{type: :integer, nullable: true},
      created_by: %Schema{type: :string},
      created_at: %Schema{type: :string, format: :"date-time"},
      hooks: %Schema{
        type: :array,
        description:
          "script_versions.get only: {hook_id, durable, timeout_ms, priority, options}",
        items: %Schema{type: :object}
      }
    }
  })
end

defmodule Ket.Ops.Scripts.Deployment do
  @moduledoc false
  require OpenApiSpex
  alias OpenApiSpex.Schema

  OpenApiSpex.schema(%{
    title: "ScriptDeployment",
    type: :object,
    properties: %{
      id: %Schema{type: :string, description: "`dpl_` id"},
      env_id: %Schema{type: :string},
      script_id: %Schema{type: :string},
      version_id: %Schema{type: :string, description: "`scv_` id"},
      track: %Schema{type: :string, enum: ["stable", "canary"]},
      branch: %Schema{type: :string, description: "'' = the environment's own set"},
      rollout_bp: %Schema{
        type: :integer,
        description: "canary share in basis points (10000 = all)"
      },
      rollout_at: %Schema{
        type: :string,
        format: :"date-time",
        nullable: true,
        description: "when rollout_bp last changed (canary steps); null = created_at"
      },
      status: %Schema{
        type: :string,
        enum: ["active", "paused", "superseded", "rolled_back", "quarantined"]
      },
      granted_caps: %Schema{
        type: :object,
        description:
          "the capabilities approved for this deployment: the manifest's capability map, or {all: true} for capabilities(\"all\") (every capability, current and future)"
      },
      auto_rollback: %Schema{type: :object},
      previous_id: %Schema{
        type: :string,
        nullable: true,
        description: "the deployment this one replaced"
      },
      reason: %Schema{type: :string, nullable: true},
      created_by: %Schema{type: :string},
      approved_by: %Schema{
        type: :string,
        nullable: true,
        description: "who approved a capability escalation"
      },
      created_at: %Schema{type: :string, format: :"date-time"},
      ended_at: %Schema{type: :string, format: :"date-time", nullable: true}
    }
  })
end

defmodule Ket.Ops.Scripts.DeployResult do
  @moduledoc false
  require OpenApiSpex
  alias OpenApiSpex.Schema

  OpenApiSpex.schema(%{
    title: "ScriptDeployResult",
    type: :object,
    properties: %{
      deployment: %Schema{anyOf: [Ket.Ops.Scripts.Deployment], nullable: true},
      deploy_request: %Schema{
        anyOf: [Ket.Ops.Git.DeployRequest],
        nullable: true,
        description:
          "set when the environment requires approval: the deploy waits for a second member"
      },
      ready: %Schema{
        type: :boolean,
        description:
          "true: committed, the handler registry is installed on every node and the version was prewarmed"
      },
      warnings: %Schema{
        type: :array,
        items: %Schema{type: :string},
        description:
          "e.g. the version sets per-user overrides (ctx.user.flags.set) of a flag whose allow_user_overrides is off here: they are stored but ignored"
      },
      forge: Ket.Ops.Git.Schemas.Forge
    }
  })
end
