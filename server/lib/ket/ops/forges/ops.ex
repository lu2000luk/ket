defmodule Ket.Ops.Forges.Repos do
  @moduledoc "Op `forges.repos` (14 §4.2)."
  alias Ket.Forges
  alias Ket.Ops.Forges.Schemas, as: FS
  alias Ket.Ops.Integrations.Schemas
  alias Ket.Ops.Page
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "ForgesReposInput",
      type: :object,
      properties:
        Schemas.scope_properties()
        |> Map.merge(Page.search_input("full name"))
        |> Map.put(:id, Schemas.id()),
      required: [:org_id, :id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "ForgesReposOutput",
      type: :object,
      properties: %{
        repos: %Schema{
          type: :array,
          items: %Schema{
            type: :object,
            properties: %{
              full_name: %Schema{type: :string, description: "pass as a source's repository"},
              default_branch: %Schema{type: :string, nullable: true},
              private: %Schema{type: :boolean},
              url: %Schema{type: :string, nullable: true}
            }
          }
        },
        next: Page.next()
      }
    })
  end

  use Ket.Op,
    name: "forges.repos",
    summary: "List the repositories a forge install reaches",
    description: """
    The repositories the forge install (github, gitlab, bitbucket, bitbucket_dc, gitea, forgejo) can read with its
    credentials: the GitHub App installation's repositories or the token's, GitLab projects the token is a member
    of, a Bitbucket workspace's or Data Center server's repositories. q filters by full name; paged with
    limit/after (at most 1000 repositories are listed from the forge). Use full_name as the repository of
    release_sources.update or artifact_sources.update.
    """,
    permission: "integrations:read",
    scope: :org,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/orgs/:org_id/integrations/:id/repos"},
    risk: :read,
    toolset: :integrations,
    examples: [
      %{
        input: %{org_id: FS.ids().org_id, id: "github", q: "web"},
        output: %{
          repos: [
            %{
              full_name: "acme/web",
              default_branch: "main",
              private: true,
              url: "https://github.com/acme/web"
            }
          ],
          next: nil
        },
        note: "find a repository"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, repos} <- Forges.repos(opts[:target], input.id, q: Map.get(input, :q)) do
      {page, next} = FS.page(repos, & &1.full_name, input)
      {:ok, %{repos: page, next: next}}
    end
  end
end

defmodule Ket.Ops.Forges.Branches do
  @moduledoc "Op `forges.branches` (14 §4.2)."
  alias Ket.Forges
  alias Ket.Ops.Forges.Schemas, as: FS
  alias Ket.Ops.Integrations.Schemas
  alias Ket.Ops.Page
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "ForgesBranchesInput",
      type: :object,
      properties:
        Schemas.scope_properties()
        |> Map.merge(Page.input())
        |> Map.merge(%{
          id: Schemas.id(),
          repository: %Schema{
            type: :string,
            maxLength: 300,
            description: "owner/name from forges.repos"
          }
        }),
      required: [:org_id, :id, :repository],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "ForgesBranchesOutput",
      type: :object,
      properties: %{
        branches: %Schema{
          type: :array,
          items: %Schema{
            type: :object,
            properties: %{
              name: %Schema{type: :string},
              sha: %Schema{type: :string, nullable: true, description: "the head commit"},
              protected: %Schema{type: :boolean}
            }
          }
        },
        next: Page.next()
      }
    })
  end

  use Ket.Op,
    name: "forges.branches",
    summary: "List the branches of a forge repository",
    description: """
    The branches of a repository on a forge install, with their head commit and whether the forge protects them.
    Paged with limit/after (at most 1000 branches are listed from the forge).
    """,
    permission: "integrations:read",
    scope: :org,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/orgs/:org_id/integrations/:id/branches"},
    risk: :read,
    toolset: :integrations,
    examples: [
      %{
        input: %{org_id: FS.ids().org_id, id: "github", repository: "acme/web"},
        output: %{
          branches: [
            %{name: "main", sha: "6dcb09b5b57875f334f61aebed695e2e4193db5e", protected: true}
          ],
          next: nil
        },
        note: "branches of a repository"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, list} <- Forges.branches(opts[:target], input.id, input.repository) do
      {page, next} = FS.page(list, & &1.name, input)
      {:ok, %{branches: page, next: next}}
    end
  end
end

defmodule Ket.Ops.Forges.PreviewRules do
  @moduledoc "Op `forges.preview_rules` (14 §6.4)."
  alias Ket.Forges
  alias Ket.Ops.Forges.Schemas, as: FS
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "ForgesPreviewRulesInput",
      type: :object,
      properties:
        FS.source_input(
          "Artifact source settings to try (rules, caps, allow_external) over the stored ones."
        ),
      required: [:project_id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "ForgesPreviewRulesOutput",
      type: :object,
      properties: %{
        files: %Schema{
          type: :array,
          items: %Schema{
            type: :object,
            properties: %{
              key: %Schema{type: :string},
              source: %Schema{type: :string, enum: ["release_asset", "ci_artifact", "download"]},
              name: %Schema{type: :string},
              size: %Schema{type: :integer, nullable: true},
              type: %Schema{
                type: :string,
                description: "debug artifact type, or auto (decided per file)"
              },
              release: %Schema{type: :string, nullable: true},
              dist: %Schema{type: :string, nullable: true},
              unzip: %Schema{type: :boolean},
              rule: %Schema{type: :integer, description: "index of the matching rule"},
              status: %Schema{type: :string, enum: ["fetch", "expired", "too_large"]}
            }
          }
        }
      }
    })
  end

  use Ket.Op,
    name: "forges.preview_rules",
    summary: "Dry-run artifact source rules",
    description: """
    Shows which files artifact source rules would fetch now, without fetching: release assets of the last 5
    releases, recent successful CI artifacts and Bitbucket Downloads matched by the first matching rule, with the
    debug artifact type, the Ket release the file attaches to, and status fetch, expired (the forge deleted it) or
    too_large (over the type's size cap). integration, repository and config overlay the project's stored artifact
    source, so rules can be tried before artifact_sources.update saves them.
    """,
    permission: "integrations:read",
    scope: :project,
    input: Input,
    output: Output,
    http: {:post, "/api/v1/projects/:project_id/artifact-source/preview"},
    risk: :read,
    toolset: :crashes,
    examples: [
      %{
        input: %{
          project_id: FS.ids().project_id,
          integration: "github",
          repository: "acme/web",
          config: %{
            "rules" => [
              %{
                "source" => "release_asset",
                "match" => %{"name_glob" => "*.map"},
                "type" => "sourcemap"
              }
            ]
          }
        },
        output: %{
          files: [
            %{
              key: "asset:101:2001",
              source: "release_asset",
              name: "app.js.map",
              size: 81_920,
              type: "sourcemap",
              release: "v1.4.3",
              dist: nil,
              unzip: false,
              rule: 0,
              status: "fetch"
            }
          ]
        },
        note: "try a rule"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, files} <- Forges.preview_rules(opts[:target], FS.given(input)),
         do: {:ok, %{files: files}}
  end
end

defmodule Ket.Ops.Integrations.GithubAppManifest do
  @moduledoc "Op `integrations.github_app_manifest` (14 §4.1)."
  alias Ket.Forges.GitHubApp
  alias Ket.Ops.Integrations.Schemas
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "IntegrationsGithubAppManifestInput",
      type: :object,
      properties:
        Schemas.scope_properties()
        |> Map.merge(%{
          id: Schemas.id(),
          redirect_url: %Schema{
            type: :string,
            maxLength: 2048,
            description: "where GitHub sends the owner back with ?code= and ?state="
          },
          owner: %Schema{
            type: :string,
            maxLength: 100,
            description: "create the App in this GitHub org"
          },
          public: %Schema{
            type: :boolean,
            description: "whether other accounts may install the App (false)"
          }
        }),
      required: [:org_id, :id, :redirect_url],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "IntegrationsGithubAppManifestOutput",
      type: :object,
      properties: %{
        url: %Schema{
          type: :string,
          description: "GitHub's new-App page to post the manifest form to"
        },
        manifest: %Schema{
          type: :object,
          additionalProperties: true,
          description: "the form field `manifest`"
        },
        state: %Schema{
          type: :string,
          description: "signed, valid 1 h; pass it to integrations.github_app_complete"
        },
        integration_id: %Schema{type: :string}
      }
    })
  end

  use Ket.Op,
    name: "integrations.github_app_manifest",
    summary: "Start creating a GitHub App for a github install",
    description: """
    The GitHub App manifest flow, step 1: the manifest (name, the install's inbound endpoint as webhook URL, the
    permissions contents, metadata, pull requests, checks, statuses, actions and deployments, and the events Ket
    uses) and the GitHub page to post it to (github.com, a GitHub org with owner, or the GHES host of base_url).
    Post a form with field manifest there; GitHub creates the App and redirects to redirect_url with code and
    state for integrations.github_app_complete.
    """,
    permission: "integrations:admin",
    scope: :org,
    input: Input,
    output: Output,
    http: {:post, "/api/v1/orgs/:org_id/integrations/:id/github-app/manifest"},
    risk: :read,
    toolset: :integrations,
    examples: [
      %{
        input: %{
          org_id: Schemas.ids().org_id,
          id: "github",
          redirect_url: "https://ket.example.com/settings/integrations/github"
        },
        output: %{
          url: "https://github.com/settings/apps/new?state=SFMyNTY",
          manifest: %{
            "name" => "Ket (ket.example.com)",
            "redirect_url" => "https://ket.example.com/settings/integrations/github",
            "public" => false
          },
          state: "SFMyNTY",
          integration_id: Schemas.ids().id
        },
        note: "create the App"
      }
    ]

  @impl true
  def run(_actor, input, opts),
    do:
      GitHubApp.manifest(
        opts[:target],
        input.id,
        Map.take(input, [:redirect_url, :owner, :public])
      )
