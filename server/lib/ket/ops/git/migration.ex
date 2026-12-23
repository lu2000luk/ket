defmodule Ket.Ops.GitSource.MigrationOutput do
  @moduledoc false
  # what the git_source.migrate_* and migration_status Ops answer
  require OpenApiSpex
  alias Ket.Git.Object
  alias Ket.Ops.Git.Schemas, as: GitSchemas
  alias Ket.Ops.GitSource.Schemas, as: GS
  alias OpenApiSpex.Schema

  @max_refs 200
  @t "2026-11-20T10:00:00.000000Z"

  OpenApiSpex.schema(%{
    title: "GitSourceMigrationOutput",
    type: :object,
    properties: %{
      migration: %Schema{
        type: :object,
        nullable: true,
        description: "the move, null for a dry run and when the project never moved",
        properties: %{
          id: %Schema{type: :string, description: "`gmg_` id"},
          direction: %Schema{type: :string, enum: ["to_forge", "to_ket"], description: "where to"},
          repository: %Schema{type: :string, description: "the forge's repository"},
          status: %Schema{
            type: :string,
            enum: ["queued", "running", "done", "failed"],
            description:
              "failed: the project works as before, starting again goes on where it stopped"
          },
          steps: %Schema{
            type: :array,
            description: "in order",
            items: %Schema{
              type: :object,
              properties: %{
                key: %Schema{
                  type: :string,
                  enum: ~w(check push default_branch webhook switch protection fetch),
                  description: "which"
                },
                status: %Schema{
                  type: :string,
                  enum: ~w(pending running done skipped warning failed),
                  description: "warning: the forge refused it and the move went on, do it by hand"
                },
                detail: %Schema{type: :string, nullable: true, description: "what came of it"}
              }
            }
          },
          refs_done: %Schema{type: :integer, description: "branches and tags that are there"},
          refs_total: %Schema{type: :integer, description: "of how many"},
          error: %Schema{type: :string, nullable: true, description: "why it failed"},
          created_by: %Schema{type: :string, description: "who started it"},
          created_at: %Schema{type: :string, format: :"date-time", description: "when"},
          finished_at: %Schema{
            type: :string,
            format: :"date-time",
            nullable: true,
            description: "when it ended"
          }
        }
      },
      plan: %Schema{
        type: :object,
        nullable: true,
        description: "of a dry run: what the move would do",
        properties: %{
          repository: %Schema{type: :string, description: "the forge's repository"},
          refs: %Schema{
            type: :array,
            description: "branches and tags, at most #{@max_refs}",
            items: %Schema{
              type: :object,
              properties: %{
                ref: %Schema{type: :string, description: "branch in Ket, or `refs/tags/<tag>`"},
                forge: %Schema{
                  type: :string,
                  nullable: true,
                  description: "its name on the forge"
                },
                sha: %Schema{type: :string, description: "commit, the same on both sides"},
                status: %Schema{
                  type: :string,
                  enum: ["create", "update", "same", "unmapped"],
                  description:
                    "on the side the move goes to; unmapped: branch_map has no place for it"
                }
              }
            }
          },
          refs_total: %Schema{type: :integer, description: "how many there are"},
          objects: %Schema{
            type: :integer,
            nullable: true,
            description: "git objects to send, null when the forge sends them"
          },
          branch_map: GS.branch_map(),
          aside: %Schema{
            type: :object,
            nullable: true,
            description:
              "force_into_empty_branches: the branch whose first commit makes room, and the one it moves to",
            properties: %{from: %Schema{type: :string}, to: %Schema{type: :string}}
          },
          protection: %Schema{
            type: :array,
            description: "rules worth setting on the forge, set only with apply_protection",
            items: %Schema{
              type: :object,
              properties: %{
                env: %Schema{type: :string, description: "environment slug"},
                branch: %Schema{type: :string, description: "its branch on the forge"},
                review: %Schema{
                  type: :boolean,
                  description:
                    "changes only through an approved pull request (the environment requires approvals), besides no " <>
                      "force pushes and no deletion"
                }
              }
            }
          },
          blockers: %Schema{
            type: :array,
            description: "what keeps the move from starting, empty when nothing does",
            items: %Schema{
              type: :object,
              properties: %{
                reason: %Schema{
                  type: :string,
                  enum:
                    ~w(pending_deploy_requests unmapped_branch not_empty first_commit mirror_taken),
                  description:
                    "machine-readable; `first_commit`: `force_into_empty_branches` moves it aside"
                },
                message: %Schema{type: :string, description: "what it is and how to fix it"}
              }
            }
          }
        }
      }
    }
  })

  def example(status \\ "running") do
    done? = status == "done"
    state = fn before -> if done? or before, do: "done", else: "pending" end

    %{
      migration: %{
        id: "gmg_01h455vb4pex5vsknk084sn02q",
        direction: "to_forge",
        repository: "acme/app",
        status: status,
        steps: [
          %{key: "check", status: "done", detail: nil},
          %{key: "push", status: if(done?, do: "done", else: "running"), detail: nil},
          %{key: "default_branch", status: state.(false), detail: nil},
          %{key: "webhook", status: state.(false), detail: nil},
          %{key: "switch", status: state.(false), detail: nil}
        ],
        refs_done: if(done?, do: 6, else: 4),
        refs_total: 6,
        error: nil,
        created_by: GitSchemas.ids().mem,
        created_at: @t,
        finished_at: if(done?, do: @t)
      },
      plan: nil
    }
  end

  def plan_example,
    do: %{
      migration: nil,
      plan: %{
        repository: "acme/app",
        refs: [
          %{ref: "main", forge: "main", sha: GitSchemas.sha(), status: "create"},
          %{
            ref: "env/production",
            forge: "env/production",
            sha: GitSchemas.sha(),
            status: "create"
          }
        ],
        refs_total: 2,
        objects: 412,
        branch_map: [%{forge: "env/*", env: "$1"}, %{forge: "*", local: "$1"}],
        aside: nil,
        protection: [%{env: "production", branch: "env/production", review: true}],
        blockers: []
      }
    }

  def render(nil), do: %{migration: nil, plan: nil}

  def render(m) do
    %{
      migration:
        m
        |> Map.take([
          :id,
          :repository,
          :refs_done,
          :refs_total,
          :error,
          :created_by,
          :finished_at
        ])
        |> Map.merge(%{
          direction: to_string(m.direction),
          status: to_string(m.status),
          steps:
            for(s <- m.steps, do: %{key: s["key"], status: s["status"], detail: s["detail"]}),
          created_at: m.inserted_at
        }),
      plan: nil
    }
  end

  def render_plan(sv) do
    %{
      migration: nil,
      plan: %{
        repository: sv.ctx.source.repository,
        refs:
          for(
            r <- Enum.take(sv.refs, @max_refs),
            do: %{ref: GS.branch(r.ref), forge: r.forge, sha: Object.hex(r.sha), status: r.status}
          ),
        refs_total: length(sv.refs),
        objects: sv.objects,
        branch_map: sv.ctx.source.branch_map,
        aside: sv.aside && Map.take(sv.aside, [:from, :to]),
        protection: sv.protection,
        blockers: sv.blockers
      }
    }
  end
