defmodule Ket.Forges.GitLab do
  @moduledoc """
  Kind `gitlab` (14 §4.1): gitlab.com and self-managed (`base_url` `https://<host>/api/v4`) with a project, group
  or personal access token (`PRIVATE-TOKEN`). Health reads the token's own expiry (`GET /personal_access_tokens/self`,
  also answered for project and group tokens) and turns the install `degraded` 14 days before it, failing once it
  expired. Webhooks: the Standard Webhooks signing token when the hook has one, else `X-Gitlab-Token`.
  CI artifacts are job artifacts: the archive (`/jobs/:id/artifacts`) or one file by path.
  """
  use Ket.Forges.Forge, kind: "gitlab"

  alias Ket.Forges.{Forge, GitHub, HTTP, Releases}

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
      committer_email: c["committer_email"],
      author: noreply(c["author_email"]),
      committer: noreply(c["committer_email"]),
      authored_at: GitHub.parse_time(c["authored_date"] || c["created_at"]),
      message: GitHub.first_line(c["title"] || c["message"]),
      url: c["web_url"]
    }

  # a commit names no account here, but the private address GitLab gives one starts with its id
  defp noreply(email) do
    case Regex.run(~r/^(\d+)-(.+)@users\.noreply\./, email || "") do
      [_, id, login] -> %{id: id, login: login, email: nil}
      nil -> nil
    end
  end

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
      {:ok, %{body: b}} ->
        scopes = b["scopes"] || []
        api? = "api" in scopes

        %{
          scopes: scopes,
          expires_at: b["expires_at"],
          writes: %{
            "push" => "write_repository" in scopes,
            "open_pull_requests" => api?,
            "post_statuses" => api?
          }
        }

      _ ->
        %{}
    end
  end

  # --- writes (14 §7.3) --------------------------------------------------------------------------------------------

  defp post(inst, path, json), do: send_json(inst, "POST", path, json)

  defp send_json(inst, method, path, json) do
    with {:ok, h} <- auth(inst),
         do: HTTP.request(method, base(inst), path, headers: h, json: json, tries: 1)
  end

  @impl Ket.Forges.Forge
  def remote(inst, repo) do
    with {:ok, %{body: b}} <- get(inst, project(repo)) do
      {:ok,
       %{
         clone_url: b["http_url_to_repo"],
         web_url: b["web_url"],
         default_branch: b["default_branch"]
       }}
    end
  end

  @impl Ket.Forges.Forge
  def git_auth(inst) do
    with {:ok, [{_, token}]} <- auth(inst), do: {:ok, {"oauth2", token}}
  end

  # `push_access_levels` with nothing but "No one" (0) means merge requests only; other levels depend on the token's
  # role, which the push itself finds out. Push rules exist on Premium only (404 elsewhere)
  @impl Ket.Forges.Forge
  def protection(inst, repo, branch) do
    rules =
      inst
      |> paged(project(repo) <> "/protected_branches", [], 500)
      |> Forge.rules()
      |> Enum.filter(&Releases.glob?(&1["name"], branch))

    signed =
      case get(inst, project(repo) <> "/push_rule", tries: 1) do
        {:ok, %{body: %{"reject_unsigned_commits" => true}}} -> true
        _ -> false
      end

    {:ok, %{review: rules != [] and Enum.all?(rules, &no_one?/1), signed: signed}}
  end

  @impl Ket.Forges.Forge
  def set_default_branch(inst, repo, branch),
    do: send_json(inst, "PUT", project(repo), %{default_branch: branch})

  @impl Ket.Forges.Forge
  def ensure_webhook(inst, repo, hook) do
    path = project(repo) <> "/hooks"

    body = %{
      url: hook.url,
      token: hook.secret,
      push_events: true,
      tag_push_events: true,
      merge_requests_events: true,
      releases_events: true,
      deployment_events: true,
      pipeline_events: true,
      job_events: true,
      enable_ssl_verification: true
    }

    inst |> paged(path, [], 500) |> Forge.hook(hook.url, fn -> post(inst, path, body) end)
  end

  # 0: no one pushes, 40: maintainers merge
  @impl Ket.Forges.Forge
  def protect_branch(inst, repo, branch, review) do
    path = project(repo) <> "/protected_branches"

    with {:ok, rules, _} <- paged(inst, path, [], 500) do
      if Enum.any?(rules, &(&1["name"] == branch)),
        do: {:ok, :exists},
        else:
          post(inst, path, %{
            name: branch,
            push_access_level: if(review, do: 0, else: 40),
            merge_access_level: 40,
            allow_force_push: false
          })
    end
  end

  defp no_one?(%{"push_access_levels" => levels}),
    do: Enum.all?(levels, &(&1["access_level"] == 0 and is_nil(&1["user_id"])))

  defp no_one?(_rule), do: false

  # the Commits API checks each changed file against the commit that last touched it, not the branch head
  @impl Ket.Forges.Forge
  def commit_files(inst, repo, c) do
    body = %{
      branch: c.branch,
      commit_message: c.message,
      author_name: c.author.name,
      author_email: c.author.email
    }

    body = if c.create, do: Map.put(body, :start_sha, c.parent), else: body

    with {:ok, actions} <- HTTP.collect(c.files, &actions(inst, repo, c.parent, &1)),
         {:ok, %{body: %{"id" => sha}}} <-
           post(inst, project(repo) <> "/repository/commits", Map.put(body, :actions, actions)) do
      {:ok, sha}
    else
      {:ok, _} -> {:error, "unexpected answer of the Commits API"}
      error -> error
    end
  end

  defp actions(inst, repo, parent, f) do
    with {:ok, last} <- last_commit(inst, repo, parent, f) do
      base = %{file_path: f.path, last_commit_id: last}

      {:ok,
       if f.content == nil do
         [Map.put(base, :action, "delete")]
       else
         write =
           Map.merge(base, %{
             action: if(f.old, do: "update", else: "create"),
             content: Base.encode64(f.content),
             encoding: "base64"
           })

         if f.mode == "100755",
           do: [write, %{action: "chmod", file_path: f.path, execute_filemode: true}],
           else: [write]
       end}
    end
  end

  defp last_commit(_inst, _repo, _parent, %{old: nil}), do: {:ok, nil}

  defp last_commit(inst, repo, parent, f) do
    path = "#{project(repo)}/repository/files/#{URI.encode_www_form(f.path)}"

    case get(inst, path, query: %{"ref" => parent}) do
      {:ok, %{body: %{"last_commit_id" => id}}} -> {:ok, id}
      {:ok, _} -> {:ok, nil}
      error -> error
    end
  end

  @impl Ket.Forges.Forge
  def create_pr(inst, repo, pr) do
    body = %{
      title: pr.title,
      description: pr.body,
      source_branch: pr.source,
      target_branch: pr.target,
      remove_source_branch: true
    }

    with {:ok, %{body: b}} <- post(inst, project(repo) <> "/merge_requests", body),
         do: {:ok, %{number: b["iid"], url: b["web_url"]}}
  end

  # --- merge requests (14 §7.5) --------------------------------------------------------------------------------------

  defp mr(repo, number), do: "#{project(repo)}/merge_requests/#{number}"

  @impl Ket.Forges.Forge
  def pulls(inst, repo, opts) do
    with {:ok, list, _} <-
           paged(
             inst,
             project(repo) <> "/merge_requests",
             [query: %{"state" => "opened"}],
             Keyword.get(opts, :limit, 1000)
           ),
         do: {:ok, Enum.map(list, &pull_of/1)}
  end

  @impl Ket.Forges.Forge
  def pull(inst, repo, number, _opts) do
    with {:ok, %{body: b}} <- get(inst, mr(repo, number)), do: {:ok, pull_of(b)}
  end

  defp pull_of(m) do
    state = Map.get(%{"merged" => :merged, "closed" => :closed}, m["state"], :open)

    %{
      number: m["iid"],
      url: m["web_url"],
      title: m["title"],
      state: state,
      draft: m["draft"] == true,
      fork: m["source_project_id"] != m["target_project_id"],
      source: m["source_branch"],
      target: m["target_branch"],
      sha: m["sha"],
      author: account(m["author"]),
      # a fast-forward merge makes no commit: the head itself is on the target branch
      merge_sha:
        if(state == :merged, do: m["merge_commit_sha"] || m["squash_commit_sha"] || m["sha"]),
      merged_by: account(m["merge_user"] || m["merged_by"]),
      merge_base: get_in(m, ["diff_refs", "base_sha"]),
      version: nil
    }
  end

  defp account(%{"id" => id, "username" => login} = u) do
    email = u["public_email"]
    %{id: to_string(id), login: login, email: if(email in [nil, ""], do: nil, else: email)}
  end

  defp account(_), do: nil

  # GitLab does not say which commit was approved: an approval is the head's when it came after the head did
  @impl Ket.Forges.Forge
  def reviews(inst, repo, pull) do
    with {:ok, %{body: approvals}} <- get(inst, mr(repo, pull.number) <> "/approvals"),
         {:ok, versions, _} <- paged(inst, mr(repo, pull.number) <> "/versions", [], 1000) do
      since =
        for %{"head_commit_sha" => sha, "created_at" => at} <- versions,
            sha == pull.sha,
            time = GitHub.parse_time(at),
            do: time

      # the newest: after a force-push back to the head an approval of what was there in between is not the head's
      since = Enum.max(since, DateTime, fn -> nil end)

      approved =
        for a <- approvals["approved_by"] || [], user = account(a["user"]) do
          at = GitHub.parse_time(a["approved_at"])
          current? = since != nil and at != nil and DateTime.compare(at, since) != :lt
          %{user: user, state: :approved, sha: if(current?, do: pull.sha), at: at}
        end

      {:ok, approved ++ change_requests(inst, repo, pull)}
    end
  end

  # reviewer states exist on newer versions only
  defp change_requests(inst, repo, pull) do
    case get(inst, mr(repo, pull.number) <> "/reviewers", tries: 1) do
      {:ok, %{body: list}} when is_list(list) ->
        for %{"state" => "requested_changes"} = r <- list, user = account(r["user"]) do
          %{user: user, state: :changes_requested, sha: nil, at: nil}
        end

      _ ->
        []
    end
  end

  # lists come without diff_refs
  @impl Ket.Forges.Forge
  def merge_base(_inst, _repo, %{merge_base: sha}) when is_binary(sha), do: {:ok, sha}

  def merge_base(inst, repo, pull) do
    case pull(inst, repo, pull.number, []) do
      {:ok, %{merge_base: sha}} when is_binary(sha) -> {:ok, sha}
      {:ok, _} -> {:error, "GitLab is still preparing the merge request's diff"}
      error -> error
    end
  end

  # `public_email` is one the user confirmed; only the account's own page has it
  @impl Ket.Forges.Forge
  def user(inst, %{id: nil, login: login}) do
    case get(inst, "/users", query: %{"username" => login || ""}) do
      {:ok, %{body: [%{"id" => id} | _]}} -> user(inst, %{id: to_string(id), login: login})
      {:ok, _} -> {:error, "GitLab has no user #{login}"}
      error -> error
    end
  end

  def user(inst, %{id: id}) do
    with {:ok, %{body: b}} <- get(inst, "/users/#{URI.encode(id)}") do
      case account(b) do
        nil -> {:error, "GitLab has no user #{id}"}
        u -> {:ok, u}
      end
    end
  end

  @impl Ket.Forges.Forge
  def approve(inst, repo, pull),
    do: post(inst, mr(repo, pull.number) <> "/approve", %{sha: pull.sha})

  @impl Ket.Forges.Forge
  def merge(_inst, _repo, _pull, "rebase"),
    do:
      {:error,
       "GitLab merges the way the project is set up (Settings > Merge requests): leave method out, or use merge or squash"}

  def merge(inst, repo, pull, method) do
    body = %{sha: pull.sha}
    body = if method, do: Map.put(body, :squash, method == "squash"), else: body

    with {:ok, %{body: b}} <- send_json(inst, "PUT", mr(repo, pull.number) <> "/merge", body),
         do: {:ok, pull_of(b).merge_sha}
  end

  @impl Ket.Forges.Forge
  def close_pull(inst, repo, pull),
    do: send_json(inst, "PUT", mr(repo, pull.number), %{state_event: "close"})

  @impl Ket.Forges.Forge
  def post_status(inst, repo, sha, s) do
    body = %{
      name: s.context,
      state: if(s.state in [:failure, :error], do: "failed", else: s.state),
      description: Forge.cut(s.description, 255),
      target_url: s.url
    }

    # the same state twice is refused as a transition
    case post(inst, "#{project(repo)}/statuses/#{sha}", body) do
      {:error, msg} = e -> if msg =~ "Cannot transition status", do: {:ok, nil}, else: e
      ok -> ok
    end
  end

  # --- webhooks ---------------------------------------------------------------------------------------------------

  @impl Ket.Forges.Forge
  def repo_of(body), do: get_in(body, ["project", "path_with_namespace"])

  @impl Ket.Forges.Forge
  def events(headers, nil) do
    if headers["x-gitlab-event"] in [
         "Push Hook",
         "Release Hook",
         "Tag Push Hook",
         "Deployment Hook",
         "Job Hook",
         "Merge Request Hook"
       ],
       do: [:sync],
       else: []
  end

  def events(headers, body), do: event(headers["x-gitlab-event"], body)

  defp event("Release Hook", %{"action" => "delete"} = b), do: [{:release_deleted, b["tag"]}]

  defp event("Release Hook", b),
    do: [{:release, release(Map.put(b, "tag_name", b["tag"]), b["url"] || "")}]

  defp event("Tag Push Hook", _b), do: [:sync]

  defp event("Push Hook", %{"ref" => "refs/heads/" <> branch} = b) do
    user = account(%{"id" => b["user_id"], "username" => b["user_username"]})

    [
      {:push,
       %{branch: branch, sha: b["after"], user: if(b["user_id"] && b["user_username"], do: user)}}
    ]
  end

  defp event("Push Hook", _b), do: [:sync]

  defp event("Merge Request Hook", %{"object_attributes" => %{"iid" => n}}),
    do: [{:pull_request, n}]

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