end

defmodule Ket.Ops.Integrations.GithubAppComplete do
  @moduledoc "Op `integrations.github_app_complete` (14 §4.1)."
  alias Ket.Forges.GitHubApp
  alias Ket.Ops.Integrations.Schemas
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "IntegrationsGithubAppCompleteInput",
      type: :object,
      properties:
        Schemas.scope_properties()
        |> Map.merge(%{
          state: %Schema{
            type: :string,
            maxLength: 4096,
            description: "from integrations.github_app_manifest"
          },
          code: %Schema{type: :string, maxLength: 200, description: "GitHub's ?code= (valid 1 h)"}
        }),
      required: [:org_id, :state, :code],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "IntegrationsGithubAppCompleteOutput",
      type: :object,
      properties: %{
        integration_id: %Schema{type: :string},
        app_id: %Schema{type: :string},
        app_slug: %Schema{type: :string},
        install_url: %Schema{type: :string, description: "install the App on repositories here"}
      }
    })
  end

  use Ket.Op,
    name: "integrations.github_app_complete",
    summary: "Finish creating a GitHub App for a github install",
    description: """
    The GitHub App manifest flow, step 2: exchanges GitHub's code (with the state of
    integrations.github_app_manifest) for the new App's id, client id and secret, private key and webhook secret.
    The keys go to the install's vault credentials (never returned), the webhook secret becomes its inbound
    endpoint's secret and the install switches to auth app. Then open install_url to install the App on
    repositories; the installation webhook records the installation id.
    """,
    permission: "integrations:admin",
    scope: :org,
    input: Input,
    output: Output,
    http: {:post, "/api/v1/orgs/:org_id/integrations/github-app/complete"},
    risk: :egress,
    sensitive_inputs: [:state, :code],
    toolset: :integrations,
    examples: [
      %{
        input: %{org_id: Schemas.ids().org_id, state: "SFMyNTY", code: "a1b2c3"},
        output: %{
          integration_id: Schemas.ids().id,
          app_id: "123456",
          app_slug: "ket-ket-example-com",
          install_url: "https://github.com/apps/ket-ket-example-com/installations/new"
        },
        note: "after GitHub's redirect"
      }
    ]

  @impl true
  # GitHub's code is single use: the exchange runs once, outside the write transaction
  def prepare(_actor, input, opts) do
    with {:ok, r} <- GitHubApp.complete(opts[:target], input.state, input.code),
         do: {:ok, Keyword.put(opts, :github_app, r)}
  end

  @impl true
  def run(_actor, input, opts) do
    r =
      case opts[:github_app] do
        nil -> GitHubApp.complete(opts[:target], input.state, input.code)
        r -> {:ok, r}
      end

    with {:ok, r} <- r,
         do: {:ok, r, %{credentials: [nil, "(github app keys)"], app_id: [nil, r.app_id]}}
  end
