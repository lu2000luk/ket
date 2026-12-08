defmodule Ket.Messaging.Templates.RepoSource do
  @moduledoc """
  Repo templates (05 §11.5.1, R-28): plain files in the project's git repository referenced by `repo_paths`
  (`{"default_locale", "locales": {<locale>: {"body": "templates/welcome/en.mjml", "text": "templates/welcome/en.txt"}}}`).
  The body's extension picks the format: `.mjml`, `.html`, `.tsx` (a React email, 19 §10: `templates/<key>/email.tsx`
  with `render:` front matter), `.json` (in-app, webhook, Slack or Discord body; for Slack and Discord a `.txt` body
  is the text); `text` is a `.txt` file. A body may start with front matter (`---` / `subject:` / `preheader:` /
  `---`); subject and preheader are Liquid too.

  Each env sends what its deployed commit (`refs/ket/deployed/<env>`) holds: `version/2` reads the files there and
  finds or makes the `message_template_versions` row of that blob set (`digest`: sha256 over the paths and blob
  ids), so the deploy is the pin and every delivery records a version traceable to a commit (`content.commit`,
  `content.blobs`). Results are cached per node by `(template, commit)`.

  `check_tree/3` is a `Ket.Scripts.GitDeploy` tree check: a commit an env branch moves to must hold valid files
  for every repo template of the project (validated like a save, versions made); a template whose files are not
  in the commit yet is skipped (it cannot send there until they are).
  """
  alias Ket.{Error, Repo}
  alias Ket.Git.{Object, Store}
  alias Ket.Messaging.{Template, Templates, TemplateVersion}
  alias Ket.Messaging.Templates.Compile
  alias Ket.Scripts.GitDeploy

  import Ecto.Query, only: [from: 2]

  @cache :ket_message_templates
  @exts %{
    ".mjml" => "mjml",
    ".html" => "html",
    ".htm" => "html",
    ".tsx" => "tsx",
    ".json" => "json",
    ".txt" => "text"
  }
  @max_file 512 * 1024
  @path ~r/\A(?!\/)(?!.*(?:^|\/)\.\.?(?:\/|$))[A-Za-z0-9._\/-]{1,300}\z/

  @doc "Checks `repo_paths`: locales with a `body` (and an optional `.txt` `text`) at safe relative paths."
  @spec check_paths(term()) :: :ok | {:error, Error.t()}
  def check_paths(%{"locales" => %{} = locs} = p) when map_size(locs) in 1..50 do
    default = p["default_locale"] || locs |> Map.keys() |> Enum.min()

    bad = Enum.find_value(locs, &locale_error/1)

    cond do
      bad -> invalid(bad)
      not Map.has_key?(locs, default) -> invalid("default_locale #{default} has no paths")
      true -> :ok
    end
  end

  def check_paths(_), do: invalid("repo_paths needs locales: {<locale>: {body, text?}}")

  defp locale_error({loc, %{"body" => body} = files}) do
    cond do
      not path?(body) or ext(body) == nil ->
        "#{loc}.body must be a .mjml, .html, .tsx, .json or .txt path"

      files["text"] != nil and not text_path?(files["text"]) ->
        "#{loc}.text must be a .txt path"

      true ->
        nil
    end
  end

  defp locale_error({loc, _}), do: "#{loc} needs a body path"

  defp text_path?(p), do: path?(p) and ext(p) == "text"

  defp invalid(msg), do: {:error, Error.new(:invalid_input, msg, %{field: "repo_paths"})}

  defp path?(p), do: is_binary(p) and Regex.match?(@path, p)

  defp ext(p), do: Map.get(@exts, p |> Path.extname() |> String.downcase())

  @doc "The commit `env` runs (`refs/ket/deployed/<env>`), or nil before the repository exists."
  @spec deployed(map()) :: binary() | nil
  def deployed(env) do
    with %{} = repo <- Store.get_repo(env.project_id),
         %{sha: sha} <- Store.ref(repo, GitDeploy.deployed_ref(env.slug)) do
      sha
    else
      _ -> nil
    end
  end

  @doc "The version of `t`'s files at `commit` (a raw sha), made on first use."
  @spec version(Template.t(), binary() | nil) :: {:ok, TemplateVersion.t()} | {:error, Error.t()}
  def version(t, nil),
    do:
      {:error,
       Error.new(:not_found, "template #{t.key}: nothing is deployed to this environment yet")}

  def version(t, commit) do
    key = {:repo, t.id, commit, t.repo_paths}

    case cached(key) do
      n when is_integer(n) ->
        Templates.version(t, n)

      nil ->
        with {:ok, files} <- read(t.project_id, commit, t.repo_paths),
             {:ok, v} <- ensure(t, commit, files) do
          put(key, v.version)
          {:ok, v}
        end
    end
  end

  defp cached(key) do
    case Cachex.get(@cache, key) do
      {:ok, n} -> n
      _ -> nil
    end
  catch
    :exit, _ -> nil
  end

  defp put(key, n) do
    Cachex.put(@cache, key, n)
  catch
    :exit, _ -> :ok
  end

  @doc """
  The files of `paths` at `commit`: `{:ok, %{locale => %{"body" => {path, blob, text}, "text" => ...}}}`,
  `{:error, %Ket.Error{code: :not_found}}` when one is missing.
  """
  @spec read(String.t(), binary(), map()) :: {:ok, map()} | {:error, Error.t()}
  def read(pid, commit, %{"locales" => locs}) do
    with {:ok, root} <- root(pid, commit),
         do: Enum.reduce_while(locs, {:ok, %{}}, &read_into(pid, root, &1, &2))
  end

  def read(_pid, _commit, _paths),
    do: {:error, Error.new(:invalid_input, "the template has no repo_paths")}

  defp read_into(pid, root, {loc, files}, {:ok, acc}) do
    case read_locale(pid, root, Map.take(files, ["body", "text"])) do
      {:ok, f} -> {:cont, {:ok, Map.put(acc, loc, f)}}
      {:error, _} = e -> {:halt, e}
    end
  end

  defp read_locale(pid, root, files) do
    Enum.reduce_while(files, {:ok, %{}}, fn
      {_part, nil}, acc ->
        {:cont, acc}

      {part, path}, {:ok, acc} ->
        case blob(pid, root, path) do
          {:ok, sha, text} ->
            {:cont, {:ok, Map.put(acc, part, {path, sha, text})}}

          :error ->
            {:halt,
             {:error, Error.new(:not_found, "#{path} is not in the commit", %{path: path})}}

          :too_large ->
            {:halt, {:error, Error.new(:invalid_input, "#{path} is over 512 KiB", %{path: path})}}
        end
    end)
  end

  defp root(pid, commit) do
    with {:ok, :commit, body} <- Store.body(pid, commit),
         {:ok, c} <- Object.parse_commit(body) do
      {:ok, c.tree}
    else
      _ -> {:error, Error.new(:not_found, "commit #{Object.hex(commit)} not found")}
    end
  end

  defp blob(pid, tree, path) do
    found =
      path
      |> String.split("/", trim: true)
      |> Enum.reduce_while({"40000", tree}, fn seg, {mode, sha} ->
        case child(pid, mode, sha, seg) do
          {m, _, s} -> {:cont, {m, s}}
          _ -> {:halt, nil}
        end
      end)

    with {mode, sha} when mode not in ["40000", "160000"] <- found,
         {:ok, :blob, body} <- Store.body(pid, sha) do
      if byte_size(body) > @max_file, do: :too_large, else: {:ok, sha, body}
    else
      _ -> :error
    end
  end

  defp child(pid, "40000", sha, name) do
    with {:ok, :tree, body} <- Store.body(pid, sha),
         {:ok, entries} <- Object.parse_tree(body),
         do: Enum.find(entries, fn {_, n, _} -> n == name end)
  end

  defp child(_pid, _mode, _sha, _name), do: nil

  # the version row of this blob set: found by digest, else compiled and inserted as the next version
  defp ensure(t, commit, files) do
    blobs =
      for {_loc, parts} <- files,
          {_part, {path, sha, _}} <- parts,
          into: %{},
          do: {path, Object.hex(sha)}

    digest =
      blobs
      |> Enum.sort()
      |> Enum.map_join("\n", fn {p, s} -> p <> ":" <> s end)
      |> then(&:crypto.hash(:sha256, &1))
      |> Base.encode16(case: :lower)

    case by_digest(t.id, digest) do
      %TemplateVersion{} = v -> {:ok, v}
      nil -> make(t, commit, files, blobs, digest)
    end
  end

  defp by_digest(id, digest),
    do: Repo.one(from(v in TemplateVersion, where: v.template_id == ^id and v.digest == ^digest))

  defp make(t, commit, files, blobs, digest) do
    content = %{"default_locale" => t.repo_paths["default_locale"], "locales" => locales(files)}

    with {:ok, compiled} <- Compile.compile(t, content) do
      meta = %{
        "source" => "repo",
        "commit" => Object.hex(commit),
        "blobs" => blobs,
        "vars_schema" => t.vars_schema
      }

      Repo.transact_write(fn -> insert_new(t, commit, meta, compiled, digest) end)
    end
  end

  # under the template lock: another node may have made this blob set's version meanwhile
  defp insert_new(t, commit, meta, compiled, digest) do
    locked = Templates.lock_template(t)

    case by_digest(t.id, digest) do
      %TemplateVersion{} = v ->
        {:ok, v}

      nil ->
        n = Templates.next_version(t.id)

        v =
          Templates.insert_version!(t.id, n, meta, compiled, digest, "git:" <> Object.hex(commit))

        locked |> Ecto.Changeset.change(current_version: n) |> Repo.update!()
        {:ok, v}
    end
  end

  # file contents to the stored content shape (front matter → subject, preheader)
  defp locales(files) do
    Map.new(files, fn {loc, parts} ->
      {path, _, source} = parts["body"]
      {front, body} = front_matter(source)
      # a React email keeps its front matter (render mode) and line numbers
      body = if ext(path) == "tsx", do: source, else: body

      parts_map =
        %{ext(path) => body}
        |> put_if("subject", front["subject"])
        |> put_if("preheader", front["preheader"])
        |> put_if("text", match?({_, _, _}, parts["text"]) && elem(parts["text"], 2))

      {loc, parts_map}
    end)
  end

  defp put_if(m, _k, v) when v in [nil, false], do: m
  defp put_if(m, k, v) when is_binary(v), do: Map.put_new(m, k, v)
  defp put_if(m, k, v), do: Map.put_new(m, k, to_string(v))

  defp front_matter("---\n" <> rest = body) do
    case String.split(rest, ~r/\r?\n---\r?\n/, parts: 2) do
      [fm, content] ->
        {fields(fm), content}

      _ ->
        {%{}, body}
    end
  end

  defp front_matter("---\r\n" <> rest), do: front_matter("---\n" <> rest)
  defp front_matter(body), do: {%{}, body}

  # `key: value` lines (yaml_elixir is dev/test only); a value may be quoted
  defp fields(fm) do
    for line <- String.split(fm, ~r/\r?\n/),
        [k, v] <- [String.split(line, ":", parts: 2)],
        k = String.trim(k),
        k in ~w(subject preheader),
        into: %{},
        do: {k, unquote_value(String.trim(v))}
  end

  defp unquote_value(<<q, rest::binary>> = v) when q in [?", ?'] do
    if String.ends_with?(rest, <<q>>), do: String.slice(rest, 0..-2//1), else: v
  end

  defp unquote_value(v), do: v

  # --- Ket.Scripts.GitDeploy tree check ----------------------------------------------------------------------------

  @doc """
  Validates every repo template of project `pid` at `commit` (versions are made as a side effect). `:ok` or
  `{:ng, "template invalid: <path>: <first error>"}`.
  """
  @spec check_tree(String.t(), map() | nil, binary()) :: :ok | {:ng, String.t()}
  # free branches (env nil) are not checked: templates send from env deploys only
  def check_tree(_pid, nil, _commit), do: :ok

  def check_tree(pid, _env, commit) do
    from(t in Template,
      where: t.project_id == ^pid and t.source == "repo" and is_nil(t.deleted_at)
    )
    |> Repo.all()
    |> Enum.find_value(:ok, &check_one(&1, commit))
  end

  defp check_one(t, commit) do
    case version(t, commit) do
      {:ok, _} -> nil
      {:error, %Error{code: :not_found}} -> nil
      {:error, %Error{} = e} -> {:ng, "template invalid: #{where(t, e)}#{first(e)}"}
    end
  end

  defp where(t, %Error{details: %{errors: [%{locale: loc} | _]}}) when is_binary(loc) do
    case get_in(t.repo_paths, ["locales", loc, "body"]) do
      path when is_binary(path) -> path <> ": "
      _ -> ""
    end
  end

  defp where(_t, %Error{details: %{path: path}}), do: path <> ": "
  defp where(t, _e), do: "#{t.key}: "

  defp first(%Error{details: %{errors: [e | _]}}), do: e.message
  defp first(%Error{message: m}), do: m
end
