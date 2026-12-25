defmodule Ket.Forges.Suspects do
  @moduledoc """
  Suspect commits (14 §5.3, v1): the issue writer records the in-app frame paths of an issue in the release it was
  first seen in (or regressed in) as `issues.suspect_commits` `%{"release", "paths"}`; once that release has
  commits, they are ranked by how many of those paths each touched (frame paths normalized with the release
  source's `path_map`, then matched by path suffix), newest first on ties, and the top 3 stored as `commits`.
  Ranked when the release's commits arrive (`refresh/1`) and on read when still missing (`for_issue/1`).

  shortcut: nobody is assigned: a commit's email is whatever its author typed. `assign_suspect_author` can ask the forge
  for the commit's account and map that with `Ket.Forges.Identities` when issues get assignment rules (06 §2.7.1).
  """
  import Ecto.Query, only: [from: 2]

  alias Ket.Crashes.{Issue, Issues, Release}
  alias Ket.Forges.{ReleaseCommit, Source}
  alias Ket.Repo

  @top 3

  @doc "Ranks the suspects of every issue of `release` whose recorded release it is."
  @spec refresh(Release.t()) :: non_neg_integer()
  def refresh(%Release{} = r) do
    issues =
      Repo.all(
        from i in Issue,
          where:
            i.project_id == ^r.project_id and
              (i.first_release == ^r.version or i.last_release == ^r.version)
      )

    commits = commits(r.id)
    path_map = path_map(r.project_id)

    updated =
      for i <- issues, recorded?(i.suspect_commits, r.version) do
        Issues.put_suspect_commits(i.id, ranked(i.suspect_commits, commits, path_map))
      end

    length(updated)
  end

  defp recorded?(%{"release" => v, "paths" => [_ | _]}, version), do: v == version
  defp recorded?(_sc, _version), do: false

  @doc """
  The suspect commits of `issue` for a view: the stored ranking, or computed now (and stored) when the release got
  its commits after the last ranking. `nil` without recorded paths.
  """
  @spec for_issue(Issue.t()) :: map() | nil
  def for_issue(%Issue{suspect_commits: %{"release" => v, "paths" => [_ | _]} = sc} = issue)
      when not is_map_key(sc, "commits") do
    with %Release{} = r <- Repo.get_by(Release, project_id: issue.project_id, version: v),
         [_ | _] = commits <- commits(r.id) do
      ranked = ranked(sc, commits, path_map(issue.project_id))
      Issues.put_suspect_commits(issue.id, ranked)
      ranked
    else
      _ -> sc
    end
  end

  def for_issue(%Issue{suspect_commits: sc}), do: sc

  defp commits(release_id),
    do:
      Repo.all(from c in ReleaseCommit, where: c.release_id == ^release_id, order_by: c.position)

  defp path_map(project_id) do
    case Repo.get_by(Source, project_id: project_id, type: :release) do
      %Source{config: %{"path_map" => m}} when is_map(m) -> m
      _ -> %{}
    end
  end

  defp ranked(sc, commits, path_map) do
    Map.merge(sc, %{
      "commits" => rank(commits, sc["paths"], path_map),
      "computed_at" => DateTime.to_iso8601(DateTime.utc_now())
    })
  end

  @doc """
  The top 3 of `commits` (position order, newest first) by the number of `paths` (stack frame paths) they touched:
  `[%{sha, message, author_name, author_email, authored_at, url, score, files}]`, `files` the matched repo paths.
  """
  @spec rank([ReleaseCommit.t() | map()], [String.t()], map()) :: [map()]
  def rank(commits, paths, path_map) do
    frames =
      paths |> Enum.map(&normalize(&1, path_map)) |> Enum.reject(&(&1 == "")) |> Enum.uniq()

    commits
    |> Enum.with_index()
    |> Enum.map(fn {c, i} ->
      hits = for f <- c.files || [], Enum.any?(frames, &same_file?(&1, f)), do: f
      score = Enum.count(frames, fn fr -> Enum.any?(c.files || [], &same_file?(fr, &1)) end)
      {c, i, score, hits}
    end)
    |> Enum.filter(fn {_c, _i, score, _hits} -> score > 0 end)
    |> Enum.sort_by(fn {_c, i, score, _hits} -> {-score, i} end)
    |> Enum.take(@top)
    |> Enum.map(fn {c, _i, score, hits} ->
      %{
        "sha" => c.sha,
        "message" => c.message,
        "author_name" => c.author_name,
        "author_email" => c.author_email,
        "authored_at" => c.authored_at && DateTime.to_iso8601(c.authored_at),
        "url" => c.url,
        "score" => score,
        "files" => Enum.take(hits, 10)
      }
    end)
  end

  @doc """
  A stack frame path as a repository-relative path: the first `path_map` prefix matching the raw path (else the
  cleaned one) rewritten, and the URL scheme (and an http(s) host), query, `./`, `~/` and leading slashes dropped (`webpack://./src/a.ts` → `src/a.ts`).
  """
  @spec normalize(String.t(), map()) :: String.t()
  def normalize(path, path_map) do
    # a prefix may be written for the raw frame path (`/home/ci/build/`) or for the cleaned one (`static/`)
    case map_prefix(path, path_map) do
      {:ok, mapped} ->
        clean(mapped)

      :error ->
        cleaned = clean(path)

        case map_prefix(cleaned, path_map) do
          {:ok, mapped} -> clean(mapped)
          :error -> cleaned
        end
    end
  end

  defp map_prefix(path, path_map) do
    Enum.find_value(path_map, :error, fn {from, to} ->
      if String.starts_with?(path, from), do: {:ok, to <> String.replace_prefix(path, from, "")}
    end)
  end

  defp clean(path) do
    path
    |> String.split(["?", "#"], parts: 2)
    |> hd()
    |> strip_scheme()
    |> String.replace(~r"\A(\./|~/|/)+", "")
  end

  defp strip_scheme(p) do
    case Regex.run(~r"\A([a-z][a-z0-9+.-]*)://(.*)\z"i, p) do
      [_, s, rest] when s in ["http", "https"] ->
        rest |> String.split("/", parts: 2) |> Enum.at(1, "")

      [_, _s, rest] ->
        rest

      nil ->
        p
    end
  end

  defp same_file?(frame, file),
    do:
      frame == file or String.ends_with?(frame, "/" <> file) or
        String.ends_with?(file, "/" <> frame)
end
