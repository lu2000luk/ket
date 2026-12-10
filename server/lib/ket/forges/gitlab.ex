defmodule Ket.Forges.GitLab do
  @moduledoc """
  Kind `gitlab` (14 §4.1): gitlab.com and self-managed (`base_url` `https://<host>/api/v4`) with a project, group
  or personal access token (`PRIVATE-TOKEN`). Health reads the token's own expiry (`GET /personal_access_tokens/self`,
  also answered for project and group tokens) and turns the install `degraded` 14 days before it, failing once it
  expired. Webhooks: the Standard Webhooks signing token when the hook has one, else `X-Gitlab-Token`.
  CI artifacts are job artifacts: the archive (`/jobs/:id/artifacts`) or one file by path.
  """
  use Ket.Forges.Forge, kind: "gitlab"

  alias Ket.Forges.{GitHub, HTTP}

  @default "https://gitlab.com/api/v4"
  @warn_days 14

  @impl Ket.Integrations.Kind
  def meta,
    do: %{
      title: "GitLab",
      category: :forges,
      description:
        "Releases, deployments and job artifacts from GitLab projects (gitlab.com or self-managed).",
      inbound: [scheme: :gitlab, oversize: :trigger],
      docs: "docs/guides/forges.md"
    }

  @impl Ket.Integrations.Kind
  def config_schema,
    do: %{
      "type" => "object",
      "properties" => %{
        "base_url" => %{
          "type" => "string",
          "format" => "uri",
          "maxLength" => 500,
          "title" => "API URL",
          "description" => "self-managed: https://<host>/api/v4"
        },
        "token" => %{
          "type" => "string",
          "maxLength" => 400,
          "writeOnly" => true,
          "title" => "Access token",
          "description" => "project, group or personal access token with api (or read_api) scope"
        }
      },
      "required" => ["token"]
    }

  @impl Ket.Forges.Forge
  def base(inst), do: HTTP.base(inst, @default)

  @impl Ket.Forges.Forge
  def auth(%{credentials: %{"token" => t}}) when is_binary(t) and t != "",
    do: {:ok, [{"private-token", t}]}

  def auth(_inst), do: {:error, "no token is set"}

  defp get(inst, path, opts \\ []) do
    with {:ok, h} <- auth(inst), do: HTTP.request("GET", base(inst), path, [headers: h] ++ opts)
  end

  defp paged(inst, path, opts, max) do
    query = Map.merge(%{"per_page" => 100}, opts[:query] || %{})

    with {:ok, h} <- auth(inst),
         do: HTTP.paged(base(inst), path, Keyword.merge(opts, headers: h, query: query), max)
  end

  defp project(repo), do: "/projects/" <> URI.encode_www_form(repo)

  @impl Ket.Forges.Forge
  def repos(inst, opts) do
    with {:ok, list, _} <-
           paged(
             inst,
             "/projects",
             [query: %{"membership" => "true", "simple" => "true"}],
             Keyword.get(opts, :limit, 1000)
           ) do
      {:ok,
       for(
         p <- list,
         do: %{
           full_name: p["path_with_namespace"],
           default_branch: p["default_branch"],
           private: p["visibility"] != "public",
           url: p["web_url"]
         }
       )}
    end
  end

  @impl Ket.Forges.Forge
  def branches(inst, repo, opts) do
    with {:ok, list, _} <-
           paged(
             inst,
             project(repo) <> "/repository/branches",
             [],
             Keyword.get(opts, :limit, 1000)
           ) do
      {:ok,
       for(
         b <- list,
         do: %{name: b["name"], sha: b["commit"]["id"], protected: b["protected"] == true}
       )}
    end
  end

  @impl Ket.Forges.Forge
  def tags(inst, repo, opts) do
    with {:ok, list, _} <-
           paged(inst, project(repo) <> "/repository/tags", [], Keyword.get(opts, :limit, 300)) do
      {:ok,
       for(
         t <- list,
         do: %{
           name: t["name"],
           sha: t["commit"]["id"],
           message: t["message"],
           date: GitHub.parse_time(t["created_at"] || t["commit"]["created_at"])
         }
       )}
    end
  end

  @impl Ket.Forges.Forge
  def releases(inst, repo, opts) do
    case paged(
           inst,
           project(repo) <> "/releases",
           [etag: opts[:etag]],
           Keyword.get(opts, :limit, 300)
         ) do
      {:ok, list, meta} -> {:ok, Enum.map(list, &release(&1, base(inst))), meta.etag}
      other -> other
    end
  end

  @doc false
  def release(r, api_base) do
    released = GitHub.parse_time(r["released_at"])

    %{
      id: r["tag_name"],
      tag: r["tag_name"],
      name: r["name"],
      notes: r["description"],
      sha: get_in(r, ["commit", "id"]),
      commitish: get_in(r, ["commit", "id"]),
      url: get_in(r, ["_links", "self"]) || r["url"],
      released_at: released,
      prerelease: r["upcoming_release"] == true,
      draft: false,
      assets:
        for(
          l <- get_in(r, ["assets", "links"]) || [],
          do: %{
            id: to_string(l["id"]),
            name: l["name"],
            size: nil,
            url: l["direct_asset_url"] || l["url"],
            digest: nil,
            same_host: same_host?(l["direct_asset_url"] || l["url"], api_base)
          }
        )
    }
  end

  defp same_host?(url, base) when is_binary(url), do: URI.parse(url).host == URI.parse(base).host
  defp same_host?(_url, _base), do: false

  @impl Ket.Forges.Forge
  def tag_sha(inst, repo, tag) do
    case get(inst, project(repo) <> "/repository/tags/" <> URI.encode_www_form(tag)) do
      {:ok, %{body: %{"commit" => %{"id" => sha}}}} -> {:ok, sha}
      {:ok, _} -> {:ok, nil}
      error -> error
    end
  end

  @impl Ket.Forges.Forge
  def ci_artifacts(inst, repo, opts) do
    with {:ok, jobs, _} <-
           paged(
             inst,
             project(repo) <> "/jobs",
             [query: %{"scope[]" => "success"}],
             Keyword.get(opts, :runs, 100)
           ) do
      {:ok,
       for(
         j <- jobs,
         is_map(j["artifacts_file"]),
         newer?(j["id"], opts[:after]),
         opts[:branch] in [nil, j["ref"]],
         do: %{
           id: to_string(j["id"]),
           name: j["name"],
           size: j["artifacts_file"]["size"],
           url: base(inst) <> project(repo) <> "/jobs/#{j["id"]}/artifacts",
           # the job id: the cursor of the next poll (`after:`)
           run_id: to_string(j["id"]),
           workflow: nil,
           job: j["name"],
           branch: j["ref"],
           sha: get_in(j, ["commit", "id"]),
           expired: expired?(j["artifacts_expire_at"]),
           digest: nil
         }
       )}
    end
  end

  defp newer?(_id, nil), do: true
  defp newer?(id, after_id), do: id > String.to_integer(to_string(after_id))

  defp expired?(nil), do: false

  defp expired?(at) do
    case GitHub.parse_time(at) do
      nil -> false
      dt -> DateTime.compare(dt, DateTime.utc_now()) == :lt
    end
  end

  @impl Ket.Forges.Forge
  def compare(_inst, _repo, nil, _head), do: {:ok, [], false}

  def compare(inst, repo, base, head) do
    case get(inst, project(repo) <> "/repository/compare", query: %{"from" => base, "to" => head}) do
      {:ok, %{body: %{"commits" => list} = b}} ->
        commits = list |> Enum.reverse() |> Enum.take(1000) |> Enum.map(&commit/1)
        {:ok, commits, length(list) > 1000 or b["compare_timeout"] == true}

      {:ok, _} ->
        {:ok, [], false}

      error ->
        error
    end
  end

  defp commit(c),
    do: %{
      sha: c["id"],
      parent_sha: List.first(c["parent_ids"] || []),
      author_name: c["author_name"],
      author_email: c["author_email"],
      authored_at: GitHub.parse_time(c["authored_date"] || c["created_at"]),
      message: GitHub.first_line(c["title"] || c["message"]),
      url: c["web_url"]
    }

  @impl Ket.Forges.Forge
  def commit_paths(inst, repo, sha) do
    with {:ok, list, _} <-
           paged(inst, project(repo) <> "/repository/commits/#{sha}/diff", [], 300) do
      {:ok, Enum.map(list, &(&1["new_path"] || &1["old_path"]))}
    end
  end

  @impl Ket.Integrations.Kind
  def health(inst, _opts) do
    with {:ok, %{body: b}} <- get(inst, "/personal_access_tokens/self") do
      expiry(b["expires_at"], Date.utc_today())
    end
  end

  @doc false
  # `:ok`, `{:degraded, msg}` within 14 days of the expiry, `{:error, msg}` once expired
  def expiry(nil, _today), do: :ok

  def expiry(date, today) do
    case Date.from_iso8601(date) do
      {:ok, d} ->
        days = Date.diff(d, today)

        cond do
          days < 0 ->
            {:error, "the GitLab token expired on #{date}"}

          days <= @warn_days ->
            {:degraded, "the GitLab token expires on #{date} (in #{days} days)"}

          true ->
            :ok
        end

      _ ->
        :ok
    end
  end

  @impl Ket.Forges.Forge
  def check(inst) do
    case get(inst, "/personal_access_tokens/self") do
      {:ok, %{body: b}} -> %{scopes: b["scopes"] || [], expires_at: b["expires_at"]}
      _ -> %{}
    end
  end

  # --- webhooks ---------------------------------------------------------------------------------------------------

  @impl Ket.Forges.Forge
  def repo_of(body), do: get_in(body, ["project", "path_with_namespace"])

  @impl Ket.Forges.Forge
  def events(headers, nil) do
    if headers["x-gitlab-event"] in [
         "Release Hook",
         "Tag Push Hook",
         "Deployment Hook",
         "Job Hook"
       ],
       do: [:sync],
       else: []
  end

  def events(headers, body), do: event(headers["x-gitlab-event"], body)

  defp event("Release Hook", %{"action" => "delete"} = b), do: [{:release_deleted, b["tag"]}]

  defp event("Release Hook", b),
    do: [{:release, release(Map.put(b, "tag_name", b["tag"]), b["url"] || "")}]

  defp event("Tag Push Hook", _b), do: [:sync]

  defp event("Deployment Hook", %{"status" => "success"} = b),
    do: [
      {:deployment,
       %{
         environment: b["environment"],
         sha: b["sha"],
         url: b["environment_external_url"] || b["deployable_url"],
         at: gitlab_time(b["status_changed_at"])
       }}
    ]

  defp event("Job Hook", %{"build_status" => "success"} = b),
    do: [
      {:ci_success,
       %{branch: b["ref"], sha: b["sha"], run_id: to_string(b["pipeline_id"]), at: nil}}
    ]

  defp event(_type, _b), do: []

  # GitLab hook times look like "2026-11-30 10:00:00 UTC" or ISO 8601
  defp gitlab_time(nil), do: nil

  defp gitlab_time(s) do
    GitHub.parse_time(s) ||
      GitHub.parse_time(
        s
        |> String.replace(" UTC", "Z")
        |> String.replace(" ", "T", global: false)
      )
  end
end