end

defmodule Ket.Ops.GitSource.Migrate do
  @moduledoc false
  # git_source.migrate_to_forge and git_source.migrate_to_ket: the look at the forge in `prepare/3`, the row and its
  # job in `run/3`
  alias Ket.Actor
  alias Ket.GitSource.Migration
  alias Ket.Ops.GitSource.MigrationOutput

  def prepare(actor, input, opts, direction, params) do
    with {:ok, sv} <- look(actor, input, opts[:target], direction, params),
         do: {:ok, Keyword.put(opts, :survey, sv)}
  end

  defp look(_actor, input, t, direction, params) do
    with {:ok, sv} <- Migration.survey(t, direction, params) do
      if input.dry_run != true and sv.blockers != [],
        do: {:error, Migration.refused(sv.blockers)},
        else: {:ok, sv}
    end
  end

  def run(%Actor{} = actor, input, opts, direction, params) do
    t = opts[:target]

    with {:ok, sv} <-
           if(opts[:survey],
             do: {:ok, opts[:survey]},
             else: look(actor, input, t, direction, params)
           ) do
      if input.dry_run == true,
        do: {:ok, MigrationOutput.render_plan(sv), :unchanged},
        else: start(actor, t, direction, params, sv.ctx.source)
    end
  end

  defp start(actor, t, direction, params, source) do
    with {:ok, m} <- Migration.start(actor, t, direction, params, source.repository) do
      {:ok, MigrationOutput.render(m),
       %{
         migration_id: [nil, m.id],
         direction: [nil, to_string(direction)],
         repository: [nil, m.repository]
       }}
    end
  end
