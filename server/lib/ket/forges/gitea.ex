defmodule Ket.Forges.Gitea do
  @moduledoc """
  Kinds `gitea` and `forgejo` (incl. Codeberg, 14 §4.1): `base_url` `https://<host>/api/v1`, a token sent as
  `Authorization: token <t>`. `integrations.test` reads `/version` (Forgejo answers e.g. `17.0.2+gitea-1.22.0`).
  Actions artifacts need Gitea ≥ 1.24 or Forgejo ≥ v16; an older server answers 404 and the source says so.
  Forgejo signs with `X-Forgejo-Signature` (and `X-Gitea-Signature`); its CI events are `action_run_success`.
  """
  use Ket.Forges.Forge, kind: "gitea"

  alias Ket.Forges.{Forge, GitHub, HTTP, Releases}

  @impl Ket.Integrations.Kind
  def meta,
    do: %{
      title: "Gitea",
      category: :forges,
      description: "Releases, assets and Actions artifacts from Gitea repositories.",
      inbound: [scheme: :gitea, oversize: :trigger],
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
          "description" => "https://<host>/api/v1"
        },
        "token" => %{
          "type" => "string",
          "maxLength" => 400,
          "writeOnly" => true,
          "title" => "Access token"
        }
      },
      "required" => ["base_url", "token"]
    }

  @impl Ket.Forges.Forge
  def base(inst), do: HTTP.base(inst, "")

  @impl Ket.Forges.Forge
  def auth(%{credentials: %{"token" => t}}) when is_binary(t) and t != "",
    do: {:ok, [{"authorization", "token " <> t}]}

  def auth(_inst), do: {:error, "no token is set"}

  defp get(inst, path, opts \\ []) do
    with {:ok, h} <- auth(inst), do: HTTP.request("GET", base(inst), path, [headers: h] ++ opts)
  end

  defp paged(inst, path, opts, max) do
    query = Map.merge(%{"limit" => 50}, opts[:query] || %{})

    with {:ok, h} <- auth(inst),
         do: HTTP.paged(base(inst), path, Keyword.merge(opts, headers: h, query: query), max)
  end

  @impl Ket.Forges.Forge
  def repos(inst, opts) do
    with {:ok, list, _} <- paged(inst, "/user/repos", [], Keyword.get(opts, :limit, 1000)) do
      {:ok,
       for(
         r <- list,
         do: %{
           full_name: r["full_name"],
           default_branch: r["default_branch"],
           private: r["private"] == true,
           url: r["html_url"]
         }
       )}
    end
  end

  @impl Ket.Forges.Forge
  def branches(inst, repo, opts) do
    with {:ok, list, _} <-
           paged(inst, "/repos/#{repo}/branches", [], Keyword.get(opts, :limit, 1000)) do
      {:ok,
       for(
         b <- list,
         do: %{
           name: b["name"],
           sha: get_in(b, ["commit", "id"]),
           protected: b["protected"] == true
         }
       )}
    end
  end

  @impl Ket.Forges.Forge
  def tags(inst, repo, opts) do
    with {:ok, list, _} <- paged(inst, "/repos/#{repo}/tags", [], Keyword.get(opts, :limit, 300)) do
      {:ok,
       for(
         t <- list,
         do: %{
           name: t["name"],
           sha: get_in(t, ["commit", "sha"]),
           message: blank(t["message"]),
           date: GitHub.parse_time(get_in(t, ["commit", "created"]))
         }
       )}
    end
  end

  defp blank(""), do: nil
  defp blank(s), do: s

  @impl Ket.Forges.Forge
  def releases(inst, repo, opts) do
    case paged(
           inst,
           "/repos/#{repo}/releases",
           [etag: opts[:etag]],
           Keyword.get(opts, :limit, 300)
         ) do
      {:ok, list, meta} -> {:ok, Enum.map(list, &release/1), meta.etag}
      other -> other
    end
  end

  @doc false
  def release(r),
    do: %{
      id: to_string(r["id"]),
      tag: r["tag_name"],
      name: r["name"],
      notes: r["body"],
      sha: nil,
      commitish: r["target_commitish"],
      url: r["html_url"],
      released_at: GitHub.parse_time(r["published_at"]),
      prerelease: r["prerelease"] == true,
      draft: r["draft"] == true,
      assets:
        for(
          a <- r["assets"] || [],
          do: %{
            id: to_string(a["id"]),
            name: a["name"],
            size: a["size"],
            url: a["browser_download_url"],
            digest: nil
          }
        )
    }

  @impl Ket.Forges.Forge
  def tag_sha(inst, repo, tag) do
    case get(inst, "/repos/#{repo}/tags/" <> URI.encode(tag)) do
      {:ok, %{body: %{"commit" => %{"sha" => sha}}}} -> {:ok, sha}
      {:ok, _} -> {:ok, nil}
      error -> error
    end
  end

  @impl Ket.Forges.Forge
  def ci_artifacts(inst, repo, opts) do
    query = %{"status" => "success"}
    query = if b = opts[:branch], do: Map.put(query, "branch", b), else: query

    case paged(
           inst,
           "/repos/#{repo}/actions/runs",
           [query: query, items: &Map.get(&1, "workflow_runs", [])],
           Keyword.get(opts, :runs, 20)
         ) do
      {:ok, runs, _} ->
        runs
        |> Enum.filter(
          &(opts[:after] == nil or &1["id"] > String.to_integer(to_string(opts[:after])))
        )
        |> HTTP.collect(&run_artifacts(inst, repo, &1))

      {:error, "HTTP 404" <> _} ->
        {:error, "this server has no Actions artifacts API (Gitea 1.24 or Forgejo v16 and later)"}

      error ->
        error
    end
  end

  defp run_artifacts(inst, repo, run) do
    case get(inst, "/repos/#{repo}/actions/runs/#{run["id"]}/artifacts") do
      {:ok, %{body: %{"artifacts" => list}}} ->
        {:ok,
         for(
           a <- list,
           do: %{
             id: to_string(a["id"]),
             name: a["name"],
             size: a["size_in_bytes"],
             url: base(inst) <> "/repos/#{repo}/actions/artifacts/#{a["id"]}/zip",
             run_id: to_string(run["id"]),
             workflow: Path.basename(run["path"] || ""),
             job: nil,
             branch: run["head_branch"],
             sha: run["head_sha"],
             expired: a["expired"] == true,
             digest: nil
           }
         )}

      {:ok, _} ->
        {:ok, []}

      error ->
        error
    end
  end

  @impl Ket.Forges.Forge
  def compare(_inst, _repo, nil, _head), do: {:ok, [], false}

  def compare(inst, repo, base, head) do
    case get(inst, "/repos/#{repo}/compare/#{base}...#{head}") do
      {:ok, %{body: %{"commits" => list}}} ->
        commits = list |> Enum.reverse() |> Enum.take(1000) |> Enum.map(&commit/1)
        {:ok, commits, length(list) > 1000}

      {:ok, _} ->
        {:ok, [], false}

      error ->
        error
    end
  end

  defp commit(c),
    do: %{
      sha: c["sha"],
      parent_sha: get_in(c, ["parents", Access.at(0), "sha"]),
      author_name: get_in(c, ["commit", "author", "name"]),
      author_email: get_in(c, ["commit", "author", "email"]),
      committer_email: get_in(c, ["commit", "committer", "email"]),
      author: GitHub.account(c["author"]),
      committer: GitHub.account(c["committer"]),
      authored_at: GitHub.parse_time(get_in(c, ["commit", "author", "date"])),
      message: GitHub.first_line(get_in(c, ["commit", "message"])),
      url: c["html_url"]
    }

  @impl Ket.Forges.Forge
  def commit_paths(inst, repo, sha) do
    case get(inst, "/repos/#{repo}/git/commits/#{sha}") do
      {:ok, %{body: %{"files" => files}}} when is_list(files) ->
        {:ok, Enum.map(files, & &1["filename"])}

      {:ok, _} ->
        {:ok, []}

      error ->
        error
    end
  end

  @impl Ket.Forges.Forge
  def check(inst) do
    case get(inst, "/version") do
      {:ok, %{body: %{"version" => v}}} -> %{version: v}
      _ -> %{}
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
    with {:ok, %{body: b}} <- get(inst, "/repos/#{repo}") do
      {:ok,
       %{clone_url: b["clone_url"], web_url: b["html_url"], default_branch: b["default_branch"]}}
    end
  end

  # the token is the password; the server ignores the user name then
  @impl Ket.Forges.Forge
  def git_auth(inst) do
    with {:ok, [{_, "token " <> token}]} <- auth(inst), do: {:ok, {"x-access-token", token}}
  end

  @impl Ket.Forges.Forge
  def protection(inst, repo, branch) do
    rules =
      inst
      |> paged("/repos/#{repo}/branch_protections", [], 500)
      |> Forge.rules()
      |> Enum.filter(&Releases.glob?(&1["rule_name"] || &1["branch_name"] || "", branch))

    {:ok,
     %{
       review: Enum.any?(rules, &(&1["enable_push"] == false)),
       signed: Enum.any?(rules, &(&1["require_signed_commits"] == true))
     }}
  end

  @impl Ket.Forges.Forge
  def set_default_branch(inst, repo, branch),
    do: send_json(inst, "PATCH", "/repos/#{repo}", %{default_branch: branch})

  @impl Ket.Forges.Forge
  def ensure_webhook(inst, repo, hook) do
    path = "/repos/#{repo}/hooks"

    body = %{
      type: inst.kind,
      active: true,
      events: ~w(push create release pull_request pull_request_sync pull_request_review_approved
           pull_request_review_rejected workflow_run),
      config: %{url: hook.url, secret: hook.secret, content_type: "json"}
    }

    inst |> paged(path, [], 500) |> Forge.hook(hook.url, fn -> post(inst, path, body) end)
  end

  @impl Ket.Forges.Forge
  def protect_branch(inst, repo, branch, review) do
    path = "/repos/#{repo}/branch_protections"

    with {:ok, rules, _} <- paged(inst, path, [], 500) do
      if Enum.any?(rules, &((&1["rule_name"] || &1["branch_name"]) == branch)),
        do: {:ok, :exists},
        else:
          post(inst, path, %{
            rule_name: branch,
            branch_name: branch,
            enable_push: not review,
            required_approvals: if(review, do: 1, else: 0)
          })
    end
  end

  # several files in one commit; the server refuses a file whose blob is not `sha` any more
  @impl Ket.Forges.Forge
  def commit_files(inst, repo, c) do
    files =
      for f <- c.files do
        op = %{path: f.path, operation: operation(f)}
        op = if f.old, do: Map.put(op, :sha, f.old), else: op
        if f.content, do: Map.put(op, :content, Base.encode64(f.content)), else: op
      end

    body = %{message: c.message, author: c.author, files: files}

    # a new branch starts at a commit, which the API takes as `branch`
    body =
      if c.create,
        do: Map.merge(body, %{branch: c.parent, new_branch: c.branch}),
        else: Map.put(body, :branch, c.branch)

    case post(inst, "/repos/#{repo}/contents", body) do
      {:ok, %{body: %{"commit" => %{"sha" => sha}}}} -> {:ok, sha}
      {:ok, _} -> {:error, "unexpected answer of the contents API"}
      error -> error
    end
  end

  defp operation(%{content: nil}), do: "delete"
  defp operation(%{old: nil}), do: "create"
  defp operation(_), do: "update"

  @impl Ket.Forges.Forge
  def create_pr(inst, repo, pr) do
    body = %{title: pr.title, body: pr.body, head: pr.source, base: pr.target}

    with {:ok, %{body: b}} <- post(inst, "/repos/#{repo}/pulls", body),
         do: {:ok, %{number: b["number"], url: b["html_url"]}}
  end

  # --- pull requests (14 §7.5) ---------------------------------------------------------------------------------------

  @impl Ket.Forges.Forge
  def pulls(inst, repo, opts) do
    with {:ok, list, _} <-
           paged(
             inst,
             "/repos/#{repo}/pulls",
             [query: %{"state" => "open"}],
             Keyword.get(opts, :limit, 1000)
           ),
         do: {:ok, Enum.map(list, &pull_of/1)}
  end

  @impl Ket.Forges.Forge
  def pull(inst, repo, number, _opts) do
    with {:ok, %{body: b}} <- get(inst, "/repos/#{repo}/pulls/#{number}"), do: {:ok, pull_of(b)}
  end

  defp pull_of(p) do
    merged? = p["merged"] == true

    %{
      number: p["number"],
      url: p["html_url"],
      title: p["title"],
      state: if(merged?, do: :merged, else: String.to_existing_atom(p["state"])),
      draft: p["draft"] == true,
      fork: get_in(p, ["head", "repo_id"]) != get_in(p, ["base", "repo_id"]),
      source: get_in(p, ["head", "ref"]),
      target: get_in(p, ["base", "ref"]),
      sha: get_in(p, ["head", "sha"]),
      author: GitHub.account(p["user"]),
      merge_sha: if(merged?, do: p["merge_commit_sha"]),
      merged_by: GitHub.account(p["merged_by"]),
      merge_base: p["merge_base"],
      version: nil
    }
  end

  @impl Ket.Forges.Forge
  def reviews(inst, repo, pull) do
    states = %{"APPROVED" => :approved, "REQUEST_CHANGES" => :changes_requested}

    with {:ok, list, _} <- paged(inst, "/repos/#{repo}/pulls/#{pull.number}/reviews", [], 1000) do
      {:ok,
       Forge.verdicts(
         for r <- Enum.sort_by(list, & &1["id"]),
             state = states[r["state"]],
             user = GitHub.account(r["user"]) do
           %{
             user: user,
             state: if(r["dismissed"] == true, do: :dismissed, else: state),
             sha: r["commit_id"],
             at: GitHub.parse_time(r["submitted_at"])
           }
         end
       )}
    end
  end

  @impl Ket.Forges.Forge
  def merge_base(_inst, _repo, %{merge_base: sha}) when is_binary(sha) and sha != "",
    do: {:ok, sha}

  def merge_base(_inst, _repo, _pull),
    do: {:error, "the server does not say where the branch left the target"}

  # `email` is the account's when its owner shows it, else a noreply address
  @impl Ket.Forges.Forge
  def user(inst, %{login: login}) do
    with {:ok, %{body: b}} <-
           get(inst, "/users/#{URI.encode(login || "", &URI.char_unreserved?/1)}") do
      case GitHub.account(b) do
        nil -> {:error, "the server has no user #{login}"}
        u -> {:ok, u}
      end
    end
  end

  @impl Ket.Forges.Forge
  def approve(inst, repo, pull) do
    body = %{event: "APPROVED", commit_id: pull.sha, body: "Approved in Ket."}
    post(inst, "/repos/#{repo}/pulls/#{pull.number}/reviews", body)
  end

  @impl Ket.Forges.Forge
  def merge(inst, repo, pull, method) do
    with {:ok, style} <- merge_style(inst, repo, method),
         {:ok, _} <-
           post(inst, "/repos/#{repo}/pulls/#{pull.number}/merge", %{
             Do: style,
             head_commit_id: pull.sha
           }),
         do: {:ok, nil}
  end

  defp merge_style(inst, repo, nil) do
    with {:ok, %{body: b}} <- get(inst, "/repos/#{repo}"),
         do: {:ok, b["default_merge_style"] || "merge"}
  end

  defp merge_style(_inst, _repo, method), do: {:ok, method}

  @impl Ket.Forges.Forge
  def close_pull(inst, repo, pull),
    do: send_json(inst, "PATCH", "/repos/#{repo}/pulls/#{pull.number}", %{state: "closed"})

  @impl Ket.Forges.Forge
  def post_status(inst, repo, sha, s) do
    body = %{
      context: s.context,
      state: s.state,
      description: Forge.cut(s.description, 255),
      target_url: s.url
    }

    post(inst, "/repos/#{repo}/statuses/#{sha}", body)
  end

  # --- webhooks ---------------------------------------------------------------------------------------------------

  @impl Ket.Forges.Forge
  def repo_of(body), do: get_in(body, ["repository", "full_name"])

  @impl Ket.Forges.Forge
  def events(headers, body),
    do: event(headers["x-forgejo-event"] || headers["x-gitea-event"], body)

  defp event("pull_request" <> _, nil), do: [:sync]

  defp event(type, nil)
       when type in ~w(release create push workflow_run action_run_success),
       do: [:sync]

  defp event("release", %{"action" => "deleted", "release" => r}),
    do: [{:release_deleted, r["tag_name"]}]

  defp event("release", %{"release" => r}), do: [{:release, release(r)}]
  defp event("create", %{"ref_type" => "tag"}), do: [:sync]
  defp event("push", %{"ref" => "refs/tags/" <> _}), do: [:sync]

  defp event("push", %{"ref" => "refs/heads/" <> branch} = b) do
    user = GitHub.account(b["sender"] || b["pusher"])
    [{:push, %{branch: branch, sha: b["after"], user: user}}]
  end

  # pull_request, pull_request_sync, pull_request_review_approved, pull_request_approved, ...
  defp event("pull_request" <> _, %{"pull_request" => %{"number" => n}}), do: [{:pull_request, n}]

  defp event("workflow_run", %{
         "action" => "completed",
         "workflow_run" => %{"conclusion" => "success"} = r
       }),
       do: ci(r["head_branch"], r["head_sha"], r["id"], r["updated_at"])

  # Forgejo: `action_run_success` carries the run (`prettyref` is the branch)
  defp event("action_run_success", %{"run" => r}),
    do: ci(r["prettyref"] || r["ref"], r["commit_sha"], r["id"], r["updated"])

  defp event(_type, _body), do: []

  # no deployment objects: a green run on a mapped branch is the deploy marker (14 §5.2)
  defp ci(branch, sha, id, at) do
    run = %{branch: branch, sha: sha, run_id: to_string(id), at: GitHub.parse_time(at)}
    [{:ci_success, run}, {:deployment, %{environment: branch, sha: sha, url: nil, at: run.at}}]
  end
