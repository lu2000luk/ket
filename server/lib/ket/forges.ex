defmodule Ket.Forges do
  @moduledoc """
  Git forges as release and debug-artifact sources (14 Part A, R-32): GitHub, GitLab, Bitbucket Cloud and Data
  Center, Gitea and Forgejo. Each is an integration kind (`Ket.Forges.Forge` clients, listed in
  `Ket.Integrations.Kinds`) with a self-hosted `base_url`, credentials in the vault, its webhook scheme and the rate
  limits of `Ket.Forges.HTTP`.

  A project names a repository on a forge install in its sources (`Ket.Forges.Source`, one per type):

    * `release` (14 §5, `Ket.Forges.Releases`): forge releases (tags on Bitbucket) become Ket releases through a
      version template, deployments become deploy markers, release commits come from the compare APIs and rank the
      suspect commits of crash issues (`Ket.Forges.Suspects`);
    * `artifact` (14 §6, `Ket.Forges.Artifacts`): release assets, CI artifacts and Bitbucket Downloads matched by
      rules go through the debug artifact pipeline (`Ket.Crashes.Artifacts`), deduped by SHA-256.

  Webhooks (the kind's `receive/3`) apply what the payload carries and queue a sync of the repository's sources;
  `Ket.Forges.Jobs.Poll` syncs every source when it is due (5 min, Bitbucket 10 min) so missed or disabled webhooks
  converge. Each sync is an `integration_runs` row (`sync`, `params.source`) of the install.

  Whose Ket member a forge account is (14 §7.5) says `Ket.Forges.Identities`.

  A project whose primary repository is on a forge (14 §7) is `Ket.GitSource`'s: it writes through these clients, and
  hears of webhooks as a listener (`config :ket, :forge_listeners, [mod]`, each `forge_events(integration_id,
  repository | nil, events)`).
  """
  use Boundary,
    deps: [
      Ket.Actor,
      Ket.Crashes,
      Ket.Egress,
      Ket.Error,
      Ket.ID,
      Ket.Integrations,
      Ket.Repo,
      Ket.Storage,
      Ket.Tenancy,
      Ket.Types.JSON,
      Ket.Vault,
      Ket.Webhooks
    ],
    exports: [
      Artifacts,
      Bitbucket,
      BitbucketDC,
      Forge,
      Forgejo,
      Gitea,
      GitHub,
      GitHubApp,
      GitLab,
      HTTP,
      Identities,
      Identity,
      ReleaseCommit,
      Releases,
      Source,
      Suspects,
      Jobs.FetchArtifact,
      Jobs.Poll,
      Jobs.Sync
    ]

  import Ecto.Query, only: [from: 2]

  require Logger

  alias Ket.{Error, Integrations, Repo}
  alias Ket.Forges.{Artifacts, Releases, Source, Tokens}
  alias Ket.Forges.Jobs.{FetchArtifact, Poll, Sync}
  alias Ket.Integrations.{Integration, Run}

  @kinds %{
    "github" => Ket.Forges.GitHub,
    "gitlab" => Ket.Forges.GitLab,
    "bitbucket" => Ket.Forges.Bitbucket,
    "bitbucket_dc" => Ket.Forges.BitbucketDC,
    "gitea" => Ket.Forges.Gitea,
    "forgejo" => Ket.Forges.Forgejo
  }

  @doc "The forge kinds: key → client module."
  @spec kinds() :: %{String.t() => module()}
  def kinds, do: @kinds

  @doc "Queue `forges` (syncs) and `symbolicate` fetches; the every-minute poll (`Ket.Jobs`)."
  def jobs, do: [queues: [forges: 2], crontab: [Poll.cron()]]

  # --- the kind callbacks ------------------------------------------------------------------------------------------

  @doc false
  # `integrations.test`: one page of repositories and what the credentials can do
  def test(mod, inst) do
    with {:ok, repos} <- mod.repos(inst, limit: 5) do
      # what the forge does not say of its credentials is in neither list
      {writes, check} = Map.pop(mod.check(inst), :writes, %{})

      {yes, no} =
        Enum.split_with(~w(push open_pull_requests post_statuses), &(writes[&1] == true))

      {:ok,
       Map.merge(check, %{
         repositories: length(repos),
         sample: Enum.map(repos, & &1.full_name),
         can: can(mod) ++ yes,
         cannot: Enum.filter(no, &(writes[&1] == false))
       })}
    end
  end

  defp can(mod) do
    bitbucket? = mod in [Ket.Forges.Bitbucket, Ket.Forges.BitbucketDC]

    ["read_tags"] ++
      if(bitbucket?, do: [], else: ["read_releases", "read_ci_artifacts"]) ++
      if(mod == Ket.Forges.Bitbucket, do: ["read_downloads"], else: [])
  end

  @doc false
  # the periodic health check: one cheap authenticated read (GitLab overrides it with the token expiry)
  def health(mod, inst) do
    case mod.repos(inst, limit: 1) do
      {:ok, _} -> :ok
      {:error, _} = e -> e
    end
  end

  @doc """
  A verified webhook of a forge install (`Ket.Integrations.Kind.receive/3`): the events of the payload applied to
  every enabled source of the install on that repository, then a sync queued for them. A payload too large to keep
  (body empty) only queues the syncs.
  """
  @spec receive(module(), map(), map()) :: {:ok, map()} | {:error, String.t()}
  def receive(mod, inst, %{headers: headers, body: body}) do
    payload = decode(body)
    events = mod.events(headers, payload)
    repo = payload && mod.repo_of(payload)

    for {:installation, id} <- events,
        is_binary(inst.id),
        do: Tokens.put_installation(inst.id, id)

    sources = if events == [], do: [], else: sources_for(inst.id, repo)

    applied =
      for s <- sources, e <- events, reduce: 0 do
        n -> n + apply_event(s, inst, mod, e)
      end

    for s <- sources, wants_sync?(s, events), do: Sync.enqueue(s.id, "webhook")

    if events != [],
      do:
        for(
          mod <- Application.get_env(:ket, :forge_listeners, []),
          do: :ok = mod.forge_events(inst.id, repo, events)
        )

    {:ok, %{events: length(events), sources: length(sources), applied: applied}}
  end

  defp decode(""), do: nil

  defp decode(body) do
    case Jason.decode(body) do
      {:ok, %{} = m} -> m
      _ -> nil
    end
  end

  defp sources_for(int_id, repo) do
    q = from s in Source, where: s.integration_id == ^int_id and s.enabled

    for s <- Repo.all(q),
        repo == nil or String.downcase(s.repository) == String.downcase(repo),
        do: s
  end

  defp apply_event(%Source{type: :release} = s, inst, mod, e),
    do: Releases.apply_event(s, inst, mod, e)

  defp apply_event(%Source{type: :artifact} = s, inst, mod, e),
    do: Artifacts.apply_event(s, inst, mod, e)

  # a release, a tag push or a green CI run may bring files; a deleted release or a deployment brings nothing new
  defp wants_sync?(%Source{type: :release}, events),
    do: Enum.any?(events, &(&1 == :sync or match?({:tags, _}, &1)))

  defp wants_sync?(%Source{type: :artifact}, events),
    do:
      Enum.any?(
        events,
        &(&1 == :sync or match?({tag, _} when tag in [:release, :tags, :ci_success], &1))
      )

  # --- installs ---------------------------------------------------------------------------------------------------

  @doc "The forge install `ref` visible from `target`, resolved (`{:ok, inst, module}`)."
  @spec install(map(), String.t()) :: {:ok, map(), module()} | {:error, Error.t()}
  def install(target, ref) do
    with {:ok, i} <- Integrations.get(target, ref), do: resolve(i)
  end

  @doc "The forge install `id` (whatever scope sees it), resolved; not_found when it is gone."
  @spec install(String.t()) :: {:ok, map(), module()} | {:error, Error.t()}
  def install(id) do
    case Repo.get(Integration, id) do
      %Integration{deleted_at: nil} = i -> resolve(i)
      _ -> {:error, Error.new(:not_found, "the forge integration was deleted")}
    end
  end

  defp resolve(%Integration{} = i) do
    case Map.fetch(@kinds, i.kind) do
      {:ok, mod} ->
        with {:ok, inst} <- Integrations.resolved(i, nil), do: {:ok, inst, mod}

      :error ->
        {:error,
         Error.new(:invalid_input, "#{i.kind} is not a forge integration", %{
           reason: "not_a_forge"
         })}
    end
  end

  @doc "Repositories the install `ref` reaches (`forges.repos`), optionally filtered by `q`."
  @spec repos(map(), String.t(), keyword()) :: {:ok, [map()]} | {:error, Error.t()}
  def repos(target, ref, opts) do
    with {:ok, inst, mod} <- install(target, ref),
         {:ok, list} <-
           call(inst, fn -> mod.repos(inst, limit: Keyword.get(opts, :limit, 1000)) end) do
      {:ok, Enum.filter(list, &Repo.Page.matches?(opts[:q], [&1.full_name]))}
    end
  end

  @doc "Branches of `repo` on the install `ref` (`forges.branches`)."
  @spec branches(map(), String.t(), String.t()) :: {:ok, [map()]} | {:error, Error.t()}
  def branches(target, ref, repo) do
    with {:ok, inst, mod} <- install(target, ref),
         do: call(inst, fn -> mod.branches(inst, repo, []) end)
  end

  @doc false
  # a client call the way integrations run kinds: a raise is that call's failure, errors masked
  def call(inst, fun) do
    case Integrations.guarded(inst, fun) do
      {:ok, v} -> {:ok, v}
      {:error, msg} -> {:error, Error.new(:connector_error, msg)}
    end
  end

  # --- sources ----------------------------------------------------------------------------------------------------

  @doc "The project's source of `type` (`:release` | `:artifact`), or nil."
  @spec source(String.t(), atom()) :: Source.t() | nil
  def source(project_id, type), do: Repo.get_by(Source, project_id: project_id, type: type)

  @doc """
  Creates or changes the project's source of `type` (`target` = `%{org_id, project_id}`): `integration` (an
  `int_` id or name of a forge install visible from the project), `repository`, `config` (merged; a null value
  removes a key; validated by `Ket.Forges.Releases.validate/1` or `Ket.Forges.Artifacts.validate/1`), `enabled`.
  A new or re-pointed source syncs at once. `{:ok, source, changes}`.
  """
  @spec put_source(map(), atom(), map(), String.t()) ::
          {:ok, Source.t(), map()} | {:error, Error.t()}
  def put_source(target, type, attrs, created_by) do
    old = source(target.project_id, type)

    with {:ok, int_id, mod} <- source_install(target, attrs[:integration], old),
         {:ok, repo} <- repository(attrs[:repository], old),
         config = merge((old && old.config) || %{}, attrs[:config]),
         {:ok, config} <- validate(type, mod, config) do
      fields = %{
        integration_id: int_id,
        repository: repo,
        config: config,
        enabled: Map.get(attrs, :enabled, if(old, do: old.enabled, else: true)) != false
      }

      save(old, target.project_id, type, fields, created_by)
    end
  end

  defp source_install(_target, nil, nil),
    do: {:error, Error.new(:invalid_input, "integration is required", %{reason: "integration"})}

  defp source_install(target, nil, %Source{integration_id: id}),
    do: source_install(target, id, nil)

  defp source_install(target, ref, _old) do
    with {:ok, i} <-
           Integrations.get(%{org_id: target.org_id, project_id: target.project_id}, ref),
         {:ok, mod} <- forge(i) do
      {:ok, i.id, mod}
    end
  end

  defp forge(i) do
    case Map.fetch(@kinds, i.kind) do
      {:ok, mod} ->
        {:ok, mod}

      :error ->
        {:error,
         Error.new(:invalid_input, "#{i.kind} is not a forge integration", %{
           reason: "not_a_forge"
         })}
    end
  end

  defp repository(nil, nil), do: {:error, Error.new(:invalid_input, "repository is required")}
  defp repository(nil, %Source{repository: r}), do: {:ok, r}

  defp repository(r, _old) when is_binary(r) do
    if r =~ ~r"\A[A-Za-z0-9._~-]+(/[A-Za-z0-9._~-]+)+\z" and byte_size(r) <= 300,
      do: {:ok, r},
      else:
        {:error,
         Error.new(:invalid_input, "repository must look like owner/name", %{reason: "repository"})}
  end

  defp validate(:release, mod, config), do: Releases.validate(mod, config)
  defp validate(:artifact, mod, config), do: Artifacts.validate(mod, config)

  defp save(nil, project_id, type, fields, created_by) do
    s =
      Repo.insert!(
        struct(
          %Source{
            project_id: project_id,
            type: type,
            created_by: created_by,
            next_sync_at: DateTime.utc_now()
          },
          fields
        )
      )

    if s.enabled, do: Sync.enqueue(s.id, "created")
    {:ok, s, %{source: [nil, s.id], repository: [nil, s.repository]}}
  end

  defp save(%Source{} = old, _project_id, _type, fields, _created_by) do
    moved? = fields.integration_id != old.integration_id or fields.repository != old.repository
    # a re-pointed source starts over: its cursor belongs to the old repository
    fields = if moved?, do: Map.merge(fields, %{cursor: %{}, status: :new}), else: fields
    s = old |> Ecto.Changeset.change(fields) |> Repo.update!()
    if moved? and s.enabled, do: Sync.enqueue(s.id, "updated")

    changes =
      Map.new(
        [:integration_id, :repository, :config, :enabled],
        &{&1, [Map.get(old, &1), Map.get(s, &1)]}
      )
      |> Map.reject(fn {_k, [a, b]} -> a == b end)

    {:ok, s, changes}
  end

  defp merge(old, nil), do: old

  defp merge(old, new) when is_map(new) do
    Enum.reduce(new, old, fn
      {k, nil}, acc -> Map.delete(acc, to_string(k))
      {k, v}, acc -> Map.put(acc, to_string(k), v)
    end)
  end

  @doc """
  A dry run of artifact rules (`forges.preview_rules`): `integration`, `repository` and `config` overlay the
  project's artifact source (or stand alone); the files the rules would fetch now from the last 5 releases and the
  recent CI runs, each with `status` `fetch`, `expired` or `too_large`. Nothing is fetched or stored.
  """
  @spec preview_rules(map(), map()) :: {:ok, [map()]} | {:error, Error.t()}
  def preview_rules(target, attrs) do
    old = source(target.project_id, :artifact)

    with {:ok, int_id, _mod} <- source_install(target, attrs[:integration], old),
         {:ok, repo} <- repository(attrs[:repository], old),
         {:ok, config} <-
           Artifacts.validate(nil, merge((old && old.config) || %{}, attrs[:config])),
         {:ok, inst, mod} <- install(target, int_id) do
      s = %{id: nil, project_id: target.project_id, repository: repo, config: config, cursor: %{}}
      call(inst, fn -> Artifacts.preview(s, inst, mod, config["rules"] || []) end)
    end
  end

  @doc "Queues a sync of the project's source of `type` now (`*_sources.sync_now`)."
  @spec sync_now(String.t(), atom()) :: {:ok, Source.t()} | {:error, Error.t()}
  def sync_now(project_id, type) do
    case source(project_id, type) do
      nil ->
        {:error, Error.new(:not_found, "the project has no #{type} source")}

      %Source{enabled: false} ->
        {:error, Error.new(:conflict, "the #{type} source is disabled")}

      s ->
        Sync.enqueue(s.id, "manual")
        {:ok, s}
    end
  end

  # --- runs ---------------------------------------------------------------------------------------------------------

  @doc """
  One sync of source `id` (the job): the release or artifact import with the install's credentials, recorded as an
  `integration_runs` row and on the source (`status`, `stats`, `last_error`, next due time).
  """
  @spec sync(String.t(), String.t()) :: :ok | {:error, String.t()}
  def sync(id, trigger) do
    with %Source{enabled: true} = s <- Repo.get(Source, id),
         %Integration{deleted_at: nil} = i <- Repo.get(Integration, s.integration_id) do
      started = DateTime.utc_now()

      record(s, i, run(s, i), trigger, started)
    else
      _ -> :ok
    end
  end

  defp run(s, i) do
    case resolve(i) do
      {:ok, inst, mod} -> Integrations.guarded(inst, fn -> run_source(s, inst, mod) end)
      {:error, %Error{message: m}} -> {:error, m}
    end
  end

  defp run_source(%Source{type: :release} = s, inst, mod), do: Releases.sync(s, inst, mod)
  defp run_source(%Source{type: :artifact} = s, inst, mod), do: Artifacts.sync(s, inst, mod)

  defp record(s, i, result, trigger, started) do
    now = DateTime.utc_now()
    {status, stats, cursor, error} = outcome(s, result)
    mod = Map.get(@kinds, i.kind)
    every = if mod, do: mod.poll_seconds(), else: 300
    every = if stats["near_limit"], do: every * 3, else: every

    Repo.insert!(%Run{
      integration_id: i.id,
      kind: :sync,
      status: if(status == :ok, do: :ok, else: :error),
      params: %{"source" => s.id, "type" => to_string(s.type), "trigger" => trigger},
      stats: stats,
      error: error,
      created_by: "system",
      started_at: started,
      finished_at: now
    })

    s
    |> Ecto.Changeset.change(
      status: status,
      stats: stats,
      cursor: cursor,
      last_error: error,
      last_sync_at: now,
      next_sync_at: DateTime.add(now, every)
    )
    |> Repo.update!()

    if status == :ok, do: :ok, else: {:error, error}
  end

  defp outcome(_s, {:ok, stats, cursor}),
    do: {:ok, Jason.decode!(Jason.encode!(stats)), cursor, nil}

  defp outcome(s, {:error, msg}), do: {:error, s.stats, s.cursor, msg}

  defp outcome(s, _other),
    do: {:error, s.stats, s.cursor, "the forge sync returned an unexpected result"}

  @doc "Queues a sync of every enabled source that is due (the every-minute poll); returns how many."
  @spec poll_due(DateTime.t()) :: non_neg_integer()
  def poll_due(now \\ DateTime.utc_now()) do
    ids =
      Repo.all(
        from s in Source,
          where: s.enabled and (is_nil(s.next_sync_at) or s.next_sync_at <= ^now),
          select: s.id
      )

    for id <- ids, do: Sync.enqueue(id, "poll")
    length(ids)
  end

  @doc false
  def fetch_artifact(args), do: FetchArtifact.enqueue(args)

  @doc "The org webhook `release.imported` for a release the source created."
  @spec imported(Source.t(), map()) :: :ok
  def imported(%Source{} = s, release) do
    with %{org_id: org} <- Ket.Tenancy.get_project(s.project_id) do
      Ket.Webhooks.enqueue_org(
        "release.imported",
        org,
        %Ket.Actor{kind: :system, id: "system"},
        %{
          project_id: s.project_id,
          release_id: release.id,
          version: release.version,
          commit_sha: release.commit_sha,
          external_url: release.external_url,
          released_at: release.released_at,
          integration_id: s.integration_id,
          repository: s.repository
        }
      )
    end

    :ok
  rescue
    e ->
      Logger.warning("forges: release.imported not sent: #{inspect(e.__struct__)}")
      :ok
  end
end
