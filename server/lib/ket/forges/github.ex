defmodule Ket.Forges.GitHub do
  @moduledoc """
  Kind `github` (14 §4.1): github.com, GitHub Enterprise Cloud and Server (`base_url` `https://<host>/api/v3`).

  Auth `app` (recommended): an RS256 JWT (`iat` − 60 s, `exp` + 9 min, `iss` = client id, else app id) signed with
  the App's private key is exchanged at `POST /app/installations/{id}/access_tokens` for a 1 h installation token.
  The token is kept sealed in the vault on the install's cursor and replaced once less than 10 minutes are left
  (so at 50 min). The installation id comes from the config, the `installation` webhook, or the App's only
  installation. Auth `token`: a fine-grained (or classic) personal access token; check runs need an App.
  `Ket.Forges.GitHubApp` creates the App through the manifest flow.
  """
  use Ket.Forges.Forge, kind: "github"

  alias Ket.Forges.{Forge, HTTP, Tokens}

  @default "https://api.github.com"
  @events ~w(release create push deployment_status workflow_run installation pull_request
             pull_request_review)

  @impl Ket.Integrations.Kind
  def meta,
    do: %{
      title: "GitHub",
      category: :forges,
      description:
        "Releases, deploy markers and debug files from GitHub repositories (GitHub App or token).",
      inbound: [scheme: :github, oversize: :trigger],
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
          "description" => "GitHub Enterprise Server: https://<host>/api/v3"
        },
        "auth" => %{
          "type" => "string",
          "enum" => ["app", "token"],
          "default" => "app",
          "title" => "Auth"
        },
        "app_id" => %{"type" => "string", "maxLength" => 40, "title" => "App ID"},
        "client_id" => %{"type" => "string", "maxLength" => 100, "title" => "Client ID"},
        "app_slug" => %{"type" => "string", "maxLength" => 100, "title" => "App slug"},
        "installation_id" => %{
          "type" => "string",
          "pattern" => "^[0-9]{1,20}$",
          "title" => "Installation ID"
        },
        "private_key" => %{
          "type" => "string",
          "maxLength" => 10_000,
          "writeOnly" => true,
          "title" => "App private key (PEM)"
        },
        "client_secret" => %{
          "type" => "string",
          "maxLength" => 200,
          "writeOnly" => true,
          "title" => "Client secret"
        },
        "token" => %{
          "type" => "string",
          "maxLength" => 400,
          "writeOnly" => true,
          "title" => "Personal access token"
        }
      }
    }

  @impl Ket.Integrations.Kind
  def validate(config, creds) do
    case config["auth"] || "app" do
      "token" when not is_map_key(creds, "token") ->
        {:error, "a personal access token is required"}

      _ ->
        :ok
    end
  end

  @impl Ket.Forges.Forge
  def base(inst), do: HTTP.base(inst, @default)

  @impl Ket.Forges.Forge
  def auth(inst) do
    case inst.config["auth"] || "app" do
      "token" ->
        bearer(inst.credentials["token"])

      "app" ->
        with {:ok, t} <- installation_token(inst), do: {:ok, [{"authorization", "Bearer " <> t}]}
    end
  end

  defp bearer(t) when is_binary(t) and t != "", do: {:ok, [{"authorization", "Bearer " <> t}]}
  defp bearer(_), do: {:error, "no token is set"}

  # --- GitHub App tokens ------------------------------------------------------------------------------------------

  @doc "The App JWT (RS256, valid 9 minutes, `iat` 60 s in the past), or an error when no key is set."
  @spec app_jwt(map(), integer()) :: {:ok, String.t()} | {:error, String.t()}
  def app_jwt(inst, now \\ System.os_time(:second)) do
    iss = inst.config["client_id"] || inst.config["app_id"]

    with {:ok, key} <- private_key(inst.credentials["private_key"]),
         true <- is_binary(iss) || {:error, "the App's client id or app id is not set"} do
      head = b64(Jason.encode!(%{"alg" => "RS256", "typ" => "JWT"}))
      claims = b64(Jason.encode!(%{"iat" => now - 60, "exp" => now + 540, "iss" => iss}))
      data = head <> "." <> claims
      {:ok, data <> "." <> b64(:public_key.sign(data, :sha256, key))}
    end
  end

  defp private_key(pem) when is_binary(pem) do
    case :public_key.pem_decode(pem) do
      [entry | _] -> {:ok, :public_key.pem_entry_decode(entry)}
      [] -> {:error, "the App private key is not a PEM key"}
    end
  rescue
    _ -> {:error, "the App private key is not a PEM key"}
  end

  defp private_key(_), do: {:error, "the App private key is not set"}

  defp b64(bin), do: Base.url_encode64(bin, padding: false)

  defp app_headers(inst) do
    with {:ok, jwt} <- app_jwt(inst), do: {:ok, [{"authorization", "Bearer " <> jwt}]}
  end

  defp installation_token(inst) do
    Tokens.fetch(inst, fn ->
      with {:ok, id} <- installation_id(inst),
           {:ok, h} <- app_headers(inst),
           {:ok, %{body: %{"token" => t} = b}} <-
             HTTP.request("POST", base(inst), "/app/installations/#{id}/access_tokens",
               headers: h
             ) do
        {:ok, t, parse_time(b["expires_at"]) || DateTime.add(DateTime.utc_now(), 3600)}
      else
        {:ok, _} -> {:error, "GitHub returned no installation token"}
        error -> error
      end
    end)
  end

  defp installation_id(inst) do
    case inst.config["installation_id"] || inst.cursor["installation_id"] do
      id when is_binary(id) and id != "" -> {:ok, id}
      id when is_integer(id) -> {:ok, Integer.to_string(id)}
      _ -> only_installation(inst)
    end
  end

  defp only_installation(inst) do
    with {:ok, h} <- app_headers(inst),
         {:ok, %{body: list}} when is_list(list) <-
           HTTP.request("GET", base(inst), "/app/installations", headers: h) do
      case list do
        [%{"id" => id}] -> {:ok, Integer.to_string(id)}
        [] -> {:error, "the GitHub App is not installed anywhere yet"}
        _ -> {:error, "the GitHub App has several installations: set installation_id"}
      end
    else
      {:ok, _} -> {:error, "unexpected answer listing the App's installations"}
      error -> error
    end
  end

  # --- reads ------------------------------------------------------------------------------------------------------

  defp get(inst, path, opts \\ []) do
    with {:ok, h} <- auth(inst), do: HTTP.request("GET", base(inst), path, [headers: h] ++ opts)
  end

  defp paged(inst, path, opts, max) do
    query = Map.merge(%{"per_page" => 100}, opts[:query] || %{})

    with {:ok, h} <- auth(inst),
         do: HTTP.paged(base(inst), path, Keyword.merge(opts, headers: h, query: query), max)
  end

  @impl Ket.Forges.Forge
  def repos(inst, opts) do
    max = Keyword.get(opts, :limit, 1000)

    result =
      if (inst.config["auth"] || "app") == "app",
        do:
          paged(
            inst,
            "/installation/repositories",
            [items: &Map.get(&1, "repositories", [])],
            max
          ),
        else: paged(inst, "/user/repos", [], max)

    with {:ok, list, _} <- result do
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
         do: %{name: b["name"], sha: b["commit"]["sha"], protected: b["protected"] == true}
       )}
    end
  end

  @impl Ket.Forges.Forge
  def tags(inst, repo, opts) do
    with {:ok, list, _} <- paged(inst, "/repos/#{repo}/tags", [], Keyword.get(opts, :limit, 300)) do
      {:ok,
       for(t <- list, do: %{name: t["name"], sha: t["commit"]["sha"], message: nil, date: nil})}
    end
  end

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
      released_at: parse_time(r["published_at"]),
      prerelease: r["prerelease"] == true,
      draft: r["draft"] == true,
      assets:
        for(
          a <- r["assets"] || [],
          do: %{
            id: to_string(a["id"]),
            name: a["name"],
            size: a["size"],
            url: a["url"],
            digest: digest(a["digest"])
          }
        )
    }

  defp digest("sha256:" <> hex), do: String.downcase(hex)
  defp digest(_), do: nil

  @impl Ket.Forges.Forge
  def tag_sha(inst, repo, tag) do
    case get(inst, "/repos/#{repo}/commits/#{URI.encode(tag)}") do
      {:ok, %{body: %{"sha" => sha}}} -> {:ok, sha}
      {:ok, _} -> {:ok, nil}
      error -> error
    end
  end

  @impl Ket.Forges.Forge
  def ci_artifacts(inst, repo, opts) do
    query = %{"status" => "success"}
    query = if b = opts[:branch], do: Map.put(query, "branch", b), else: query

    with {:ok, runs, _} <-
           paged(
             inst,
             "/repos/#{repo}/actions/runs",
             [query: Map.put(query, "per_page", 50), items: &Map.get(&1, "workflow_runs", [])],
             Keyword.get(opts, :runs, 20)
           ) do
      runs
      |> Enum.filter(&newer?(&1["id"], opts[:after]))
      |> HTTP.collect(&run_artifacts(inst, repo, &1))
    end
  end

  defp newer?(_id, nil), do: true

  defp newer?(id, after_id),
    do: to_string(id) |> String.to_integer() > String.to_integer(to_string(after_id))

  defp run_artifacts(inst, repo, run) do
    case get(inst, "/repos/#{repo}/actions/runs/#{run["id"]}/artifacts") do
      {:ok, %{body: %{"artifacts" => list}}} -> {:ok, Enum.map(list, &artifact(&1, run))}
      {:ok, _} -> {:ok, []}
      error -> error
    end
  end

  defp artifact(a, run),
    do: %{
      id: to_string(a["id"]),
      name: a["name"],
      size: a["size_in_bytes"],
      url: a["archive_download_url"],
      run_id: to_string(run["id"]),
      workflow: Path.basename(run["path"] || ""),
      job: nil,
      branch: run["head_branch"],
      sha: run["head_sha"],
      expired: a["expired"] == true,
      digest: digest(a["digest"])
    }

  @impl Ket.Forges.Forge
  def compare(_inst, _repo, nil, _head), do: {:ok, [], false}

  def compare(inst, repo, base, head) do
    with {:ok, list, meta} <-
           paged(
             inst,
             "/repos/#{repo}/compare/#{base}...#{head}",
             [items: &Map.get(&1, "commits", [])],
             1000
           ) do
      # GitHub lists oldest first; Ket stores newest first
      {:ok, list |> Enum.reverse() |> Enum.map(&commit/1), meta.truncated}
    end
  end

  defp commit(c),
    do: %{
      sha: c["sha"],
      parent_sha: get_in(c, ["parents", Access.at(0), "sha"]),
      author_name: get_in(c, ["commit", "author", "name"]),
      author_email: get_in(c, ["commit", "author", "email"]),
      committer_email: get_in(c, ["commit", "committer", "email"]),
      author: account(c["author"]),
      committer: account(c["committer"]),
      authored_at: parse_time(get_in(c, ["commit", "author", "date"])),
      message: first_line(get_in(c, ["commit", "message"])),
      url: c["html_url"]
    }

  @impl Ket.Forges.Forge
  def commit_paths(inst, repo, sha) do
    case get(inst, "/repos/#{repo}/commits/#{sha}") do
      {:ok, %{body: %{"files" => files}}} -> {:ok, Enum.map(files, & &1["filename"])}
      {:ok, _} -> {:ok, []}
      error -> error
    end
  end

  @impl Ket.Forges.Forge
  def check(inst) do
    case inst.config["auth"] || "app" do
      "token" ->
        %{
          auth: "token",
          note: "check runs need a GitHub App; commit statuses work with a token",
          writes: token_writes(inst)
        }

      "app" ->
        %{auth: "app", app_id: inst.config["app_id"], writes: app_writes(inst)}
    end
  end

  # GitHub lists a classic token's scopes; a fine-grained one's permissions are nowhere to read
  defp token_writes(inst) do
    with {:ok, %{headers: h}} <- get(inst, "/user", tries: 1),
         scopes when is_binary(scopes) and scopes != "" <- HTTP.header(h, "x-oauth-scopes") do
      repo? = "repo" in String.split(scopes, ~r/,\s*/)
      %{"push" => repo?, "open_pull_requests" => repo?, "post_statuses" => repo?}
    else
      _ -> %{}
    end
  end

  defp app_writes(inst) do
    with {:ok, id} <- installation_id(inst),
         {:ok, h} <- app_headers(inst),
         {:ok, %{body: %{"permissions" => p}}} <-
           HTTP.request("GET", base(inst), "/app/installations/#{id}", headers: h, tries: 1) do
      %{
        "push" => p["contents"] == "write",
        "open_pull_requests" => p["pull_requests"] == "write",
        "post_statuses" => p["statuses"] == "write"
      }
    else
      _ -> %{}
    end
  end

  # --- writes (14 §7.3) --------------------------------------------------------------------------------------------

  defp send_json(inst, method, path, json) do
    # one try: a repeated write could commit twice (the caller re-reads the branch)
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

  @impl Ket.Forges.Forge
  def git_auth(inst) do
    with {:ok, [{_, "Bearer " <> token}]} <- auth(inst), do: {:ok, {"x-access-token", token}}
  end

  # rulesets answer with the rules that apply to the branch name (it need not exist); classic protection needs admin
  # rights. Both list a required pull request whoever may bypass it, so `review` is left to the push
  @impl Ket.Forges.Forge
  def protection(inst, repo, branch) do
    name = URI.encode(branch)
    rules = Forge.rules(paged(inst, "/repos/#{repo}/rules/branches/#{name}", [], 200))
    types = MapSet.new(rules, & &1["type"])

    classic =
      case get(inst, "/repos/#{repo}/branches/#{name}/protection", tries: 1) do
        {:ok, %{body: %{} = b}} -> b
        _ -> %{}
      end

    {:ok,
     %{
       review: false,
       signed:
         "required_signatures" in types or
           get_in(classic, ["required_signatures", "enabled"]) == true
     }}
  end

  @impl Ket.Forges.Forge
  def set_default_branch(inst, repo, branch),
    do: send_json(inst, "PATCH", "/repos/#{repo}", %{default_branch: branch})

  # a GitHub App hears of every repository it is installed on
  @impl Ket.Forges.Forge
  def ensure_webhook(inst, repo, hook) do
    if (inst.config["auth"] || "app") == "app" do
      {:ok, :app}
    else
      path = "/repos/#{repo}/hooks"

      body = %{
        name: "web",
        active: true,
        events: @events -- ["installation"],
        config: %{url: hook.url, secret: hook.secret, content_type: "json"}
      }

      inst
      |> paged(path, [], 500)
      |> Forge.hook(hook.url, fn -> send_json(inst, "POST", path, body) end)
    end
  end

  # PUT replaces a branch's whole protection, so one that has any is left alone
  @impl Ket.Forges.Forge
  def protect_branch(inst, repo, branch, review) do
    path = "/repos/#{repo}/branches/#{URI.encode(branch, &URI.char_unreserved?/1)}/protection"

    body = %{
      required_status_checks: nil,
      enforce_admins: false,
      required_pull_request_reviews: if(review, do: %{required_approving_review_count: 1}),
      restrictions: nil,
      allow_force_pushes: false,
      allow_deletions: false
    }

    case get(inst, path, tries: 1) do
      {:ok, _} -> {:ok, :exists}
      {:error, "HTTP 404" <> _} -> send_json(inst, "PUT", path, body)
      error -> error
    end
  end

  # the Git Database API: blobs, a tree on the parent's, a commit, then the ref, moved fast-forward only. A commit of
  # a GitHub App carries GitHub's signature only when it sets no author, so the member is its co-author
  @impl Ket.Forges.Forge
  def commit_files(inst, repo, c) do
    git = "/repos/#{repo}/git"

    with {:ok, %{body: %{"tree" => %{"sha" => base_tree}}}} <-
           get(inst, "#{git}/commits/#{c.parent}"),
         {:ok, entries} <- HTTP.collect(c.files, &tree_entry(inst, git, &1)),
         {:ok, %{body: %{"sha" => tree}}} <-
           send_json(inst, "POST", git <> "/trees", %{base_tree: base_tree, tree: entries}),
         {:ok, %{body: %{"sha" => sha}}} <-
           send_json(inst, "POST", git <> "/commits", commit_body(inst, c, tree)),
         {:ok, _} <- move_ref(inst, git, c, sha) do
      {:ok, sha}
    else
      {:ok, _} -> {:error, "unexpected answer of the Git Database API"}
      error -> error
    end
  end

  defp tree_entry(_inst, _git, %{content: nil} = f),
    do: {:ok, [%{path: f.path, mode: f.mode, type: "blob", sha: nil}]}

  defp tree_entry(inst, git, f) do
    blob = %{content: Base.encode64(f.content), encoding: "base64"}

    with {:ok, %{body: %{"sha" => sha}}} <- send_json(inst, "POST", git <> "/blobs", blob),
         do: {:ok, [%{path: f.path, mode: f.mode, type: "blob", sha: sha}]}
  end

  defp commit_body(inst, c, tree) do
    body = %{message: c.message, tree: tree, parents: [c.parent]}

    if (inst.config["auth"] || "app") == "app",
      do: %{body | message: Forge.co_authored(c)},
      else: Map.put(body, :author, c.author)
  end

  defp move_ref(inst, git, %{create: true} = c, sha),
    do: send_json(inst, "POST", git <> "/refs", %{ref: "refs/heads/" <> c.branch, sha: sha})

  defp move_ref(inst, git, c, sha),
    do:
      send_json(inst, "PATCH", "#{git}/refs/heads/#{URI.encode(c.branch)}", %{
        sha: sha,
        force: false
      })

  @impl Ket.Forges.Forge
  def create_pr(inst, repo, pr) do
    body = %{title: pr.title, body: pr.body, head: pr.source, base: pr.target}

    with {:ok, %{body: b}} <- send_json(inst, "POST", "/repos/#{repo}/pulls", body),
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
    merged? = p["merged"] == true or is_binary(p["merged_at"])

    %{
      number: p["number"],
      url: p["html_url"],
      title: p["title"],
      state: if(merged?, do: :merged, else: String.to_existing_atom(p["state"])),
      draft: p["draft"] == true,
      # a deleted fork has no repository any more
      fork: get_in(p, ["head", "repo", "id"]) != get_in(p, ["base", "repo", "id"]),
      source: get_in(p, ["head", "ref"]),
      target: get_in(p, ["base", "ref"]),
      sha: get_in(p, ["head", "sha"]),
      author: account(p["user"]),
      merge_sha: if(merged?, do: p["merge_commit_sha"]),
      merged_by: account(p["merged_by"]),
      merge_base: nil,
      version: nil
    }
  end

  @doc false
  # an account of GitHub, Gitea or Forgejo
  def account(%{"id" => id, "login" => login} = u),
    do: %{id: to_string(id), login: login, email: blank(u["email"])}

  def account(_), do: nil

  defp blank(s) when s in [nil, ""], do: nil
  defp blank(s), do: s

  # a comment changes no verdict; a dismissed review keeps its place in the list
  @impl Ket.Forges.Forge
  def reviews(inst, repo, pull) do
    states = %{
      "APPROVED" => :approved,
      "CHANGES_REQUESTED" => :changes_requested,
      "DISMISSED" => :dismissed
    }

    with {:ok, list, _} <- paged(inst, "/repos/#{repo}/pulls/#{pull.number}/reviews", [], 1000) do
      {:ok,
       Forge.verdicts(
         for r <- list, state = states[r["state"]], user = account(r["user"]) do
           %{user: user, state: state, sha: r["commit_id"], at: parse_time(r["submitted_at"])}
         end
       )}
    end
  end

  @impl Ket.Forges.Forge
  def merge_base(inst, repo, pull) do
    target = URI.encode(pull.target, &URI.char_unreserved?/1)

    case get(inst, "/repos/#{repo}/compare/#{target}...#{pull.sha}") do
      {:ok, %{body: %{"merge_base_commit" => %{"sha" => sha}}}} -> {:ok, sha}
      {:ok, _} -> {:error, "unexpected answer comparing two commits"}
      error -> error
    end
  end

  # the public profile email, which GitHub only takes from the verified ones
  @impl Ket.Forges.Forge
  def user(inst, %{login: login}) do
    with {:ok, %{body: b}} <-
           get(inst, "/users/#{URI.encode(login || "", &URI.char_unreserved?/1)}") do
      case account(b) do
        nil -> {:error, "GitHub has no user #{login}"}
        u -> {:ok, u}
      end
    end
  end

  @impl Ket.Forges.Forge
  def approve(inst, repo, pull) do
    body = %{event: "APPROVE", commit_id: pull.sha, body: "Approved in Ket."}
    send_json(inst, "POST", "/repos/#{repo}/pulls/#{pull.number}/reviews", body)
  end

  @impl Ket.Forges.Forge
  def merge(inst, repo, pull, method) do
    with {:ok, method} <- merge_method(inst, repo, method),
         {:ok, %{body: b}} <-
           send_json(inst, "PUT", "/repos/#{repo}/pulls/#{pull.number}/merge", %{
             sha: pull.sha,
             merge_method: method
           }),
         do: {:ok, b["sha"]}
  end

  # the first way the repository allows
  defp merge_method(inst, repo, nil) do
    with {:ok, %{body: b}} <- get(inst, "/repos/#{repo}") do
      allowed =
        for {m, key} <- [
              {"merge", "allow_merge_commit"},
              {"squash", "allow_squash_merge"},
              {"rebase", "allow_rebase_merge"}
            ],
            b[key] != false,
            do: m

      {:ok, List.first(allowed) || "merge"}
    end
  end

  defp merge_method(_inst, _repo, method), do: {:ok, method}

  @impl Ket.Forges.Forge
  def close_pull(inst, repo, pull),
    do: send_json(inst, "PATCH", "/repos/#{repo}/pulls/#{pull.number}", %{state: "closed"})

  @impl Ket.Forges.Forge
  def post_status(inst, repo, sha, s) do
    body = %{
      context: s.context,
      state: s.state,
      description: Forge.cut(s.description, 140),
      target_url: s.url
    }

    send_json(inst, "POST", "/repos/#{repo}/statuses/#{sha}", body)
  end

  # GitHub takes 50 annotations per call and 64 KiB of summary
  @impl Ket.Forges.Forge
  def check_run(%{config: %{"auth" => "token"}}, _repo, _run), do: :unsupported

  def check_run(inst, repo, run) do
    body = %{
      name: run.name,
      head_sha: run.sha,
      status: "completed",
      conclusion: run.conclusion,
      details_url: run.url,
      output: %{
        title: Forge.cut(run.title, 200),
        summary: Forge.cut(run.summary, 60_000),
        annotations:
          for a <- Enum.take(run.annotations, 50) do
            %{
              path: a.path,
              start_line: a.line,
              end_line: a.line,
              annotation_level: a.level,
              message: Forge.cut(a.message, 2000)
            }
          end
      }
    }

    send_json(inst, "POST", "/repos/#{repo}/check-runs", body)
  end

  # --- webhooks ---------------------------------------------------------------------------------------------------

  @impl Ket.Forges.Forge
  def repo_of(body), do: get_in(body, ["repository", "full_name"])

  @impl Ket.Forges.Forge
  def events(headers, body), do: event(headers["x-github-event"], body)

  defp event(type, nil) when type in @events, do: [:sync]

  defp event("release", %{"action" => "deleted", "release" => r}),
    do: [{:release_deleted, r["tag_name"]}]

  defp event("release", %{"release" => r}), do: [{:release, release(r)}]
  defp event("create", %{"ref_type" => "tag"}), do: [:sync]
  defp event("push", %{"ref" => "refs/tags/" <> _}), do: [:sync]

  defp event("push", %{"ref" => "refs/heads/" <> branch} = b),
    do: [{:push, %{branch: branch, sha: b["after"], user: account(b["sender"])}}]

  defp event(type, %{"pull_request" => %{"number" => n}})
       when type in ["pull_request", "pull_request_review"],
       do: [{:pull_request, n}]

  defp event(type, %{"action" => "rerequested"} = b) when type in ["check_run", "check_suite"] do
    case b[type] do
      %{"head_sha" => sha} -> [{:recheck, sha}]
      _ -> []
    end
  end

  defp event("deployment_status", %{
         "deployment_status" => %{"state" => "success"} = s,
         "deployment" => d
       }),
       do: [
         {:deployment,
          %{
            environment: d["environment"],
            sha: d["sha"],
            url: s["environment_url"] || s["target_url"],
            at: parse_time(s["created_at"])
          }}
       ]

  defp event("workflow_run", %{
         "action" => "completed",
         "workflow_run" => %{"conclusion" => "success"} = r
       }),
       do: [
         {:ci_success,
          %{
            branch: r["head_branch"],
            sha: r["head_sha"],
            run_id: to_string(r["id"]),
            at: parse_time(r["updated_at"])
          }}
       ]

  defp event("installation", %{"installation" => %{"id" => id}}),
    do: [{:installation, to_string(id)}]

  defp event(_type, _body), do: []

  @doc false
  def parse_time(nil), do: nil

  def parse_time(s) when is_binary(s) do
    case DateTime.from_iso8601(s) do
      {:ok, dt, _} -> dt
      _ -> nil
    end
  end

  def parse_time(_), do: nil

  @doc false
  def first_line(nil), do: nil
  def first_line(m), do: m |> String.split("\n", parts: 2) |> hd() |> String.slice(0, 500)
end