end

defmodule Ket.Ops.GitSource.MigrateToForge do
  @moduledoc "Op `git_source.migrate_to_forge` (14 §7.6, §9)."
  alias Ket.Ops.GitSource.{Migrate, MigrationOutput}
  alias Ket.Ops.GitSource.Schemas, as: GS
  alias Ket.Ops.Scripts.Schemas
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(
      Schemas.project_input("GitSourceMigrateToForgeInput", %{
        integration: %Schema{
          type: :string,
          maxLength: 200,
          description:
            "the forge install (`int_` id or name) visible from the project; default: the git source's"
        },
        repository: %Schema{
          type: :string,
          maxLength: 300,
          description: "owner/name of an empty repository there; default: the git source's"
        },
        branch_map: GS.branch_map(),
        force_into_empty_branches: %Schema{
          type: :boolean,
          description:
            "also take a repository whose only commit is its first one (a README made with it): that commit moves to " <>
              "a branch of its own, before-ket"
        },
        apply_protection: %Schema{
          type: :boolean,
          description:
            "set the plan's protection rules on the forge afterwards (default false; needs administration rights there)"
        },
        dry_run: %Schema{
          type: :boolean,
          description: "only answer the plan: refs, objects, rules and what is in the way"
        }
      })
    )
  end

  use Ket.Op,
    name: "git_source.migrate_to_forge",
    summary: "Move the project's repository to a forge",
    description: """
    Moves the project's scripts repository from Ket to an empty repository on a forge, whole history included: every
    branch and tag is pushed with the same commit ids, the default branch and a webhook are set, then the forge is the
    primary (as git_source.update makes it). Nothing deploys again. Commits, branches and deploys from Ket wait with
    423 migrating meanwhile; rollbacks work and go along. Runs as a job: git_source.migration_status shows it, a failed
    one leaves the project as it was and can be started again. Refused while deploy requests are pending or the
    repository holds commits Ket does not have. Start with dry_run. Needs scripts:deploy on every environment and
    integrations:write. A linked remote of that repository hands over its branch map.
    """,
    permission: "scripts:deploy",
    scope: :project,
    input: Input,
    output: MigrationOutput,
    http: {:post, "/api/v1/projects/:project_id/git/source/migrate-to-forge"},
    risk: :egress,
    confirm: :always,
    dry_run: true,
    long_running: true,
    toolset: :scripts,
    examples: [
      %{
        input: %{
          project_id: Schemas.ids().prj,
          integration: "github",
          repository: "acme/app",
          dry_run: true
        },
        output: MigrationOutput.plan_example(),
        note: "what would move"
      },
      %{
        input: %{project_id: Schemas.ids().prj, integration: "github", repository: "acme/app"},
        output: MigrationOutput.example(),
        note: "move it"
      }
    ]

  @impl true
  def prepare(actor, input, opts) do
    with :ok <- GS.allowed(actor, opts[:target], "integrations:write"),
         do: Migrate.prepare(actor, input, opts, :to_forge, params(input))
  end

  @impl true
  def run(actor, input, opts) do
    with :ok <- GS.allowed(actor, opts[:target], "integrations:write"),
         do: Migrate.run(actor, input, opts, :to_forge, params(input))
  end

  defp params(input) do
    input
    |> Ket.Op.params()
    |> Map.drop([:project_id, :dry_run])
    |> Jason.encode!()
    |> Jason.decode!()
  end
end

