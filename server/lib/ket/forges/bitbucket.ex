defmodule Ket.Forges.Bitbucket do
  @moduledoc """
  Kind `bitbucket` (Bitbucket Cloud, 14 §4.1): a repository / project / workspace access token (Bearer) or a scoped
  API token (Basic `email:token`). App passwords are refused: no new ones since 2025-09-09 and the rest were
  disabled on 2026-06-09. Bitbucket has no release object, so releases come from tags; debug files from the
  repository's Downloads (Pipelines artifacts have no public API). Polling defaults are doubled (1000 requests/h).
  """
  use Ket.Forges.Forge, kind: "bitbucket"

  alias Ket.Forges.{Forge, GitHub, HTTP, Releases}

  @default "https://api.bitbucket.org/2.0"
  @app_password_hint "Bitbucket app passwords no longer work (disabled on 2026-06-09): create an API token with " <>
                       "the read:repository:bitbucket scope (token_type api_token, with your Atlassian email) or a " <>
                       "repository, project or workspace access token (token_type access_token)"

  @impl Ket.Integrations.Kind
  def meta,
    do: %{
      title: "Bitbucket Cloud",
      category: :forges,
      description:
        "Tags as releases and Downloads as debug files from Bitbucket Cloud repositories.",
      inbound: [scheme: :hmac, signature_header: "x-hub-signature", oversize: :trigger],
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
          "title" => "API URL"
        },
        "token_type" => %{
          "type" => "string",
          "enum" => ["access_token", "api_token", "app_password"],
          "default" => "access_token",
          "title" => "Token type"
        },
        "email" => %{
          "type" => "string",
          "maxLength" => 320,
          "title" => "Atlassian account email",
          "description" => "for an API token"
        },
        "token" => %{
          "type" => "string",
          "maxLength" => 1000,
          "writeOnly" => true,
          "title" => "Token"
        }
      },
      "required" => ["token"]
    }

  @impl Ket.Integrations.Kind
  def validate(config, creds) do
    cond do
      config["token_type"] == "app_password" ->
        {:error, @app_password_hint}

      # app passwords start with ATBB; API tokens ATATT, access tokens ATCTT
      String.starts_with?(creds["token"] || "", "ATBB") ->
        {:error, @app_password_hint}

      config["token_type"] == "api_token" and config["email"] in [nil, ""] ->
        {:error, "an API token needs the email"}

      true ->
        :ok
    end
  end

  @doc "The message an app password gets."
  def app_password_hint, do: @app_password_hint

  @impl Ket.Forges.Forge
  def base(inst), do: HTTP.base(inst, @default)

  @impl Ket.Forges.Forge
  def auth(inst) do
    with :ok <- validate(inst.config, inst.credentials) do
      t = inst.credentials["token"]

      case inst.config["token_type"] || "access_token" do
        "api_token" ->
          {:ok, [{"authorization", "Basic " <> Base.encode64(inst.config["email"] <> ":" <> t)}]}

        _ ->
          {:ok, [{"authorization", "Bearer " <> t}]}
      end
    end
  end

  @impl Ket.Forges.Forge
  def poll_seconds, do: 600

  defp paged(inst, path, opts, max) do
    query = Map.merge(%{"pagelen" => 100}, opts[:query] || %{})

    with {:ok, h} <- auth(inst),
         do: HTTP.paged(base(inst), path, Keyword.merge(opts, headers: h, query: query), max)
  end

  @impl Ket.Forges.Forge
  def repos(inst, opts) do
    with {:ok, list, _} <-
           paged(
             inst,
             "/repositories",
             [query: %{"role" => "member"}],
             Keyword.get(opts, :limit, 1000)
           ) do
      {:ok,
       for(
         r <- list,
         do: %{
           full_name: r["full_name"],
           default_branch: get_in(r, ["mainbranch", "name"]),
           private: r["is_private"] == true,
           url: get_in(r, ["links", "html", "href"])
         }
       )}
    end
  end

  @impl Ket.Forges.Forge
  def branches(inst, repo, opts) do
    with {:ok, list, _} <-
           paged(inst, "/repositories/#{repo}/refs/branches", [], Keyword.get(opts, :limit, 1000)) do
      {:ok,
       for(
         b <- list,
         do: %{name: b["name"], sha: get_in(b, ["target", "hash"]), protected: false}
       )}
    end
  end

  @impl Ket.Forges.Forge
  def tags(inst, repo, opts) do
    with {:ok, list, _} <-
           paged(
             inst,
             "/repositories/#{repo}/refs/tags",
             [query: %{"sort" => "-target.date"}],
             Keyword.get(opts, :limit, 300)
           ) do
      {:ok, Enum.map(list, &tag/1)}
    end
  end

  defp tag(t),
    do: %{
      name: t["name"],
      sha: get_in(t, ["target", "hash"]),
      message: t["message"],
      date: GitHub.parse_time(t["date"] || get_in(t, ["target", "date"]))
    }

  @impl Ket.Forges.Forge
  def releases(_inst, _repo, _opts), do: {:error, "Bitbucket has no releases: use tags"}

  @impl Ket.Forges.Forge
  def tag_sha(inst, repo, tag) do
    with {:ok, h} <- auth(inst) do
      case HTTP.request("GET", base(inst), "/repositories/#{repo}/refs/tags/#{URI.encode(tag)}",
             headers: h
           ) do
        {:ok, %{body: b}} when is_map(b) -> {:ok, get_in(b, ["target", "hash"])}
        {:ok, _} -> {:ok, nil}
        error -> error
      end
    end
  end

  @impl Ket.Forges.Forge
  def ci_artifacts(_inst, _repo, _opts),
    do:
      {:error,
       "Bitbucket Pipelines artifacts have no public API: upload them to Downloads in a pipeline step"}

  @impl Ket.Forges.Forge
  def downloads(inst, repo, opts) do
    with {:ok, list, _} <-
           paged(inst, "/repositories/#{repo}/downloads", [], Keyword.get(opts, :limit, 100)) do
      {:ok,
       for(
         d <- list,
         do: %{
           id: d["name"] <> "@" <> (d["created_on"] || ""),
           name: d["name"],
           size: d["size"],
           url: get_in(d, ["links", "self", "href"]),
           digest: nil
         }
       )}
    end
  end

  @impl Ket.Forges.Forge
  def compare(_inst, _repo, nil, _head), do: {:ok, [], false}

  def compare(inst, repo, base, head) do
    with {:ok, list, meta} <-
           paged(
             inst,
             "/repositories/#{repo}/commits",
             [query: %{"include" => head, "exclude" => base}],
             1000
           ) do
      {:ok, Enum.map(list, &commit/1), meta.truncated}
    end
  end

  defp commit(c) do
    {name, email} = author(get_in(c, ["author", "raw"]))

    %{
      sha: c["hash"],
      parent_sha: get_in(c, ["parents", Access.at(0), "hash"]),
      author_name: get_in(c, ["author", "user", "display_name"]) || name,
      author_email: email,
      authored_at: GitHub.parse_time(c["date"]),
      message: GitHub.first_line(c["message"]),
      url: get_in(c, ["links", "html", "href"])
    }
  end

  # "Ada Lovelace <ada@example.com>"
  defp author(raw) when is_binary(raw) do
    case Regex.run(~r/^(.*?)\s*<([^>]*)>$/, raw) do
      [_, n, e] -> {n, e}
      _ -> {raw, nil}
    end
  end

  defp author(_), do: {nil, nil}

  @impl Ket.Forges.Forge
  def commit_paths(inst, repo, sha) do
    with {:ok, list, _} <- paged(inst, "/repositories/#{repo}/diffstat/#{sha}", [], 300) do
      {:ok, Enum.map(list, &(get_in(&1, ["new", "path"]) || get_in(&1, ["old", "path"])))}
    end
  end

  # --- writes (14 §7.3) --------------------------------------------------------------------------------------------

  @impl Ket.Forges.Forge
  def remote(inst, repo) do
    with {:ok, h} <- auth(inst),
         {:ok, %{body: b}} <-
           HTTP.request("GET", base(inst), "/repositories/#{repo}", headers: h) do
      https =
        for %{"name" => "https", "href" => url} <- get_in(b, ["links", "clone"]) || [], do: url

      {:ok,
       %{
         clone_url: https |> List.first() |> without_user(),
         web_url: get_in(b, ["links", "html", "href"]),
         default_branch: get_in(b, ["mainbranch", "name"])
       }}
    end
  end

  # Bitbucket puts the caller's user name into the clone link
  defp without_user(nil), do: nil
  defp without_user(url), do: url |> URI.parse() |> Map.put(:userinfo, nil) |> URI.to_string()

  @impl Ket.Forges.Forge
  def git_auth(inst) do
    with {:ok, _} <- auth(inst) do
      user =
        if inst.config["token_type"] == "api_token",
          do: "x-bitbucket-api-token-auth",
          else: "x-token-auth"

      {:ok, {user, inst.credentials["token"]}}
    end
  end

  # a `push` restriction nobody is exempt from means pull requests only
  @impl Ket.Forges.Forge
  def protection(inst, repo, branch) do
    rules =
      inst
      |> paged("/repositories/#{repo}/branch-restrictions", [query: %{"kind" => "push"}], 500)
      |> Forge.rules()

    review =
      Enum.any?(rules, fn r ->
        r["kind"] == "push" and Releases.glob?(r["pattern"] || "", branch) and
          r["users"] in [nil, []] and r["groups"] in [nil, []]
      end)

    {:ok, %{review: review, signed: false}}
  end

  # one form: a field per written file named by its absolute path, `files` per deleted one, `parents` the head the
  # branch must still have; the new commit is in the Location header
  @impl Ket.Forges.Forge
  def commit_files(inst, repo, c) do
    form =
      [
        {"message", c.message},
        {"branch", c.branch},
        {"parents", c.parent},
        {"author", "#{c.author.name} <#{c.author.email}>"}
      ] ++
        for f <- c.files,
            do: if(f.content, do: {"/" <> f.path, f.content}, else: {"files", "/" <> f.path})

    with {:ok, h} <- auth(inst),
         {:ok, r} <-
           HTTP.request("POST", base(inst), "/repositories/#{repo}/src",
             headers: h,
             form: form,
             tries: 1
           ) do
      case Regex.run(~r"/commit/([0-9a-f]{40})", HTTP.header(r.headers, "location") || "") do
        [_, sha] -> {:ok, sha}
        nil -> {:error, "Bitbucket did not say which commit it made"}
      end
    end
  end

  @impl Ket.Forges.Forge
  def create_pr(inst, repo, pr) do
    body = %{
      title: pr.title,
      description: pr.body,
      source: %{branch: %{name: pr.source}},
      destination: %{branch: %{name: pr.target}},
      close_source_branch: true
    }

    with {:ok, h} <- auth(inst),
         {:ok, %{body: b}} <-
           HTTP.request("POST", base(inst), "/repositories/#{repo}/pullrequests",
             headers: h,
             json: body,
             tries: 1
           ),
         do: {:ok, %{number: b["id"], url: get_in(b, ["links", "html", "href"])}}
  end

  # --- webhooks ---------------------------------------------------------------------------------------------------

  @impl Ket.Forges.Forge
  def repo_of(body), do: get_in(body, ["repository", "full_name"])

  @impl Ket.Forges.Forge
  def events(headers, nil),
    do:
      if(headers["x-event-key"] in ["repo:push", "repo:commit_status_updated"],
        do: [:sync],
        else: []
      )

  def events(headers, body), do: event(headers["x-event-key"], body)

  defp event("repo:push", body) do
    changes = get_in(body, ["push", "changes"]) || []
    tags = for %{"new" => %{"type" => "tag"} = n} <- changes, do: tag(n)

    branches? =
      Enum.any?(
        changes,
        &(get_in(&1, ["new", "type"]) == "branch" or get_in(&1, ["old", "type"]) == "branch")
      )

    if(tags == [], do: [], else: [{:tags, tags}]) ++ if(branches?, do: [:push], else: [])
  end

  defp event("repo:commit_status_updated", %{"commit_status" => %{"state" => "SUCCESSFUL"} = s}) do
    run = %{
      branch: s["refname"],
      sha: get_in(s, ["commit", "hash"]),
      run_id: s["key"],
      at: GitHub.parse_time(s["updated_on"])
    }

    # no deployment objects: a green build of a mapped branch is the deploy marker (14 §5.2)
    [
      {:ci_success, run},
      {:deployment, %{environment: run.branch, sha: run.sha, url: s["url"], at: run.at}}
    ]
  end

  defp event(_key, _body), do: []