end

defmodule Ket.Forges.Forgejo do
  @moduledoc "Kind `forgejo` (incl. Codeberg): the Gitea client (`Ket.Forges.Gitea`) under its own title."
  use Ket.Forges.Forge, kind: "forgejo"

  alias Ket.Forges.Gitea

  @impl Ket.Integrations.Kind
  def meta,
    do: %{
      title: "Forgejo",
      category: :forges,
      description:
        "Releases, assets and Actions artifacts from Forgejo repositories, including Codeberg.",
      inbound: [scheme: :gitea, oversize: :trigger],
      docs: "docs/guides/forges.md"
    }

  @impl Ket.Integrations.Kind
  def config_schema do
    put_in(
      Gitea.config_schema(),
      ["properties", "base_url", "description"],
      "https://<host>/api/v1 (Codeberg: https://codeberg.org/api/v1)"
    )
  end

  @impl Ket.Forges.Forge
  defdelegate base(inst), to: Gitea
  @impl Ket.Forges.Forge
  defdelegate auth(inst), to: Gitea
  @impl Ket.Forges.Forge
  defdelegate repos(inst, opts), to: Gitea
  @impl Ket.Forges.Forge
  defdelegate branches(inst, repo, opts), to: Gitea
  @impl Ket.Forges.Forge
  defdelegate tags(inst, repo, opts), to: Gitea
  @impl Ket.Forges.Forge
  defdelegate releases(inst, repo, opts), to: Gitea
  @impl Ket.Forges.Forge
  defdelegate tag_sha(inst, repo, tag), to: Gitea
  @impl Ket.Forges.Forge
  defdelegate ci_artifacts(inst, repo, opts), to: Gitea
  @impl Ket.Forges.Forge
  defdelegate compare(inst, repo, base, head), to: Gitea
  @impl Ket.Forges.Forge
  defdelegate commit_paths(inst, repo, sha), to: Gitea
  @impl Ket.Forges.Forge
  defdelegate check(inst), to: Gitea
  @impl Ket.Forges.Forge
  defdelegate remote(inst, repo), to: Gitea
  @impl Ket.Forges.Forge
  defdelegate git_auth(inst), to: Gitea
  @impl Ket.Forges.Forge
  defdelegate protection(inst, repo, branch), to: Gitea
  @impl Ket.Forges.Forge
  defdelegate commit_files(inst, repo, commit), to: Gitea
  @impl Ket.Forges.Forge
  defdelegate create_pr(inst, repo, pr), to: Gitea
  @impl Ket.Forges.Forge
  defdelegate pulls(inst, repo, opts), to: Gitea
  @impl Ket.Forges.Forge
  defdelegate pull(inst, repo, number, opts), to: Gitea
  @impl Ket.Forges.Forge
  defdelegate reviews(inst, repo, pull), to: Gitea
  @impl Ket.Forges.Forge
  defdelegate merge_base(inst, repo, pull), to: Gitea
  @impl Ket.Forges.Forge
  defdelegate user(inst, user), to: Gitea
  @impl Ket.Forges.Forge
  defdelegate approve(inst, repo, pull), to: Gitea
  @impl Ket.Forges.Forge
  defdelegate merge(inst, repo, pull, method), to: Gitea
  @impl Ket.Forges.Forge
  defdelegate close_pull(inst, repo, pull), to: Gitea
  @impl Ket.Forges.Forge
  defdelegate post_status(inst, repo, sha, status), to: Gitea
  @impl Ket.Forges.Forge
  defdelegate set_default_branch(inst, repo, branch), to: Gitea
  @impl Ket.Forges.Forge
  defdelegate ensure_webhook(inst, repo, hook), to: Gitea
  @impl Ket.Forges.Forge
  defdelegate protect_branch(inst, repo, branch, review), to: Gitea
  @impl Ket.Forges.Forge
  defdelegate repo_of(body), to: Gitea
  @impl Ket.Forges.Forge
  defdelegate events(headers, body), to: Gitea
end