defmodule Ket.Ops.GitSource.MigrateToKet do
  @moduledoc "Op `git_source.migrate_to_ket` (14 §7.6, §9)."
  alias Ket.{Actor, Authz, Error, Tenancy}
  alias Ket.Ops.GitSource.{Migrate, MigrationOutput}
  alias Ket.Ops.GitSource.Schemas, as: GS
  alias Ket.Ops.Scripts.Schemas
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(
      Schemas.project_input("GitSourceMigrateToKetInput", %{
        keep_as_mirror: %Schema{
          type: :boolean,
          description:
            "link the forge's repository as a remote: what is pushed there later shows on read-only branches " <>
              "mirror/<branch> and never deploys (default false)"
        },
        mirror_secret: %Schema{
          type: :string,
          maxLength: 64,
          description:
            "with keep_as_mirror: name of the project secret with a token that may read the repository (needs " <>
              "secrets:reveal; none: a public repository)"
        },
        dry_run: %Schema{type: :boolean, description: "only answer the plan"}
      })
    )
  end

  use Ket.Op,
    name: "git_source.migrate_to_ket",
    summary: "Move the project's repository back to Ket",
    description: """
    Makes Ket's repository the primary one again after a last full look at the forge, so nothing pushed there is lost;
    commit ids stay and nothing deploys again. The forge's repository is left as it is. Its pull requests are closed in
    Ket, not there. Runs as a job (git_source.migration_status); writes from Ket wait with 423 migrating meanwhile.
    Refused while deploy requests are pending. When the forge is gone, git_source.update with mode ket goes back
    without the last look. Needs scripts:deploy on every environment.
    """,
    permission: "scripts:deploy",
    scope: :project,
    input: Input,
    output: MigrationOutput,
    http: {:post, "/api/v1/projects/:project_id/git/source/migrate-to-ket"},
    risk: :egress,
    confirm: :always,
    dry_run: true,
    long_running: true,
    toolset: :scripts,
    examples: [
      %{
        input: %{project_id: Schemas.ids().prj},
        output:
          put_in(MigrationOutput.example(), [:migration, :direction], "to_ket")
          |> put_in([:migration, :steps], [
            %{key: "check", status: "done", detail: nil},
            %{key: "fetch", status: "running", detail: nil},
            %{key: "switch", status: "pending", detail: nil}
          ]),
        note: "back to Ket"
      }
    ]

  @impl true
  def prepare(actor, input, opts) do
    with :ok <- allowed(actor, input, opts[:target]),
         do: Migrate.prepare(actor, input, opts, :to_ket, params(input))
  end

  @impl true
  def run(actor, input, opts) do
    with :ok <- allowed(actor, input, opts[:target]),
         do: Migrate.run(actor, input, opts, :to_ket, params(input))
  end

  # as git_remotes.create: the link sends the secret's value to the forge
  defp allowed(actor, input, t) do
    revealed? = fn ->
      not Actor.model?(actor) and
        Enum.all?(
          Tenancy.list_environments(t.project_id),
          &Authz.can?(actor, "secrets:reveal", Map.merge(t, %{env_id: &1.id, env: &1}))
        )
    end

    with :ok <- GS.allowed(actor, t, nil) do
      if input.mirror_secret == nil or revealed?.(),
        do: :ok,
        else:
          {:error,
           Error.new(
             :forbidden,
             "sending secret #{input.mirror_secret} to the forge needs secrets:reveal",
             %{
               permission: "secrets:reveal"
             }
           )}
    end
  end

  defp params(input),
    do: %{
      "keep_as_mirror" => input.keep_as_mirror == true,
      "mirror_secret" => input.mirror_secret
    }
end

defmodule Ket.Ops.GitSource.MigrationStatus do
  @moduledoc "Op `git_source.migration_status` (14 §7.6, §9)."
  alias Ket.GitSource.Migration
  alias Ket.Ops.GitSource.MigrationOutput
  alias Ket.Ops.Scripts.Schemas

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    OpenApiSpex.schema(Schemas.project_input("GitSourceMigrationStatusInput", %{}))
  end

  use Ket.Op,
    name: "git_source.migration_status",
    summary: "Show the last move between Ket and a forge",
    description: """
    How far the project's last move between Ket's repository and a forge is (git_source.migrate_to_forge,
    git_source.migrate_to_ket): each step with what came of it, how many branches and tags are there, and why it failed.
    `migration` is null when the project never moved.
    """,
    permission: "scripts:read",
    scope: :project,
    input: Input,
    output: MigrationOutput,
    http: {:get, "/api/v1/projects/:project_id/git/source/migration"},
    risk: :read,
    toolset: :scripts,
    examples: [
      %{
        input: %{project_id: Schemas.ids().prj},
        output: MigrationOutput.example("done"),
        note: "a finished move"
      }
    ]

  @impl true
  def run(_actor, _input, opts),
    do: {:ok, MigrationOutput.render(Migration.latest(opts[:target].project_id))}
end