end

defmodule Ket.Ops.Releases.Commits do
  @moduledoc "Op `releases.commits` (14 §5.3)."
  alias Ket.Forges.Releases
  alias Ket.Ops.Forges.Schemas, as: FS
  alias Ket.Ops.Page
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "ReleasesCommitsInput",
      type: :object,
      properties:
        Map.merge(Page.input(), %{
          project_id: FS.project_id(),
          version: %Schema{type: :string, maxLength: 200, description: "the release version"}
        }),
      required: [:project_id, :version],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "ReleasesCommitsOutput",
      type: :object,
      properties: %{
        commits: %Schema{
          type: :array,
          items: %Schema{
            type: :object,
            properties: %{
              sha: %Schema{type: :string},
              parent_sha: %Schema{type: :string, nullable: true},
              author_name: %Schema{type: :string, nullable: true},
              author_email: %Schema{type: :string, nullable: true},
              authored_at: %Schema{type: :string, format: :"date-time", nullable: true},
              message: %Schema{
                type: :string,
                nullable: true,
                description: "first 1000 characters"
              },
              url: %Schema{type: :string, nullable: true},
              files: %Schema{
                type: :array,
                items: %Schema{type: :string},
                description: "paths touched (≤ 300)"
              }
            }
          }
        },
        truncated: %Schema{type: :boolean, description: "the compare had more than 1000 commits"},
        next: Page.next()
      }
    })
  end

  use Ket.Op,
    name: "releases.commits",
    summary: "List the commits of a release",
    description: """
    The commits a forge release brought (the compare between the previous forge release's commit and this one),
    newest first, with author, message, link and the paths each touched. Recorded by the project's release source
    when it imports the release; empty for releases from SDKs, releases.create or the first forge release.
    truncated is true past 1000 commits. Paged with limit/after. Crash issues rank these as suspect commits.
    """,
    permission: "releases:read",
    scope: :project,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/projects/:project_id/release-commits"},
    risk: :read,
    toolset: :crashes,
    examples: [
      %{
        input: %{project_id: FS.ids().project_id, version: "web@1.4.3", limit: 1},
        output: %{
          commits: [
            %{
              sha: "6dcb09b5b57875f334f61aebed695e2e4193db5e",
              parent_sha: "7638417db6d59f3c431d3e1f261cc637155684cd",
              author_name: "Ada",
              author_email: "ada@example.com",
              authored_at: "2026-11-20T09:00:00.000000Z",
              message: "Fix checkout total",
              url: "https://github.com/acme/web/commit/6dcb09b5b57875f334f61aebed695e2e4193db5e",
              files: ["src/checkout.ts"]
            }
          ],
          truncated: false,
          next: "0"
        },
        note: "the newest commit of a release"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    limit = Map.get(input, :limit) || 50

    with {:ok, r, rows, next} <-
           Releases.commits(
             opts[:target].project_id,
             input.version,
             limit,
             Map.get(input, :after)
           ) do
      commits =
        Enum.map(
          rows,
          &Map.take(&1, [
            :sha,
            :parent_sha,
            :author_name,
            :author_email,
            :authored_at,
            :message,
            :url,
            :files
          ])
        )

      {:ok, %{commits: commits, truncated: r.commits_truncated == true, next: next}}
    end
  end
end

for {type, mod, perm, title, cfg, ex_cfg, ex_stats} <- [
      {:release, ReleaseSources, "releases",
       "release source (14 §5): forge releases or tags become Ket releases, deployments become deploy markers",
       "Settings: from (releases | tags; Bitbucket tags only), tag_filter (glob, default *), version_template " <>
         "(default {tag}; {tag}, {tag_without_v}, {version}), templates ([{match, template}], first matching glob " <>
         "wins), include_prereleases (true), drafts (false), environment_map (forge environment or branch → Ket " <>
         "env slug), path_map (stack path prefix → repository path prefix).",
       %{
         "version_template" => "web@{tag_without_v}",
         "environment_map" => %{"production" => "prod"}
       }, %{"imported" => 3, "updated" => 0, "skipped" => 1}},
      {:artifact, ArtifactSources, "artifacts",
       "artifact source (14 §6): release assets, CI artifacts and Bitbucket Downloads become debug artifacts",
       "Settings: rules (≤ 20, first match wins: source release_asset | ci_artifact | download, match " <>
         "{name_glob, workflow, job, branch, path}, type bundle | sourcemap | dsym | proguard | breakpad | elf | pdb | macho | " <>
         "pe | wasm | auto, release and dist templates ({release}, {tag}, {branch}, {sha}), unzip), per_run_bytes " <>
         "(5 GiB), per_day_bytes (20 GiB), allow_external (GitLab release links off the GitLab host).",
       %{
         "rules" => [
           %{
             "source" => "ci_artifact",
             "match" => %{"workflow" => "build.yml", "name_glob" => "dsyms*"},
             "type" => "dsym",
             "unzip" => true
           }
         ]
       }, %{"queued" => 2, "warnings" => []}}
    ] do
  name = "#{type}_sources"
  path = "/api/v1/projects/:project_id/#{type}-source"
  camel = Macro.camelize(name)

  defmodule Module.concat([Ket.Ops, mod, Get]) do
    @moduledoc "Op `#{name}.get` (14 §5–§6)."
    alias Ket.Forges
    alias Ket.Ops.Forges.Schemas, as: FS

    defmodule Input do
      @moduledoc false
      require OpenApiSpex

      OpenApiSpex.schema(%{
        title: "#{camel}GetInput",
        type: :object,
        properties: %{project_id: FS.project_id()},
        required: [:project_id],
        additionalProperties: false
      })
    end

    defmodule Output do
      @moduledoc false
      require OpenApiSpex

      OpenApiSpex.schema(%{
        title: "#{camel}GetOutput",
        type: :object,
        properties: %{source: FS.source_view()}
      })
    end

    use Ket.Op,
      name: "#{name}.get",
      summary: "Read the project's #{type} source",
      description: """
      The project's #{title}: the forge install and repository, settings, whether it is enabled, the status, error
      and counts of the last sync and when the next poll is due. source is null when none is set.
      """,
      permission: "#{perm}:read",
      scope: :project,
      input: Input,
      output: Output,
      http: {:get, path},
      risk: :read,
      toolset: :crashes,
      examples: [
        %{
          input: %{project_id: FS.ids().project_id},
          output: %{source: FS.example(to_string(type), ex_cfg, ex_stats)},
          note: "the #{type} source"
        }
      ]

    @type_atom type
    @impl true
    def run(_actor, _input, opts),
      do: {:ok, %{source: FS.view(Forges.source(opts[:target].project_id, @type_atom))}}
  end

  defmodule Module.concat([Ket.Ops, mod, Update]) do
    @moduledoc "Op `#{name}.update` (14 §5–§6)."
    alias Ket.Forges
    alias Ket.Ops.Forges.Schemas, as: FS
    alias Ket.Ops.Integrations.Schemas

    defmodule Input do
      @moduledoc false
      require OpenApiSpex

      OpenApiSpex.schema(%{
        title: "#{camel}UpdateInput",
        type: :object,
        properties: FS.source_input(cfg),
        required: [:project_id],
        additionalProperties: false
      })
    end

    defmodule Output do
      @moduledoc false
      require OpenApiSpex

      OpenApiSpex.schema(%{
        title: "#{camel}UpdateOutput",
        type: :object,
        properties: %{source: FS.source_view()}
      })
    end

    use Ket.Op,
      name: "#{name}.update",
      summary: "Set the project's #{type} source",
      description: """
      Creates or changes the project's #{title}. #{cfg} A new source, or one pointed at another install or
      repository, syncs at once (its cursor starts over); after that the poll runs every 5 minutes (Bitbucket 10)
      and forge webhooks to the install's inbound endpoint apply changes as they happen.
      """,
      permission: "#{perm}:write",
      scope: :project,
      input: Input,
      output: Output,
      http: {:put, path},
      risk: :write,
      toolset: :crashes,
      idempotent: true,
      examples: [
        %{
          input: %{
            project_id: FS.ids().project_id,
            integration: "github",
            repository: "acme/web",
            config: ex_cfg
          },
          output: %{source: FS.example(to_string(type), ex_cfg, ex_stats)},
          note: "point the project at a repository"
        }
      ]

    @type_atom type
    @impl true
    def run(actor, input, opts) do
      with {:ok, s, changes} <-
             Forges.put_source(
               opts[:target],
               @type_atom,
               FS.given(input),
               Schemas.created_by(actor)
             ),
           do: {:ok, %{source: FS.view(s)}, changes}
    end
  end

  defmodule Module.concat([Ket.Ops, mod, SyncNow]) do
    @moduledoc "Op `#{name}.sync_now` (14 §5–§6)."
    alias Ket.Forges
    alias Ket.Ops.Forges.Schemas, as: FS

    defmodule Input do
      @moduledoc false
      require OpenApiSpex

      OpenApiSpex.schema(%{
        title: "#{camel}SyncNowInput",
        type: :object,
        properties: %{project_id: FS.project_id()},
        required: [:project_id],
        additionalProperties: false
      })
    end

    defmodule Output do
      @moduledoc false
      require OpenApiSpex

      OpenApiSpex.schema(%{
        title: "#{camel}SyncNowOutput",
        type: :object,
        properties: %{source: FS.source_view()}
      })
    end

    use Ket.Op,
      name: "#{name}.sync_now",
      summary: "Sync the project's #{type} source now",
      description: """
      Queues a sync of the project's #{title} now instead of waiting for the next poll. The sync runs in the
      background (one at a time per source); read #{name}.get for its status and counts, and the install's
      integrations.runs for the run history.
      """,
      permission: "#{perm}:write",
      scope: :project,
      input: Input,
      output: Output,
      http: {:post, path <> "/sync"},
      risk: :write,
      toolset: :crashes,
      examples: [
        %{
          input: %{project_id: FS.ids().project_id},
          output: %{source: FS.example(to_string(type), ex_cfg, ex_stats)},
          note: "sync now"
        }
      ]

    @type_atom type
    @impl true
    def run(_actor, _input, opts) do
      with {:ok, s} <- Forges.sync_now(opts[:target].project_id, @type_atom),
           do: {:ok, %{source: FS.view(s)}, %{sync: [nil, "queued"]}}
    end
  end
end
