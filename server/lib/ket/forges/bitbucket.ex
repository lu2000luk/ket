defmodule Ket.Forges.Bitbucket do
  @moduledoc """
  Kind `bitbucket` (Bitbucket Cloud, 14 §4.1): a repository / project / workspace access token (Bearer) or a scoped
  API token (Basic `email:token`). App passwords are refused: no new ones since 2025-09-09 and the rest were
  disabled on 2026-06-09. Bitbucket has no release object, so releases come from tags; debug files from the
  repository's Downloads (Pipelines artifacts have no public API). Polling defaults are doubled (1000 requests/h).
  """
  use Ket.Forges.Forge, kind: "bitbucket"

  alias Ket.Forges.{GitHub, HTTP}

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
    tags =
      for %{"new" => %{"type" => "tag"} = n} <- get_in(body, ["push", "changes"]) || [],
          do: tag(n)

    if tags == [], do: [], else: [{:tags, tags}]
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

  alias Ket.Forges.{GitHub, HTTP}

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

    if tags == [], do: [], else: [{:tags, tags}]
  end

  def events(_headers, _body), do: []
end
