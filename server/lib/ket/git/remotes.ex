defmodule Ket.Git.Remotes do
  @moduledoc """
  Linked remotes of a project's repository (03 §21.6): rows (`Ket.Git.Remote`), branch mapping, the mirrored-branch
  lookup `Ket.Git.Apply` refuses direct updates with, and the sync state. The sync itself (fetch, import, build,
  deploy) is `Ket.Scripts.GitRemotes`: it needs the deploy effects, and scripts depends on git.

  - `map_branch/2`: the local branch of a remote branch (first matching entry; a template never yields `env/*`).
  - `mirrored/1`: `%{ref name => url}` of the branches enabled links own: literal `local` entries and every local
    branch a link has imported into.
  - Literal local branches are owned by one link per repository; a literal `env/<slug>` must name an environment.
  """
  import Ecto.Query

  alias Ket.{Error, Repo, Tenancy}
  alias Ket.Git.{Remote, Repository}

  @doc "The HTTP Basic user name `kind` uses for a token when the link sets none."
  def preset_user(:github), do: "x-access-token"
  def preset_user(:gitlab), do: "oauth2"
  def preset_user(:gitea), do: "ket"

  @doc "The host kind a URL most likely is (`github.com` → github, a host containing `gitlab` → gitlab, else gitea)."
  @spec kind_for(String.t()) :: :github | :gitlab | :gitea
  def kind_for(url) do
    host = (URI.parse(url).host || "") |> String.downcase()

    cond do
      host == "github.com" or String.ends_with?(host, ".github.com") or
          String.contains?(host, "github") ->
        :github

      String.contains?(host, "gitlab") ->
        :gitlab

      true ->
        :gitea
    end
  end

  @doc "Creates a link of `repo` (project `project_id`) by actor id `by`."
  @spec create(String.t(), Repository.t(), map(), String.t()) ::
          {:ok, Remote.t()} | {:error, term()}
  def create(project_id, %Repository{} = repo, attrs, by) do
    attrs = normalize(attrs)
    attrs = Map.put_new_lazy(attrs, "kind", fn -> kind_for(attrs["url"] || "") end)

    %Remote{repo_id: repo.id, project_id: project_id, created_by: by}
    |> Remote.changeset(attrs)
    |> validate_links(project_id)
    |> Repo.insert()
  end

  @doc """
  Updates a link. With `by` (re-enabling a paused link) the link acts as `by` from then on and its pause reason and
  failure count are cleared.
  """
  @spec update(Remote.t(), map(), String.t() | nil) :: {:ok, Remote.t()} | {:error, term()}
  def update(%Remote{} = r, attrs, by \\ nil) do
    cs = r |> Remote.changeset(normalize(attrs)) |> validate_links(r.project_id)

    cs =
      if by,
        do:
          Ecto.Changeset.change(cs,
            created_by: by,
            state: Map.drop(r.state || %{}, ["paused_reason", "failures"])
          ),
        else: cs

    Repo.update(cs)
  end

  @doc "Sets the incoming webhook endpoint that triggers the link's syncs (nil to drop it)."
  def put_webhook(%Remote{} = r, whk_id),
    do: r |> Ecto.Changeset.change(webhook_id: whk_id) |> Repo.update()

  @doc "Deletes a link (its mirrored branches become free branches)."
  def delete(%Remote{} = r), do: Repo.delete(r)

  @spec get(String.t(), term()) :: {:ok, Remote.t()} | {:error, Error.t()}
  def get(project_id, id) do
    with {:ok, id} when is_binary(id) <- Ecto.Type.cast(Remote.__schema__(:type, :id), id),
         %Remote{} = r <-
           Repo.one(from r in Remote, where: r.id == ^id and r.project_id == ^project_id) do
      {:ok, r}
    else
      _ -> {:error, Error.new(:not_found, "git remote not found")}
    end
  end

  @doc "A link by id, any project (the sync job)."
  @spec fetch(term()) :: Remote.t() | nil
  def fetch(id) do
    case Ecto.Type.cast(Remote.__schema__(:type, :id), id) do
      {:ok, id} when is_binary(id) -> Repo.get(Remote, id)
      _ -> nil
    end
  end

  @doc "One page of a project's links, oldest first (`Ket.Repo.Page`)."
  def page(project_id, opts),
    do:
      Repo.Page.query(
        from(r in Remote, where: r.project_id == ^project_id),
        [asc: :inserted_at, asc: :id],
        opts[:limit],
        opts[:after]
      )

  @doc "The link triggered by incoming webhook endpoint `whk_id` (a paused one too: its sync answers paused), else nil."
  @spec for_webhook(String.t()) :: Remote.t() | nil
  def for_webhook(whk_id),
    do: Repo.one(from r in Remote, where: r.webhook_id == ^whk_id, limit: 1)

  @doc "Enabled links that poll and whose last sync is at least `poll_seconds` before `now`."
  @spec due(DateTime.t()) :: [Remote.t()]
  def due(now) do
    from(r in Remote, where: r.enabled and r.poll_seconds > 0)
    |> Repo.all()
    |> Enum.filter(
      &(is_nil(&1.last_sync_at) or DateTime.diff(now, &1.last_sync_at) >= &1.poll_seconds)
    )
  end

  @doc """
  `%{ref name => url}` of the local branches enabled links of `repo` own (see the moduledoc), leaving out link
  `except` (a sync checks its template results against the other links).
  """
  @spec mirrored(Repository.t(), String.t() | nil) :: %{String.t() => String.t()}
  def mirrored(%Repository{id: id}, except \\ nil) do
    q = from r in Remote, where: r.repo_id == ^id and r.enabled
    q = if except, do: where(q, [r], r.id != ^except), else: q

    for r <- Repo.all(q),
        local <- owned(r),
        into: %{},
        do: {"refs/heads/" <> local, r.url}
  end

  defp owned(r) do
    literals = for %{"local" => l} <- r.branch_map || [], not String.contains?(l, "$"), do: l

    imported =
      for {_, %{"local" => l}} <- Map.get(r.state || %{}, "branches", %{}), is_binary(l), do: l

    Enum.uniq(literals ++ imported)
  end

  @doc """
  The local branch (without `refs/heads/`) remote branch `name` maps to, or nil. A template whose result is not a
  valid branch, or starts with `env/`, maps to nothing.
  """
  @spec map_branch([map()], String.t()) :: String.t() | nil
  def map_branch(branch_map, name) do
    Enum.find_value(branch_map || [], fn %{"remote" => glob, "local" => local} ->
      case Regex.run(glob_regex(glob), name) do
        [_ | caps] -> substitute(local, caps)
        nil -> nil
      end
    end)
  end

  defp glob_regex(glob),
    do: ~r/\A#{glob |> Regex.escape() |> String.replace("\\*", "(.+?)")}\z/s

  defp substitute(local, []), do: local

  defp substitute(local, caps) do
    out =
      Regex.replace(~r/\$(\d)/, local, fn _, n -> Enum.at(caps, String.to_integer(n) - 1, "") end)

    if Ket.Git.valid_ref_name?("refs/heads/" <> out) and not String.starts_with?(out, "env/"),
      do: out
  end

  @doc "Replaces the link's `state` with `fun.(state)` and sets `last_sync_at` (a fresh read; the link may be gone)."
  @spec put_state(String.t(), (map() -> map())) :: {:ok, Remote.t()} | :gone
  def put_state(id, fun) do
    case Repo.get(Remote, id) do
      nil ->
        :gone

      r ->
        r
        |> Ecto.Changeset.change(state: fun.(r.state || %{}), last_sync_at: DateTime.utc_now())
        |> Repo.update()
    end
  end

  @doc "Pauses a link (`enabled: false`) with `reason` in `state.paused_reason`."
  def pause(%Remote{} = r, reason) do
    r
    |> Ecto.Changeset.change(
      enabled: false,
      state: Map.put(r.state || %{}, "paused_reason", reason)
    )
    |> Repo.update()
  end

  # branch_map entries as string-keyed maps (Op input arrives with atom keys)
  defp normalize(attrs) do
    attrs = Map.new(attrs, fn {k, v} -> {to_string(k), v} end)

    case attrs["branch_map"] do
      list when is_list(list) ->
        Map.put(attrs, "branch_map", Enum.map(list, &stringify/1))

      _ ->
        attrs
    end
  end

  defp stringify(%{} = m), do: Map.new(m, fn {k, v} -> {to_string(k), v} end)
  defp stringify(other), do: other

  # literal `env/<slug>` entries name environments; literal locals belong to one link of the repo
  defp validate_links(cs, project_id) do
    map = Ecto.Changeset.get_field(cs, :branch_map) || []
    literals = for %{"local" => l} <- map, is_binary(l), not String.contains?(l, "$"), do: l
    slugs = MapSet.new(Tenancy.list_environments(project_id), & &1.slug)
    id = Ecto.Changeset.get_field(cs, :id)

    taken =
      from(r in Remote, where: r.project_id == ^project_id)
      |> then(&if(id, do: where(&1, [r], r.id != ^id), else: &1))
      |> Repo.all()
      |> Enum.flat_map(&owned/1)
      |> MapSet.new()

    cond do
      not cs.valid? ->
        cs

      slug = Enum.find_value(literals, &missing_env(&1, slugs)) ->
        Ecto.Changeset.add_error(cs, :branch_map, "no environment #{slug}")

      l = Enum.find(literals, &MapSet.member?(taken, &1)) ->
        Ecto.Changeset.add_error(cs, :branch_map, "#{l} is already mirrored by another remote")

      true ->
        cs
    end
  end

  defp missing_env("env/" <> slug, slugs),
    do: if(MapSet.member?(slugs, slug), do: nil, else: slug)

  defp missing_env(_, _), do: nil
end