end

defmodule Ket.Forges.BitbucketDC do
  @moduledoc """
  Kind `bitbucket_dc` (Bitbucket Data Center 9.x/10.x, 14 §4.1): `base_url` `https://<host>/rest/api/latest` and an
  HTTP access token (Bearer). Repositories are `PROJECT/slug`. No releases (tags, without message or date: the
  tagged commit's date is used) and no CI of its own, so no debug-file source here (CI servers upload with
  `ket debug-files upload`). Project and repository tokens cannot merge pull requests.
  """
  use Ket.Forges.Forge, kind: "bitbucket_dc"

  alias Ket.Forges.{Forge, GitHub, HTTP, Releases}

  @impl Ket.Integrations.Kind
  def meta,
    do: %{
      title: "Bitbucket Data Center",
      category: :forges,
      description: "Tags as releases from Bitbucket Data Center repositories.",
      inbound: [scheme: :hmac, signature_header: "x-hub-signature", oversize: :trigger],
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
          "description" => "https://<host>/rest/api/latest"
        },
        "token" => %{
          "type" => "string",
          "maxLength" => 400,
          "writeOnly" => true,
          "title" => "HTTP access token"
        }
      },
      "required" => ["base_url", "token"]
    }

  @impl Ket.Forges.Forge
  def base(inst), do: HTTP.base(inst, "")

  @impl Ket.Forges.Forge
  def auth(%{credentials: %{"token" => t}}) when is_binary(t) and t != "",
    do: {:ok, [{"authorization", "Bearer " <> t}]}

  def auth(_inst), do: {:error, "no token is set"}

  defp get(inst, path, opts \\ []) do
    with {:ok, h} <- auth(inst), do: HTTP.request("GET", base(inst), path, [headers: h] ++ opts)
  end

  defp paged(inst, path, opts, max) do
    query = Map.merge(%{"limit" => 100}, opts[:query] || %{})

    with {:ok, h} <- auth(inst),
         do: HTTP.paged(base(inst), path, Keyword.merge(opts, headers: h, query: query), max)
  end

  defp repo_path(repo) do
    case String.split(repo, "/", parts: 2) do
      [p, s] -> "/projects/#{URI.encode(p)}/repos/#{URI.encode(s)}"
      _ -> "/projects/-/repos/" <> URI.encode(repo)
    end
  end

  @impl Ket.Forges.Forge
  def repos(inst, opts) do
    with {:ok, list, _} <- paged(inst, "/repos", [], Keyword.get(opts, :limit, 1000)) do
      {:ok,
       for(
         r <- list,
         do: %{
           full_name: get_in(r, ["project", "key"]) <> "/" <> r["slug"],
           default_branch: nil,
           private: r["public"] != true,
           url: get_in(r, ["links", "self", Access.at(0), "href"])
         }
       )}
    end
  end

  @impl Ket.Forges.Forge
  def branches(inst, repo, opts) do
    with {:ok, list, _} <-
           paged(inst, repo_path(repo) <> "/branches", [], Keyword.get(opts, :limit, 1000)) do
      {:ok, for(b <- list, do: %{name: b["displayId"], sha: b["latestCommit"], protected: false})}
    end
  end

  @impl Ket.Forges.Forge
  def tags(inst, repo, opts) do
    with {:ok, list, _} <-
           paged(
             inst,
             repo_path(repo) <> "/tags",
             [query: %{"orderBy" => "MODIFICATION"}],
             Keyword.get(opts, :limit, 300)
           ) do
      {:ok,
       for(
         t <- list,
         do: %{name: t["displayId"], sha: t["latestCommit"], message: nil, date: nil}
       )}
    end
  end

  @doc "The author date of commit `sha` (tags carry no date on Data Center)."
  @spec commit_date(map(), String.t(), String.t()) :: DateTime.t() | nil
  def commit_date(inst, repo, sha) do
    case get(inst, repo_path(repo) <> "/commits/" <> sha) do
      {:ok, %{body: %{"authorTimestamp" => ms}}} when is_integer(ms) ->
        DateTime.from_unix!(ms, :millisecond)

      _ ->
        nil
    end
  end

  @impl Ket.Forges.Forge
  def releases(_inst, _repo, _opts),
    do: {:error, "Bitbucket Data Center has no releases: use tags"}

  @impl Ket.Forges.Forge
  def tag_sha(inst, repo, tag) do
    case get(inst, repo_path(repo) <> "/tags/" <> URI.encode(tag)) do
      {:ok, %{body: %{"latestCommit" => sha}}} -> {:ok, sha}
      {:ok, _} -> {:ok, nil}
      error -> error
    end
  end

  @impl Ket.Forges.Forge
  def ci_artifacts(_inst, _repo, _opts),
    do:
      {:error,
       "Bitbucket Data Center has no CI artifacts: upload debug files with ket debug-files upload"}

  @impl Ket.Forges.Forge
  def compare(_inst, _repo, nil, _head), do: {:ok, [], false}

  def compare(inst, repo, base, head) do
    with {:ok, list, meta} <-
           paged(
             inst,
             repo_path(repo) <> "/commits",
             [query: %{"since" => base, "until" => head}],
             1000
           ) do
      {:ok,
       for(
         c <- list,
         do: %{
           sha: c["id"],
           parent_sha: get_in(c, ["parents", Access.at(0), "id"]),
           author_name: get_in(c, ["author", "name"]),
           author_email: get_in(c, ["author", "emailAddress"]),
           authored_at:
             c["authorTimestamp"] && DateTime.from_unix!(c["authorTimestamp"], :millisecond),
           message: GitHub.first_line(c["message"]),
           url: nil
         }
       ), meta.truncated}
    end
  end

  @impl Ket.Forges.Forge
  def commit_paths(inst, repo, sha) do
    with {:ok, list, _} <- paged(inst, repo_path(repo) <> "/commits/#{sha}/changes", [], 300) do
      {:ok, Enum.map(list, &get_in(&1, ["path", "toString"]))}
    end
  end

  # --- writes (14 §7.3) --------------------------------------------------------------------------------------------

  @impl Ket.Forges.Forge
  def remote(inst, repo) do
    with {:ok, %{body: b}} <- get(inst, repo_path(repo)) do
      http =
        for %{"name" => n, "href" => url} <- get_in(b, ["links", "clone"]) || [],
            n in ["http", "https"],
            do: url

      default =
        case get(inst, repo_path(repo) <> "/default-branch", tries: 1) do
          {:ok, %{body: %{"displayId" => name}}} -> name
          _ -> nil
        end

      {:ok,
       %{
         clone_url: List.first(http),
         web_url: get_in(b, ["links", "self", Access.at(0), "href"]),
         default_branch: default
       }}
    end
  end

  @impl Ket.Forges.Forge
  def git_auth(inst) do
    with {:ok, [{_, "Bearer " <> token}]} <- auth(inst), do: {:ok, {"x-token-auth", token}}
  end

  # branch permissions are a REST module of their own; signed commits are a server hook this API does not show
  @impl Ket.Forges.Forge
  def protection(inst, repo, branch) do
    perms = String.replace(base(inst), "/rest/api/", "/rest/branch-permissions/")

    rules =
      case auth(inst) do
        {:ok, h} ->
          perms
          |> HTTP.paged(
            repo_path(repo) <> "/restrictions",
            [headers: h, query: %{"limit" => 100}],
            500
          )
          |> Forge.rules()

        _ ->
          []
      end

    review =
      Enum.any?(rules, fn r ->
        r["type"] in ["pull-request-only", "read-only"] and
          Releases.glob?(get_in(r, ["matcher", "displayId"]) || "", branch) and
          r["users"] in [nil, []] and r["groups"] in [nil, []]
      end)

    {:ok, %{review: review, signed: false}}
  end

  # the browse endpoint commits one file per call, so a change of several files would not be one commit
  @impl Ket.Forges.Forge
  def commit_files(_inst, _repo, _commit),
    do:
      {:error,
       "Bitbucket Data Center has no API for a commit of several files: set write_via to push"}

  @impl Ket.Forges.Forge
  def create_pr(inst, repo, pr) do
    [key, slug] = String.split(repo, "/", parts: 2)
    ref = &%{id: "refs/heads/" <> &1, repository: %{slug: slug, project: %{key: key}}}

    body = %{
      title: pr.title,
      description: pr.body,
      fromRef: ref.(pr.source),
      toRef: ref.(pr.target)
    }

    with {:ok, h} <- auth(inst),
         {:ok, %{body: b}} <-
           HTTP.request("POST", base(inst), repo_path(repo) <> "/pull-requests",
             headers: h,
             json: body,
             tries: 1
           ),
         do: {:ok, %{number: b["id"], url: get_in(b, ["links", "self", Access.at(0), "href"])}}
  end

  # --- webhooks ---------------------------------------------------------------------------------------------------

  @impl Ket.Forges.Forge
  def repo_of(%{"repository" => %{"slug" => s, "project" => %{"key" => k}}}), do: k <> "/" <> s
  def repo_of(_body), do: nil

  @impl Ket.Forges.Forge
  def events(headers, nil),
    do: if(headers["x-event-key"] == "repo:refs_changed", do: [:sync], else: [])

  def events(%{"x-event-key" => "repo:refs_changed"}, body) do
    tags =
      for %{"ref" => %{"type" => "TAG"} = ref, "type" => type} = c <- body["changes"] || [],
          type in ["ADD", "UPDATE"],
          do: %{
            name: ref["displayId"],
            sha: c["toHash"],
            message: nil,
            date: GitHub.parse_time(body["date"])
          }

    branches? = Enum.any?(body["changes"] || [], &(get_in(&1, ["ref", "type"]) == "BRANCH"))

    if(tags == [], do: [], else: [{:tags, tags}]) ++ if(branches?, do: [:push], else: [])
  end

  def events(_headers, _body), do: []
end
