defmodule Ket.Git.Store do
  @moduledoc """
  The app-DB side of a repository (03 §21.3): the repo row, content-addressed objects (bodies ≤ 64 KiB deflated in
  `git_objects.data`, larger ones in `Ket.Storage` under `git-objects/<project_id>/<sha>`), refs with a
  compare-and-set `version`, and the ref log.

  Invariant: every stored object's links are stored too (pushes store only the objects reachable from the pushed
  commits after the connectivity check), so a walk may stop at any stored object.
  """
  import Ecto.Query

  alias Ket.Git.{Object, Ref, RefLog, Repository, StoredObject}
  alias Ket.Repo

  @inline 64 * 1024
  @chunk 400

  # -- repos --------------------------------------------------------------------------------------------------------

  @doc "The project's repository, created (empty, default branch `main`) on first use."
  @spec repo(String.t()) :: Repository.t()
  def repo(project_id) do
    case get_repo(project_id) do
      nil -> create_repo(project_id)
      repo -> repo
    end
  end

  # a concurrent first use inserts once: the loser reads the winner's row
  defp create_repo(project_id) do
    now = DateTime.utc_now()

    row = %{
      id: Ket.ID.generate("repo"),
      project_id: project_id,
      default_branch: "main",
      settings: %{},
      inserted_at: now,
      updated_at: now
    }

    Repo.insert_all(Repository, [row], on_conflict: :nothing, conflict_target: [:project_id])
    get_repo(project_id)
  end

  @spec get_repo(String.t()) :: Repository.t() | nil
  def get_repo(project_id), do: Repo.get_by(Repository, project_id: project_id)

  @spec update_repo(Repository.t(), map()) :: {:ok, Repository.t()} | {:error, Ecto.Changeset.t()}
  def update_repo(repo, changes),
    do: repo |> Ecto.Changeset.change(changes) |> Repo.update()

  # -- refs ---------------------------------------------------------------------------------------------------------

  # shortcut: one DB read per advertisement; R17 plans an ETS snapshot of git_refs, add it if bench/git/advertise.exs
  # misses the budget
  @spec refs(Repository.t()) :: [Ref.t()]
  def refs(%Repository{id: id}),
    do: Repo.all(from(r in Ref, where: r.repo_id == ^id, order_by: r.name))

  @spec ref(Repository.t(), String.t()) :: Ref.t() | nil
  def ref(%Repository{id: id}, name), do: Repo.get_by(Ref, repo_id: id, name: name)

  @doc "Count of `refs/heads/*` refs, env branches (which follow the environments) aside."
  def branch_count(%Repository{id: id}),
    do:
      Repo.aggregate(
        from(r in Ref,
          where:
            r.repo_id == ^id and like(r.name, "refs/heads/%") and
              not like(r.name, "refs/heads/env/%")
        ),
        :count
      )

  @doc """
  Moves `name` from `old` (the `%Ref{}` read before, or nil to create) to `new_sha` (nil deletes), only if nobody
  moved it since (`version`). `:conflict` when the race was lost.
  """
  @spec cas(Repository.t(), String.t(), Ref.t() | nil, Object.sha() | nil, String.t()) ::
          :ok | :conflict
  def cas(repo, name, nil, new_sha, by) when is_binary(new_sha) do
    row = %{
      repo_id: repo.id,
      name: name,
      sha: new_sha,
      version: 1,
      updated_by: by,
      updated_at: DateTime.utc_now()
    }

    case Repo.insert_all(Ref, [row], on_conflict: :nothing, conflict_target: [:repo_id, :name]) do
      {1, _} -> :ok
      _ -> :conflict
    end
  end

  def cas(repo, name, %Ref{version: v}, nil, _by) do
    case Repo.delete_all(
           from(r in Ref, where: r.repo_id == ^repo.id and r.name == ^name and r.version == ^v)
         ) do
      {1, _} -> :ok
      _ -> :conflict
    end
  end

  def cas(repo, name, %Ref{version: v}, new_sha, by) do
    q = from(r in Ref, where: r.repo_id == ^repo.id and r.name == ^name and r.version == ^v)

    case Repo.update_all(q,
           set: [sha: new_sha, version: v + 1, updated_by: by, updated_at: DateTime.utc_now()]
         ) do
      {1, _} -> :ok
      _ -> :conflict
    end
  end

  def cas(_repo, _name, nil, nil, _by), do: :conflict

  @spec log_ref(
          Repository.t(),
          String.t(),
          Object.sha() | nil,
          Object.sha() | nil,
          String.t(),
          atom(),
          map()
        ) ::
          {:ok, RefLog.t()} | {:error, Ecto.Changeset.t()}
  def log_ref(repo, name, old, new, actor, via, extra \\ %{}) do
    Repo.insert(%RefLog{
      repo_id: repo.id,
      name: name,
      old_sha: old,
      new_sha: new,
      actor: actor,
      via: via,
      deployment_ids: Map.get(extra, :deployment_ids) || [],
      deploy_request_id: Map.get(extra, :deploy_request_id)
    })
  end

  @doc "The ref log of `repo`, newest first (optionally one ref), at most `limit` rows."
  def ref_log(repo, name \\ nil, limit \\ 50) do
    q =
      from(l in RefLog,
        where: l.repo_id == ^repo.id,
        order_by: [desc: l.inserted_at],
        limit: ^limit
      )

    q = if name, do: where(q, [l], l.name == ^name), else: q
    Repo.all(q)
  end

  # -- objects ------------------------------------------------------------------------------------------------------

  @doc "The stored rows of `shas` (those that exist), by sha."
  @spec rows(String.t(), [Object.sha()]) :: %{Object.sha() => StoredObject.t()}
  def rows(project_id, shas) do
    shas
    |> Enum.uniq()
    |> Enum.chunk_every(@chunk)
    |> Enum.flat_map(fn chunk ->
      Repo.all(from(o in StoredObject, where: o.project_id == ^project_id and o.sha in ^chunk))
    end)
    |> Map.new(&{&1.sha, &1})
  end

  @doc "Which of `shas` are stored."
  @spec existing(String.t(), [Object.sha()]) :: MapSet.t()
  def existing(project_id, shas) do
    shas
    |> Enum.uniq()
    |> Enum.chunk_every(@chunk)
    |> Enum.flat_map(fn chunk ->
      Repo.all(
        from(o in StoredObject,
          where: o.project_id == ^project_id and o.sha in ^chunk,
          select: o.sha
        )
      )
    end)
    |> MapSet.new()
  end

  @doc "Type and inflated body of each stored object of `shas`."
  @spec bodies(String.t(), [Object.sha()]) :: %{Object.sha() => {Object.type(), binary()}}
  # stored objects passed the Pack size limits on push or were deflated by Ket
  # sobelow_skip ["DOS.Decompression"]
  def bodies(project_id, shas) do
    for {sha, row} <- rows(project_id, shas), into: %{} do
      {:ok, type} = Object.type(row.type)
      {sha, {type, :zlib.uncompress(zdata!(row))}}
    end
  end

  @spec body(String.t(), Object.sha()) :: {:ok, Object.type(), binary()} | :error
  def body(project_id, sha) do
    case bodies(project_id, [sha]) do
      %{^sha => {type, body}} -> {:ok, type, body}
      _ -> :error
    end
  end

  @doc "A stored object's zlib stream."
  @spec zdata!(StoredObject.t()) :: binary()
  def zdata!(%StoredObject{data: data}) when is_binary(data), do: data

  def zdata!(%StoredObject{storage_key: key}) do
    {:ok, z} = Ket.Storage.get(key)
    z
  end

  @doc """
  Stores objects `%{sha, type, size, z}` (`z` a zlib stream or `{:file, path}`) not stored yet. Large ones go to
  `Ket.Storage` first, so a row never names a missing file. Objects already stored get a fresh `inserted_at`, so
  GC's grace period covers an old unreachable object a push or commit is referencing again.
  """
  @spec put(String.t(), [map()]) :: :ok | {:error, term()}
  def put(project_id, objects) do
    now = DateTime.utc_now()
    shas = objects |> Enum.map(& &1.sha) |> Enum.uniq()

    # touch before looking: a row GC deletes after this is missing from `have` and is stored again
    for chunk <- Enum.chunk_every(shas, @chunk) do
      Repo.update_all(
        from(o in StoredObject, where: o.project_id == ^project_id and o.sha in ^chunk),
        set: [inserted_at: now]
      )
    end

    have = existing(project_id, shas)

    objects
    |> Enum.reject(&MapSet.member?(have, &1.sha))
    |> Enum.uniq_by(& &1.sha)
    |> Enum.reduce_while({:ok, []}, fn o, {:ok, acc} ->
      case row(project_id, o, now) do
        {:ok, r} -> {:cont, {:ok, [r | acc]}}
        error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, rows} ->
        rows
        |> Enum.chunk_every(@chunk)
        |> Enum.each(
          &Repo.insert_all(StoredObject, &1,
            on_conflict: :nothing,
            conflict_target: [:project_id, :sha]
          )
        )

      error ->
        error
    end
  end

  # the file is a Pack spill under the push's private temp dir
  # sobelow_skip ["Traversal.FileModule"]
  defp row(project_id, o, now) do
    base = %{
      project_id: project_id,
      sha: o.sha,
      type: Object.code(o.type),
      size: o.size,
      inserted_at: now
    }

    case o.z do
      z when is_binary(z) and byte_size(z) <= @inline ->
        {:ok, Map.merge(base, %{data: z, storage_key: nil})}

      z ->
        key = "git-objects/#{project_id}/#{Object.hex(o.sha)}"
        data = if is_binary(z), do: z, else: File.stream!(elem(z, 1), 65_536)

        with {:ok, _} <- Ket.Storage.put(key, data),
             do: {:ok, Map.merge(base, %{data: nil, storage_key: key})}
    end
  end

  @doc "Stores whole objects `[{type, body}]` (built by Ket, e.g. `git_commits.create`); returns their ids in order."
  @spec write(String.t(), [{Object.type(), binary()}]) :: {:ok, [Object.sha()]} | {:error, term()}
  def write(project_id, objects) do
    objs =
      for {type, body} <- objects,
          do: %{
            sha: Object.sha(type, body),
            type: type,
            size: byte_size(body),
            z: :zlib.compress(body)
          }

    with :ok <- put(project_id, objs), do: {:ok, Enum.map(objs, & &1.sha)}
  end
end
