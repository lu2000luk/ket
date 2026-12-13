defmodule Ket.Docs do
  @moduledoc """
  The markdown docs this release bundles (R-4, 07 §7): the files under `priv/docs/` (a copy of `docs/` without
  `docs/plan`, filled at image build), read by the docs Ops (`docs.search`, `docs.read`, `docs.script_api`) and the
  MCP `ket://docs/*` resources. In a checkout whose `priv/docs/` holds only its README the repo's `docs/` is read
  instead; `config :ket, Ket.Docs, root: dir` overrides both (tests).

  `search/2` is BM25 (k1 1.2, b 0.75) over each file's title and body; the index is built on first use and kept in
  `:persistent_term` per root (docs change only with a release). `script_types/0` is the `@ket/script-types`
  `index.d.ts` this server was compiled with.

  A page moved by the docs site (30 §6.2) names its old paths on its first line, `<!-- ket: aliases=a.md,b.md -->`;
  `read/2` answers those paths with the page, so old links keep working.

  The generated REST and MCP references (`reference/api/`, `reference/mcp/`: one page per Op and per toolset, #121)
  are readable but neither searched nor listed: they repeat `ops.describe`, and a thousand near-identical pages would
  outrank the guides.

  Docs sources (30 §14, #611): the tree read here is the node's active local tree (`Ket.Docs.Store`: the bundled
  one or a downloaded bundle, `Ket.Docs.Bundles`); `Ket.Docs.Source` answers the docs Ops from it or from a remote
  docs MCP (`Ket.Docs.Remote`, `KET_DOCS_MCP`).
  """
  use Boundary,
    deps: [Ket.Egress, Ket.Error, Ket.ID, Ket.Repo, Ket.Storage],
    exports: [Bundle, Bundles, Remote, Source, Store]

  alias Ket.Docs.{Bundles, Jobs, Store}

  @repo_docs Path.expand("../../../docs", __DIR__)
  @types_path Path.expand("../../../packages/script-types/index.d.ts", __DIR__)
  @external_resource @types_path
  @types File.read!(@types_path)
  @max_file 512 * 1024
  @unindexed ["reference/api/", "reference/mcp/"]

  @doc "The docs directory this node reads: the active bundle's (`Ket.Docs.Store`), else the bundled one."
  @spec root() :: String.t()
  def root do
    case Store.active() do
      %{root: dir} -> dir
      nil -> bundled_root()
    end
  end

  @doc "The image's bundled docs directory (`config :ket, Ket.Docs, root:` in tests)."
  @spec bundled_root() :: String.t()
  def bundled_root do
    case Application.get_env(:ket, __MODULE__, [])[:root] do
      nil -> default_root()
      dir -> dir
    end
  end

  @doc "The release line of the active tree: the bundle's `x.y`, else this server's."
  @spec version() :: String.t()
  def version do
    case Store.active() do
      %{version: v} -> v
      nil -> Bundles.line()
    end
  end

  @doc "Oban contributions: the daily auto refresh check (default queue)."
  def jobs, do: [crontab: [Jobs.Refresh.cron()]]

  # a constant directory of the release (or the checkout), never a client path
  # sobelow_skip ["Traversal.FileModule"]
  defp default_root do
    priv = Application.app_dir(:ket, "priv/docs")

    bundled? = match?({:ok, [_, _ | _]}, File.ls(priv))
    if bundled? or not File.dir?(@repo_docs), do: priv, else: @repo_docs
  end

  @doc """
  `text` without its pointers into `docs/plan` (not published): `(01 §13)`, `(plan 11 §12.4)`, `(OD-61, 04 §3.6)`,
  `(R-25)`. For generated user text; the docs site drops the same ones from reference data (`stripPlanRefs`).
  """
  @spec strip_plan_refs(String.t()) :: String.t()
  def strip_plan_refs(text),
    do: String.replace(text, ~r/\s*\((?:plan:? )?(?:\d\d §|OD-\d|R-\d|ADR-\d)[^)]*\)/u, "")

  @doc "Every bundled markdown file as `{path, title}` (path relative to the root, `/`-separated), sorted by path."
  @spec files() :: [{String.t(), String.t()}]
  def files, do: index().files

  @doc "Old paths of moved pages (their first-line `aliases=`), each mapped to the page's path now."
  @spec moved() :: %{String.t() => String.t()}
  def moved, do: index().aliases

  @doc "The markdown of one bundled file; with `section` only that heading's part (anchor = GitHub-style slug)."
  @spec read(String.t(), String.t() | nil) :: {:ok, String.t()} | {:error, :not_found}
  def read(path, section \\ nil) do
    %{docs: docs, aliases: aliases} = index()
    path = normalize(path)

    case Map.fetch(docs, Map.get(aliases, path, path)) do
      {:ok, %{text: text}} when section in [nil, ""] -> {:ok, text}
      {:ok, %{text: text}} -> cut(text, section)
      :error -> {:error, :not_found}
    end
  end

  # `docs/guides/x`, `/guides/x.md` and `guides/x.md` name the same file; `.txt` files keep their name
  defp normalize(path) do
    path = path |> String.trim() |> String.trim_leading("/") |> String.replace_prefix("docs/", "")
    if String.ends_with?(path, [".md", ".txt"]), do: path, else: path <> ".md"
  end

  @doc "Whether the tree holds the markdown or text file `path` (same names as `read/2`)."
  @spec exists?(String.t()) :: boolean()
  def exists?(path), do: Map.has_key?(index().docs, normalize(path))

  @doc """
  `llms-full.txt` (07 §7): the bundled file when the tree has one, else every searchable markdown file concatenated
  (the generated API and MCP references stay out), each after a `<!-- source: <path> -->` line. With `section` (a top
  directory, e.g. `guides`) only that directory's files; an unknown section is `:not_found`. Kept per root and
  section in `:persistent_term`, like the index.
  """
  @spec llms_full_txt(String.t() | nil) :: {:ok, String.t()} | {:error, :not_found}
  def llms_full_txt(section \\ nil) do
    bundled = if section, do: section <> "/llms-full.txt", else: "llms-full.txt"

    case read(bundled) do
      {:ok, text} -> {:ok, text}
      {:error, :not_found} -> full(section)
    end
  end

  defp full(section) do
    key = {__MODULE__, :full, root(), section}

    case :persistent_term.get(key, nil) do
      nil ->
        prefix = if section, do: section <> "/", else: ""
        %{docs: docs} = index()

        paths =
          for {path, _} <- files(),
              String.ends_with?(path, ".md"),
              String.starts_with?(path, prefix),
              do: path

        if section != nil and paths == [] do
          {:error, :not_found}
        else
          text =
            Enum.map_join(
              paths,
              "\n\n",
              &"<!-- source: #{&1} -->\n\n#{String.trim(docs[&1].text)}\n"
            )

          :persistent_term.put(key, text)
          {:ok, text}
        end

      text ->
        {:ok, text}
    end
  end

  @doc """
  The nav tree under `path` (a folder such as `guides`; the root when nil or empty), two levels deep, as the docs
  site's `docs_sections` answers it: `%{path, sections: [%{path, title, description, children | more}]}`. A
  folder's entry is its `README.md` (title, description), a file's its H1 and first paragraph; deeper levels carry
  `more: true`. The generated API and MCP references are not listed (`files/0`).
  """
  @spec sections(String.t() | nil) :: {:ok, map()} | {:error, :not_found}
  def sections(path \\ nil) do
    prefix =
      (path || "")
      |> String.trim()
      |> String.trim("/")
      |> String.replace_prefix("docs/", "")
      |> String.replace_suffix("/README.md", "")
      |> String.trim_trailing("/")

    prefix = if prefix == "docs", do: "", else: prefix
    %{docs: docs} = idx = index()
    md = for {p, _} <- idx.files, String.ends_with?(p, ".md"), do: p
    prefix = moved_folder(prefix, md, idx.aliases)

    under =
      if prefix == "", do: md, else: Enum.filter(md, &String.starts_with?(&1, prefix <> "/"))

    if prefix != "" and under == [],
      do: {:error, :not_found},
      else: {:ok, %{path: prefix, sections: level(under, prefix, docs, 2)}}
  end

  # an old folder path (an alias of a moved README) lists the folder it moved to, as docs.read follows file aliases
  defp moved_folder(prefix, md, aliases) do
    with true <- prefix != "" and not Enum.any?(md, &String.starts_with?(&1, prefix <> "/")),
         "" <> readme <- aliases[prefix <> "/README.md"],
         true <- Path.basename(readme) == "README.md" do
      readme |> String.replace_suffix("README.md", "") |> String.trim_trailing("/")
    else
      _ -> prefix
    end
  end

  defp level(paths, prefix, docs, depth) do
    paths
    |> Enum.group_by(&(&1 |> rel(prefix) |> String.split("/") |> hd()))
    |> Enum.sort()
    |> Enum.reject(fn {name, _} -> name == "README.md" end)
    |> Enum.map(fn {name, ps} -> entry(join(prefix, name), ps, docs, depth) end)
  end

  defp rel(p, ""), do: p
  defp rel(p, prefix), do: String.replace_prefix(p, prefix <> "/", "")

  defp join("", name), do: name
  defp join(prefix, name), do: prefix <> "/" <> name

  defp entry(full, [full], docs, _depth),
    do: %{path: full, title: docs[full].title, description: description(docs[full].text)}

  defp entry(full, ps, docs, depth) do
    readme = full <> "/README.md"
    children = ps -- [readme]
    d = docs[readme]

    base = %{
      path: full,
      title: if(d, do: d.title, else: full |> Path.basename() |> String.capitalize()),
      description: d && description(d.text)
    }

    cond do
      depth > 1 -> Map.put(base, :children, level(children, full, docs, depth - 1))
      children != [] -> Map.put(base, :more, true)
      true -> base
    end
  end

  # the first prose line under the title
  defp description(text) do
    text
    |> String.split("\n")
    |> Enum.map(&String.trim/1)
    |> Enum.find(&(&1 != "" and not String.starts_with?(&1, ["#", "<!--", "|", "```", ">"])))
    |> case do
      nil -> nil
      line -> String.slice(line, 0, 200)
    end
  end

  @doc """
  The docs site URL of docs file `path` when the site is reachable: `<KET_PUBLIC_URL>/docs/<page>` with the docs
  container (`KET_DOCS_UPSTREAM`), else `<KET_DOCS_PUBLIC_URL>/<page>`; nil without either (the help sheet).
  """
  @spec site_url(String.t()) :: String.t() | nil
  def site_url(path) do
    boot = Application.get_env(:ket, :boot, [])

    page =
      path
      |> normalize()
      |> String.replace_suffix(".md", "")
      |> String.replace_suffix("README", "")
      |> String.trim_trailing("/")

    cond do
      boot[:docs_upstream] not in [nil, ""] and boot[:public_url] not in [nil, ""] ->
        String.trim_trailing(boot[:public_url], "/") <> "/docs/" <> page

      boot[:docs_public_url] not in [nil, ""] ->
        String.trim_trailing(boot[:docs_public_url], "/") <> "/" <> page

      true ->
        nil
    end
  end

  @doc "The best `limit` files for `query`: `[%{path, title, snippet, score}]`, highest score first."
  @spec search(String.t(), pos_integer()) :: [map()]
  def search(query, limit \\ 10) do
    %{searchable: docs, df: df, n: n, avg: avg} = index()
    terms = query |> tokens() |> Enum.uniq()

    docs
    |> Enum.map(fn {path, d} -> {path, d, bm25(terms, d, df, n, avg)} end)
    |> Enum.filter(fn {_, _, score} -> score > 0 end)
    |> Enum.sort_by(fn {path, _, score} -> {-score, path} end)
    |> Enum.take(limit)
    |> Enum.map(fn {path, d, score} ->
      %{path: path, title: d.title, snippet: snippet(d.text, terms), score: Float.round(score, 3)}
    end)
  end

  defp bm25(terms, d, df, n, avg) do
    Enum.reduce(terms, 0.0, fn t, acc ->
      case Map.get(d.tf, t, 0) do
        0 ->
          acc

        f ->
          idf = :math.log(1 + (n - df[t] + 0.5) / (df[t] + 0.5))
          acc + idf * f * 2.2 / (f + 1.2 * (0.25 + 0.75 * d.len / avg))
      end
    end)
  end

  defp snippet(text, terms) do
    lines = text |> String.split("\n") |> Enum.reject(&(String.trim(&1) == ""))
    hit = Enum.find(lines, hd(lines ++ [""]), fn l -> Enum.any?(tokens(l), &(&1 in terms)) end)
    hit |> String.trim() |> String.slice(0, 240)
  end

  @doc """
  The `llms.txt` index (llmstxt.org): the bundled `llms.txt` when there is one, else generated from the files:
  `# Ket`, a summary, then one `## <section>` list of `- [Title](<prefix><path>)` per top directory. The HTTP routes
  pass `"/docs/"` so the links of the root `/llms.txt` resolve; the MCP resource keeps them relative.
  """
  @spec llms_txt(String.t()) :: String.t()
  def llms_txt(prefix \\ "") do
    case read("llms.txt") do
      {:ok, text} ->
        text

      {:error, :not_found} ->
        sections =
          files()
          |> Enum.group_by(fn {path, _} -> path |> String.split("/") |> section_name() end)
          |> Enum.sort()
          |> Enum.map(fn {name, fs} ->
            "## #{name}\n\n" <> Enum.map_join(fs, "\n", &link(&1, prefix))
          end)

        "# Ket\n\n> Self-hosted product analytics, feature flags, crash reporting, scripts and an AI proxy.\n\n" <>
          Enum.join(sections, "\n\n") <> "\n"
    end
  end

  defp link({path, title}, prefix), do: "- [#{title}](#{prefix}#{path})"

  defp section_name([_file]), do: "Overview"
  defp section_name([dir | _]), do: dir |> String.replace("-", " ") |> String.capitalize()

  @doc "The `@ket/script-types` declarations (`index.d.ts`) of this server version."
  @spec script_types() :: String.t()
  def script_types, do: @types

  @doc """
  One symbol of `@ket/script-types` with its JSDoc: the declaration whose name is `symbol` (an interface, type,
  function, const or a member like `utils.kv` / `kv`), as the d.ts text of that declaration.
  """
  @spec script_api(String.t()) :: {:ok, String.t()} | {:error, :not_found}
  def script_api(symbol) do
    name = symbol |> String.split(".") |> List.last() |> Regex.escape()

    decl =
      ~r/^(\s*)((?:export\s+|declare\s+)*(?:interface|type|function|const|let|class|namespace)\s+#{name}\b|#{name}\??\s*[(:<])/m

    case Regex.run(decl, @types, return: :index) do
      [{start, _} | _] -> {:ok, with_jsdoc(start) <> declaration(start)}
      nil -> {:error, :not_found}
    end
  end

  # the `/** ... */` block right above the declaration
  defp with_jsdoc(start) do
    before = binary_part(@types, 0, start)

    case Regex.run(~r{(/\*\*(?:(?!\*/).)*\*/)\s*\z}s, before) do
      [_, doc] -> doc <> "\n"
      nil -> ""
    end
  end

  # the declaration up to its end: a balanced `{...}` block or the line, capped at 8 KB
  defp declaration(start) do
    rest = binary_part(@types, start, min(byte_size(@types) - start, 8192))
    [first | _] = String.split(rest, "\n", parts: 2)

    if String.contains?(first, "{") and not balanced?(first),
      do: take_block(rest, 0, 0),
      else: String.trim_trailing(first)
  end

  defp balanced?(line), do: count(line, "{") == count(line, "}")
  defp count(s, c), do: length(String.split(s, c)) - 1

  defp take_block(rest, i, depth) when i < byte_size(rest) do
    case :binary.at(rest, i) do
      ?{ -> take_block(rest, i + 1, depth + 1)
      ?} when depth == 1 -> binary_part(rest, 0, i + 1)
      ?} -> take_block(rest, i + 1, depth - 1)
      _ -> take_block(rest, i + 1, depth)
    end
  end

  defp take_block(rest, _i, _depth), do: rest

  # -- index ------------------------------------------------------------------------------------------------------

  @doc false
  # Ket.Docs.Store: drops the cached index and llms-full texts of a tree that is no longer active
  @spec forget(String.t()) :: :ok
  def forget(dir) do
    for {{__MODULE__, :full, ^dir, _} = key, _} <- :persistent_term.get(),
        do: :persistent_term.erase(key)

    :persistent_term.erase({__MODULE__, dir})
    :ok
  end

  defp index do
    dir = root()

    case :persistent_term.get({__MODULE__, dir}, nil) do
      nil ->
        idx = build(dir)
        :persistent_term.put({__MODULE__, dir}, idx)
        idx

      idx ->
        idx
    end
  end

  # the docs directory of the release; the wildcard only yields files under it
  # sobelow_skip ["Traversal.FileModule"]
  defp build(dir) do
    docs =
      for abs <- Path.wildcard(Path.join(dir, "**/*.{md,txt}")),
          path = Path.relative_to(abs, dir),
          not String.starts_with?(path, "plan/"),
          File.stat!(abs).size <= @max_file,
          into: %{} do
        text = File.read!(abs)
        toks = tokens(text)
        title = title(text, path)

        {path,
         %{
           text: text,
           title: title,
           len: length(toks),
           tf: Enum.frequencies(tokens(title) ++ tokens(title) ++ toks)
         }}
      end

    aliases =
      for {path, %{text: text}} <- docs,
          old <- aliases(text),
          not Map.has_key?(docs, old),
          into: %{},
          do: {old, path}

    searchable = Map.reject(docs, fn {path, _} -> String.starts_with?(path, @unindexed) end)
    n = max(map_size(searchable), 1)
    total = searchable |> Map.values() |> Enum.map(& &1.len) |> Enum.sum()
    df = searchable |> Map.values() |> Enum.flat_map(&Map.keys(&1.tf)) |> Enum.frequencies()

    %{
      docs: docs,
      aliases: aliases,
      searchable: searchable,
      df: df,
      n: n,
      avg: max(total / n, 1),
      files: searchable |> Enum.map(fn {p, d} -> {p, d.title} end) |> Enum.sort()
    }
  end

  # the `aliases=` of the first-line metadata comment (the docs site's format, apps/docs/app/content/tree.ts)
  defp aliases(text) do
    case Regex.run(~r/\A\s*<!--\s*ket:(.*?)-->/, text) do
      [_, meta] ->
        for "aliases=" <> list <- String.split(meta),
            a <- String.split(list, ",", trim: true),
            old = a |> String.trim_leading("/") |> normalize(),
            # `guides/x/README.md` is also asked for as `guides/x`
            form <- Enum.uniq([old, String.replace_suffix(old, "/README.md", ".md")]),
            do: form

      nil ->
        []
    end
  end

  defp title(text, path) do
    case Regex.run(~r/^#\s+(.+)$/m, text) do
      [_, t] -> String.trim(t)
      nil -> path
    end
  end

  defp tokens(text) do
    ~r/[a-z0-9_]{2,}/
    |> Regex.scan(String.downcase(text))
    |> List.flatten()
  end

  defp cut(text, section) do
    want = slug(section)
    lines = String.split(text, "\n")

    case Enum.find_index(lines, &(heading(&1) != nil and slug(elem(heading(&1), 1)) == want)) do
      nil ->
        {:error, :not_found}

      i ->
        {level, _} = heading(Enum.at(lines, i))

        part =
          lines
          |> Enum.drop(i)
          |> Enum.with_index()
          |> Enum.take_while(fn {l, j} -> j == 0 or not deeper_or_same?(heading(l), level) end)
          |> Enum.map_join("\n", &elem(&1, 0))

        {:ok, String.trim_trailing(part) <> "\n"}
    end
  end

  defp deeper_or_same?(nil, _level), do: false
  defp deeper_or_same?({l, _}, level), do: l <= level

  defp heading(line) do
    case Regex.run(~r/^(\#{1,6})\s+(.+?)\s*$/, line) do
      [_, hashes, text] -> {String.length(hashes), text}
      nil -> nil
    end
  end

  defp slug(s),
    do:
      s
      |> String.downcase()
      |> String.trim_leading("#")
      |> String.replace(~r/[^a-z0-9 _-]/u, "")
      |> String.trim()
      |> String.replace(" ", "-")
end
