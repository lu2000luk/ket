defmodule Ket.Ops.AdSpendSources.Templates do
  @moduledoc """
  Op `ad_spend_sources.templates` (22 §9.7): the script source pack with, per template, how the project repo's copy
  on the environment's branch stands (`Ket.AdSpend.Templates.status/2`), which named secrets have a value in the
  environment and the source made from it. The dashboard's "Add source → From template" writes `content` with
  `git_commits.create` (the script editor's save path) and then calls `ad_spend_sources.create` with `template`.
  """
  alias Ket.{AdSpend, Error, Git, Secrets}
  alias Ket.AdSpend.Templates
  alias Ket.Git.{Object, Store}
  alias Ket.Ops.AdSpend.Schemas
  alias Ket.Ops.Git.Schemas, as: GitSchemas
  alias Ket.Scripts.GitDeploy
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AdSpendSourcesTemplatesInput",
      type: :object,
      properties:
        Map.merge(Schemas.env(), %{
          id: %Schema{type: :string, enum: Templates.ids(), description: "one template"},
          ref: %Schema{
            type: :string,
            maxLength: 1024,
            description:
              "the branch or revision to compare with (default the env branch env/<env>)"
          },
          content: %Schema{
            type: :boolean,
            description:
              "include the template's content and, when they differ, the repo copy's (default false)"
          }
        }),
      required: [:env_id],
      additionalProperties: false
    })
  end

  defmodule Template do
    @moduledoc false
    require OpenApiSpex
    str = %Schema{type: :string}

    OpenApiSpex.schema(%{
      title: "AdSpendTemplate",
      type: :object,
      properties: %{
        id: str,
        title: str,
        version: %Schema{type: :integer},
        api: %Schema{type: :string, description: "the platform API and pinned version"},
        path: %Schema{type: :string, description: "where it goes in the project repo"},
        script: %Schema{type: :string, description: "the script's slug"},
        job: %Schema{type: :string, description: "its schedules.cron job"},
        cron: str,
        sha: %Schema{type: :string, description: "SHA-256 of the content"},
        hosts: %Schema{type: :array, items: str, description: "the hosts it calls"},
        config: %Schema{type: :array, items: str, description: "optional config vars it reads"},
        secrets: %Schema{
          type: :array,
          items: %Schema{
            type: :object,
            properties: %{name: str, set: %Schema{type: :boolean}}
          },
          description: "the project secrets it needs, and whether this env has a value"
        },
        status: %Schema{
          type: :string,
          enum: ~w(missing current update_available edited),
          description:
            "the repo copy: none, this version, an older shipped version (safe to replace) or edited (never overwritten)"
        },
        repo_sha: %Schema{type: :string, nullable: true},
        source_id: %Schema{type: :string, nullable: true, description: "the source made from it"},
        content: %Schema{type: :string, nullable: true},
        repo_content: %Schema{type: :string, nullable: true}
      }
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AdSpendSourcesTemplatesOutput",
      type: :object,
      properties: %{
        ref: %Schema{type: :string, description: "the revision compared with"},
        commit: %Schema{
          type: :string,
          nullable: true,
          description:
            "the commit `ref` resolved to (null: no such ref); pass it as git_commits.create `parent`"
        },
        templates: %Schema{type: :array, items: Template}
      }
    })
  end

  use Ket.Op,
    name: "ad_spend_sources.templates",
    summary: "List the ad spend script templates",
    description: """
    The script source pack: ready-made scripts for tiktok_ads, microsoft_ads, reddit_ads, snapchat_ads,
    pinterest_ads and x_ads with version, API, repo path (scripts/ad-spend-<platform>/index.ts), cron job, hosts and
    the secrets each needs (set: has a value in this env). status compares the repo copy on the env branch (or ref):
    missing, current, update_available (an older shipped version, safe to replace) or edited (never overwritten:
    show the diff). To add one: write content to path with git_commits.create on env/<env> with parent: commit
    (409 if the branch moved since), set the secrets, then ad_spend_sources.create with template. content: true
    returns the texts.
    """,
    permission: "ad_spend:read",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/environments/:env_id/ad-spend-templates"},
    risk: :read,
    toolset: :ad_spend,
    examples: [
      %{
        input: %{env_id: Schemas.ids().env_id, id: "tiktok_ads"},
        output: %{
          ref: "env/production",
          commit: String.duplicate("b", 40),
          templates: [
            %{
              id: "tiktok_ads",
              title: "TikTok Ads",
              version: 1,
              api: "Business API v2.0",
              path: "scripts/ad-spend-tiktok/index.ts",
              script: "ad-spend-tiktok",
              job: "adSpend",
              cron: "7 */6 * * *",
              sha: String.duplicate("a", 64),
              hosts: ["business-api.tiktok.com"],
              config: ["TIKTOK_ADS_API_BASE"],
              secrets: [
                %{name: "TIKTOK_ADS_ACCESS_TOKEN", set: true},
                %{name: "TIKTOK_ADS_ADVERTISER_IDS", set: false}
              ],
              status: "missing",
              repo_sha: nil,
              source_id: nil,
              content: nil,
              repo_content: nil
            }
          ]
        },
        note: "one template, not in the repo yet"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    t = opts[:target]
    ref = input.ref || "env/" <> t.env.slug

    with {:ok, list} <- pick(input.id) do
      {commit, files} = repo_files(actor, t, ref, Enum.map(list, & &1.path))
      set = secrets_set(t, list |> Enum.flat_map(& &1.secrets) |> Enum.uniq())
      sources = AdSpend.by_template(t)

      {:ok,
       %{
         ref: ref,
         commit: commit,
         templates:
           Enum.map(list, &view(&1, files[&1.path], set, sources[&1.id], input.content == true))
       }}
    end
  end

  defp pick(nil), do: {:ok, Templates.list()}
  defp pick(id), do: with({:ok, t} <- Templates.get(id), do: {:ok, [t]})

  defp view(tpl, repo, set, source, content?) do
    status = Templates.status(tpl, repo)

    tpl
    |> Map.take(~w(id title version api path script job cron sha hosts config)a)
    |> Map.merge(%{
      secrets: Enum.map(tpl.secrets, &%{name: &1, set: MapSet.member?(set, &1)}),
      status: status,
      repo_sha: repo && Templates.sha(repo),
      source_id: source && source.id,
      content: if(content?, do: tpl.content),
      repo_content: if(content? and status in ~w(update_available edited), do: repo)
    })
  end

  # {commit sha, path => content of the files at `ref`} (missing ref: {nil, %{}}; missing path: absent)
  defp repo_files(actor, t, ref, paths) do
    project = GitSchemas.project(t)
    repo = GitDeploy.repo(t.project_id)

    with {:ok, sha} <- Git.resolve(actor, project, repo, ref),
         {:ok, c} <- GitSchemas.commit(t.project_id, sha) do
      {Object.hex(sha),
       for(p <- paths, {:ok, body} <- [blob(t.project_id, c.tree, p)], into: %{}, do: {p, body})}
    else
      _ -> {nil, %{}}
    end
  end

  defp blob(project_id, tree, path) do
    case GitSchemas.at_path(project_id, tree, path) do
      {:ok, "40000", _} ->
        {:error, Error.new(:invalid_input, "#{path} is a directory")}

      {:ok, _mode, sha} ->
        with {:ok, :blob, body} <- Store.body(project_id, sha), do: {:ok, body}

      e ->
        e
    end
  end

  # the names among `names` with a value in the env
  defp secrets_set(t, names) do
    found =
      for n <- names, {:ok, s} <- [Secrets.get(t.project_id, n)], into: %{}, do: {s.id, s.name}

    for {id, vs} <- Secrets.versions(Map.keys(found)),
        Enum.any?(vs, &(&1.env_id == t.env_id)),
        into: MapSet.new(),
        do: found[id]
  end
end
