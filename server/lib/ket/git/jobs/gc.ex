defmodule Ket.Git.Jobs.GC do
  @moduledoc """
  Weekly object GC (03 §21.8): per repository, objects not reachable from any ref, from the `git_ref_log` of the
  last 90 days or from a script version's tree (`script_versions.tree_sha`) are deleted, with their `Ket.Storage`
  files. Objects younger than a day are kept, so a push that stored its objects but has not moved its ref yet
  never loses them (`Ket.Git.Store.put/2` refreshes the age of objects it is handed again, and the delete
  re-checks the age). Pending deploy requests' commits are roots too. A repository whose collection fails (e.g. an
  unreadable storage file) is logged and skipped; the others are still collected.
  """
  use Oban.Worker, queue: :default, max_attempts: 3, unique: [period: 3_600]

  import Ecto.Query

  require Logger

  alias Ket.Git.{Ref, RefLog, Repository, Store, StoredObject, Walk}
  alias Ket.Repo

  @log_days 90
  @grace_s 86_400
  @chunk 400

  @doc "The `Oban.Cron` crontab entry: Sundays 04:41 UTC."
  def cron, do: {"41 4 * * 0", __MODULE__}

  @impl Oban.Worker
  def perform(_job) do
    Repo.all(Repository) |> Enum.each(&safe_collect/1)
    :ok
  end

  defp safe_collect(repo) do
    collect(repo)
  rescue
    e ->
      Logger.error(
        "git GC of #{repo.project_id} failed: " <> Exception.format(:error, e, __STACKTRACE__)
      )
  end

  @doc "Collects one repository now; returns the number of objects deleted."
  @spec collect(Repository.t(), keyword()) :: non_neg_integer()
  def collect(repo, opts \\ []) do
    now = Keyword.get(opts, :now, DateTime.utc_now())
    pid = repo.project_id
    reachable = Walk.closure(&Store.bodies(pid, &1), roots(repo, now))
    cutoff = DateTime.add(now, -Keyword.get(opts, :grace_s, @grace_s), :second)

    dead =
      Repo.all(
        from(o in StoredObject,
          where: o.project_id == ^pid and o.inserted_at < ^cutoff,
          select: {o.sha, o.storage_key}
        )
      )
      |> Enum.reject(fn {sha, _} -> MapSet.member?(reachable, sha) end)

    deleted =
      for chunk <- Enum.chunk_every(dead, @chunk) do
        shas = Enum.map(chunk, &elem(&1, 0))

        # an object re-put since the read above has a fresh inserted_at: it stays, and so does its file
        Repo.delete_all(
          from(o in StoredObject,
            where: o.project_id == ^pid and o.sha in ^shas and o.inserted_at < ^cutoff
          )
        )

        kept = Store.existing(pid, shas)
        gone = Enum.reject(chunk, fn {sha, _} -> MapSet.member?(kept, sha) end)
        for {_, key} <- gone, key, do: Ket.Storage.delete(key)
        length(gone)
      end

    Enum.sum(deleted)
  end

  defp roots(repo, now) do
    since = DateTime.add(now, -@log_days * 86_400, :second)
    refs = Repo.all(from(r in Ref, where: r.repo_id == ^repo.id, select: r.sha))

    log =
      Repo.all(
        from(l in RefLog,
          where: l.repo_id == ^repo.id and l.inserted_at >= ^since,
          select: [l.old_sha, l.new_sha]
        )
      )

    # schemaless: Ket.Scripts will depend on Ket.Git (#159), not the other way round
    {:ok, raw} = Ket.ID.decode(repo.project_id, "prj")
    {:ok, uuid} = Ecto.UUID.load(raw)

    trees =
      Repo.all(
        from(v in "script_versions",
          where: v.project_id == type(^uuid, Ecto.UUID) and not is_nil(v.tree_sha),
          select: v.tree_sha
        )
      )

    {:ok, repo_raw} = Ket.ID.decode(repo.id, "repo")
    {:ok, repo_uuid} = Ecto.UUID.load(repo_raw)

    requests =
      Repo.all(
        from(d in "deploy_requests",
          where: d.repo_id == type(^repo_uuid, Ecto.UUID) and d.status == "pending",
          select: d.commit_sha
        )
      )

    (refs ++ List.flatten(log) ++ trees ++ requests) |> Enum.reject(&is_nil/1) |> Enum.uniq()
  end
end
