defmodule Ket.Scripts.Deps do
  @moduledoc """
  npm imports through esm.sh (03 §9.2 step 2, OD-76). Any package is allowed; the result is pinned per version.

  `resolve/2` takes the bare specifiers a script imports (`react`, `react/jsx-runtime`, `@scope/pkg/sub`) and:

  1. picks a range per package (`package.json` `dependencies`, else `latest`); a lock (the upload's, or the script's
     previous version's) whose version still satisfies the range is reused, so a rebuild never upgrades silently;
     `update: true` re-resolves;
  2. resolves the exact version from `GET <KET_ESM_URL>/<pkg>@<range>?target=es2024` (redirects followed, else the
     version esm.sh's stub imports), then fetches `/<pkg>@<version><subpath>?target=es2024` and every module it
     imports by absolute path, recursively;
  3. writes each module as `deps/<hash>.mjs` with its imports rewritten to those relative names, and records each
     file's sha256 in the lock (`script_versions.deps`):

         %{"<pkg>" => %{"version" => "18.3.1", "range" => "^18", "entries" => %{"<specifier>" => "<esm path>"},
                       "files" => %{"<esm path>" => "<sha256 hex>"}, "types" => "<X-TypeScript-Types url>" | nil}}

  Fetched files are cached content-addressed in `Ket.Storage` (`script-deps/<sha256>`) with an index by URL
  (`script-deps/url/<sha256(url)>`, only URLs that name an exact version, which are immutable), so other scripts and
  rebuilds do not refetch and a locked rebuild needs no network at all. A file whose sha256 differs from its lock is
  an integrity error. Limits: 500 files, 20 MB, 30 s for the whole step. esm.sh unreachable and nothing cached is a
  diagnostic naming the package. Air-gapped installs point `KET_ESM_URL` at a self-hosted esm.sh.
  """
  require Logger

  @max_files 500
  @max_bytes 20 * 1024 * 1024
  @budget_ms 30_000
  @target "es2024"
  @finch Ket.Scripts.Deps.Finch
  @pkg ~r/^(@[a-z0-9][a-z0-9._~-]*\/)?[a-z0-9][a-z0-9._~-]*$/i
  @import ~r/(\bfrom\s*|\bimport\s*\(\s*|\bimport\s*)(["'])([^"'\n]+)\2/

  @doc "The esm.sh base URL (`KET_ESM_URL`, default `https://esm.sh`), without a trailing slash."
  def base_url,
    do:
      String.trim_trailing(
        Application.get_env(:ket, :boot, [])[:esm_url] || "https://esm.sh",
        "/"
      )

  @doc "Splits a bare specifier into `{package, subpath}`; `:error` when it is not an npm package path."
  @spec split(String.t()) :: {:ok, {String.t(), String.t()}} | :error
  def split(spec) do
    parts = String.split(spec, "/")

    {pkg, rest} =
      case parts do
        ["@" <> _ = scope, name | rest] -> {scope <> "/" <> name, rest}
        [name | rest] -> {name, rest}
      end

    sub = if rest == [], do: "", else: "/" <> Enum.join(rest, "/")

    if pkg =~ @pkg and (sub == "" or sub =~ ~r/^(\/[A-Za-z0-9._@~+-]+)+$/),
      do: {:ok, {pkg, sub}},
      else: :error
  end

  @doc """
  Resolves `specifiers`. Opts: `:ranges` (`%{pkg => range}`), `:lock` (a previous lock), `:update` (ignore the
  lock), `:base` (default `base_url/0`). Returns `{:ok, %{lock, files: %{"deps/<h>.mjs" => source}, aliases:
  %{specifier => "./deps/<h>.mjs"}, fetched, cached}}` or `{:error, [diagnostic]}`.
  """
  @spec resolve([String.t()], keyword()) :: {:ok, map()} | {:error, [map()]}
  def resolve(specifiers, opts \\ []) do
    st = %{
      base: opts[:base] || base_url(),
      deadline: System.monotonic_time(:millisecond) + Keyword.get(opts, :budget_ms, @budget_ms),
      bytes: :counters.new(1, []),
      fetched: :counters.new(1, []),
      cached: :counters.new(1, []),
      files: :counters.new(1, []),
      memo: :ets.new(:ket_deps, [:public, :set])
    }

    try do
      with {:ok, pkgs} <- group(specifiers) do
        lock = if opts[:update], do: %{}, else: opts[:lock] || %{}
        ranges = opts[:ranges] || %{}

        pkgs
        |> Enum.reduce_while({:ok, %{}}, fn {pkg, specs}, {:ok, acc} ->
          case package(pkg, specs, Map.get(ranges, pkg) || "latest", lock[pkg], st) do
            {:ok, entry} -> {:cont, {:ok, Map.put(acc, pkg, entry)}}
            {:error, msg} -> {:halt, {:error, [diag(msg, pkg)]}}
          end
        end)
        |> finish(st)
      end
    after
      :ets.delete(st.memo)
    end
  end

  defp group(specifiers) do
    Enum.reduce_while(Enum.uniq(specifiers), {:ok, %{}}, fn s, {:ok, acc} ->
      case split(s) do
        {:ok, {pkg, sub}} -> {:cont, {:ok, Map.update(acc, pkg, [{s, sub}], &[{s, sub} | &1])}}
        :error -> {:halt, {:error, [diag("#{inspect(s)} is not an npm package specifier", s)]}}
      end
    end)
  end

  defp finish({:ok, lock}, st) do
    files =
      for {_pkg, %{"files" => fs}} <- lock, {path, _} <- fs, into: %{} do
        [{^path, src}] = :ets.lookup(st.memo, path)
        {local(path), rewrite(src, path, st.base)}
      end

    aliases =
      for {_pkg, %{"entries" => es}} <- lock,
          {spec, path} <- es,
          into: %{},
          do: {spec, "./" <> local(path)}

    {:ok,
     %{
       lock: lock,
       files: files,
       aliases: aliases,
       fetched: :counters.get(st.fetched, 1),
       cached: :counters.get(st.cached, 1)
     }}
  end

  defp finish(error, _st), do: error

  # --- one package -------------------------------------------------------------------------------------------

  defp package(pkg, specs, range, locked, st) do
    locked = if locked && satisfies?(locked["version"], range), do: locked, else: %{}

    with {:ok, version, types} <- version(pkg, range, locked["version"], st),
         entries = entries(pkg, version, specs, locked["entries"] || %{}),
         {:ok, files} <- walk(Map.values(entries), locked["files"] || %{}, st) do
      {:ok,
       %{
         "version" => version,
         "range" => range,
         "entries" => entries,
         "files" => files,
         "types" => types || entry_types(entries, st) || locked["types"]
       }}
    end
  end

  defp entries(pkg, version, specs, locked) do
    Map.new(specs, fn {spec, sub} ->
      {spec, locked[spec] || "/#{pkg}@#{version}#{sub}?target=#{@target}"}
    end)
  end

  defp entry_types(entries, st) do
    Enum.find_value(Map.values(entries), fn p ->
      case :ets.lookup(st.memo, {:types, p}) do
        [{_, t}] -> t
        [] -> nil
      end
    end)
  end

  defp version(_pkg, _range, v, _st) when is_binary(v), do: {:ok, v, nil}

  defp version(pkg, range, nil, st) do
    case Version.parse(range) do
      {:ok, _} ->
        {:ok, range, nil}

      :error ->
        path =
          if range in ["latest", "*", ""],
            do: "/#{pkg}",
            else: "/#{pkg}@#{URI.encode(range, &URI.char_unreserved?/1)}"

        # a redirect to an exact version is not followed: the entry is then loaded through the cache
        with {:ok, %{body: body, path: final, types: types}} <-
               http(path <> "?target=#{@target}", st, 0, true),
             {:ok, v} <- exact(pkg, final, body) do
          {:ok, v, types}
        else
          {:error, msg} -> {:error, "cannot resolve #{pkg}@#{range}: #{msg}"}
        end
    end
  end

  # the version from the redirect target, else from the first module path the stub imports
  defp exact(pkg, final, body) do
    esc = Regex.escape(pkg)

    # a 200 stub keeps the range (`/react@18`) in `final`, so a non-exact path match falls through to the body
    [
      Regex.run(~r{^/(?:v\d+/)?#{esc}@([0-9][^/?#]*)}, final, capture: :all_but_first),
      Regex.run(~r{["'/](?:v\d+/)?#{esc}@([0-9][^/?#"']*)[/?"']}, body, capture: :all_but_first)
    ]
    |> Enum.find_value({:error, "esm.sh answered no exact version"}, fn
      [v] -> match?({:ok, _}, Version.parse(v)) && {:ok, v}
      nil -> nil
    end)
  end

  # breadth-first over the import graph from `roots`; every file's content goes into the memo table
  defp walk(roots, known, st), do: walk(Enum.uniq(roots), MapSet.new(), known, %{}, st)

  defp walk([], _seen, _known, files, _st), do: {:ok, files}

  defp walk(frontier, seen, known, files, st) do
    seen = Enum.reduce(frontier, seen, &MapSet.put(&2, &1))
    # the file limit is per resolve, across every package
    :counters.add(st.files, 1, length(frontier))

    if :counters.get(st.files, 1) > @max_files do
      {:error, "more than #{@max_files} dependency files"}
    else
      results =
        frontier
        |> Task.async_stream(&{&1, load(&1, known[&1], st)},
          max_concurrency: 8,
          timeout: max(remaining(st), 0) + 1_000,
          on_timeout: :kill_task,
          ordered: true
        )
        |> Enum.map(fn
          {:ok, r} -> r
          {:exit, _} -> {nil, {:error, "the 30 s dependency budget ran out"}}
        end)

      case Enum.find(results, &match?({_, {:error, _}}, &1)) do
        {_, {:error, msg}} -> {:error, msg}
        nil -> walk(next(results, seen, st), seen, known, add_files(results, files), st)
      end
    end
  end

  defp add_files(results, files),
    do: Enum.reduce(results, files, fn {p, {:ok, sha, _}}, acc -> Map.put(acc, p, sha) end)

  defp next(results, seen, st) do
    for {p, {:ok, _, src}} <- results,
        dep <- imports(src, p, st.base),
        not MapSet.member?(seen, dep),
        uniq: true,
        do: dep
  end

  # content of one esm path: memo, then the storage cache (by locked sha, then by URL), then the network
  defp load(path, sha, st) do
    case :ets.lookup(st.memo, path) do
      [{_, src}] ->
        {:ok, sha256(src), src}

      [] ->
        with {:ok, src} <- cached(path, sha, st) || fetch(path, sha, st) do
          :ets.insert(st.memo, {path, src})
          {:ok, sha256(src), src}
        end
    end
  end

  defp cached(path, sha, st) do
    from_lock = sha && read("script-deps/" <> sha, sha)

    found =
      from_lock ||
        (immutable?(path) &&
           case Ket.Storage.get(index_key(st.base <> path)) do
             {:ok, s} -> read("script-deps/" <> String.trim(s), sha || String.trim(s))
             _ -> nil
           end)

    if found do
      :counters.add(st.cached, 1, 1)
      count_bytes(found, st)
    end
  end

  defp read(key, sha) do
    case Ket.Storage.get(key) do
      {:ok, bin} -> if sha256(bin) == sha, do: bin
      _ -> nil
    end
  end

  defp fetch(path, sha, st) do
    with {:ok, %{body: body, types: types}} <- http(path, st),
         :ok <- integrity(path, body, sha),
         {:ok, _} <- count_bytes(body, st) do
      :counters.add(st.fetched, 1, 1)
      if types, do: :ets.insert(st.memo, {{:types, path}, types})
      store(path, body, st)
      {:ok, body}
    end
  end

  defp integrity(_path, _body, nil), do: :ok

  defp integrity(path, body, sha) do
    if sha256(body) == sha,
      do: :ok,
      else: {:error, "integrity check failed for #{path}: its sha256 differs from the lock"}
  end

  defp count_bytes(src, st) do
    :counters.add(st.bytes, 1, byte_size(src))

    if :counters.get(st.bytes, 1) > @max_bytes,
      do: {:error, "dependencies are over #{div(@max_bytes, 1024 * 1024)} MB"},
      else: {:ok, src}
  end

  defp store(path, body, st) do
    sha = sha256(body)

    with {:ok, _} <- Ket.Storage.put("script-deps/" <> sha, body),
         true <- immutable?(path),
         {:ok, _} <- Ket.Storage.put(index_key(st.base <> path), sha) do
      :ok
    else
      false -> :ok
      e -> Logger.warning("script deps cache write failed: #{inspect(e)}")
    end
  end

  # a path naming an exact version (`/react@18.3.1/...`) never changes; a range or `latest` does
  defp immutable?(path), do: path =~ ~r{@\d+\.\d+\.\d+}

  defp index_key(url), do: "script-deps/url/" <> sha256(url)

  # --- HTTP --------------------------------------------------------------------------------------------------

  defp http(path, st, hops \\ 0, stop_at_exact \\ false)
  defp http(_path, _st, 5, _), do: {:error, "too many redirects"}

  defp http(path, st, hops, stop_at_exact) do
    ms = remaining(st)

    if ms <= 0 do
      {:error, "the 30 s dependency budget ran out"}
    else
      req = Finch.build(:get, st.base <> path, [{"user-agent", "ket-build"}])
      opts = [receive_timeout: min(ms, 15_000), pool_timeout: min(ms, 5_000)]
      cap = @max_bytes - :counters.get(st.bytes, 1)

      req |> stream(cap, opts) |> answer(path, st, hops, stop_at_exact)
    end
  end

  defp answer({:ok, {s, headers, _}}, path, st, hops, stop_at_exact)
       when s in [301, 302, 303, 307, 308] do
    case same_origin(header(headers, "location"), path, st.base) do
      {:ok, next} ->
        if stop_at_exact and immutable?(next),
          do: {:ok, %{body: "", path: next, types: nil}},
          else: http(next, st, hops + 1, stop_at_exact)

      :error ->
        {:error, "esm.sh redirected to another origin"}
    end
  end

  defp answer(res, path, _st, _hops, _stop) do
    case res do
      {:ok, {200, headers, body}} ->
        {:ok, %{body: body, path: path, types: header(headers, "x-typescript-types")}}

      {:ok, {s, _, _}} ->
        {:error, "esm.sh answered #{s} for #{path}"}

      {:error, :too_large} ->
        {:error, "dependencies are over #{div(@max_bytes, 1024 * 1024)} MB"}

      {:error, e} ->
        {:error,
         "esm.sh unreachable (#{if is_exception(e), do: Exception.message(e), else: inspect(e)})"}
    end
  end

  defp stream(req, cap, opts) do
    acc = {nil, [], [], 0}

    fun = fn
      {:status, s}, {_, h, b, n} -> {:cont, {s, h, b, n}}
      {:headers, hs}, {s, h, b, n} -> {:cont, {s, h ++ hs, b, n}}
      {:data, d}, {s, h, _b, n} when n + byte_size(d) > cap -> {:halt, {s, h, :too_large, n}}
      {:data, d}, {s, h, b, n} -> {:cont, {s, h, [b, d], n + byte_size(d)}}
      _, acc -> {:cont, acc}
    end

    case Finch.stream_while(req, @finch, acc, fun, opts) do
      {:ok, {_, _, :too_large, _}} -> {:error, :too_large}
      {:ok, {s, h, b, _}} -> {:ok, {s, h, IO.iodata_to_binary(b)}}
      {:error, e, _} -> {:error, e}
    end
  end

  defp header(headers, name) do
    Enum.find_value(headers, fn {k, v} -> if String.downcase(k) == name, do: v end)
  end

  defp same_origin(nil, _from, _base), do: :error

  defp same_origin(loc, from, base) do
    target = URI.merge(URI.parse(base <> from), loc)
    b = URI.parse(base)

    if target.scheme == b.scheme and target.host == b.host and target.port == b.port,
      do: {:ok, relative_to_base(target, b)},
      else: :error
  end

  defp relative_to_base(%URI{} = t, %URI{path: bp}) do
    p = t.path || "/"

    p =
      if is_binary(bp) and bp != "/" and String.starts_with?(p, bp),
        do: String.replace_prefix(p, bp, ""),
        else: p

    if t.query, do: p <> "?" <> t.query, else: p
  end

  defp remaining(st), do: st.deadline - System.monotonic_time(:millisecond)

  # --- editor types (08 §2.4) ------------------------------------------------------------------------------

  @max_type_files 300
  @max_type_bytes 8 * 1024 * 1024
  @reference ~r{(///\s*<reference\s+path\s*=\s*)(["'])([^"'\n]+)\2}
  @versioned ~r{^/(?:v\d+/)?((?:@[^/@]+/)?[^/@]+)@[^/]+/(.+)$}

  @doc """
  The `.d.ts` files of a lock's packages for the editor's Monaco (08 §2.4, Added Milestone F): from each package's
  `types` URL (esm.sh `X-TypeScript-Types`), the declaration files it references, recursively (same origin only),
  laid out as `node_modules/<pkg>/<path>` with a `package.json` naming the entry, and absolute imports between
  files rewritten to bare `<pkg>/<path>` specifiers so TypeScript resolves them there. Cached like the modules
  (`script-deps/`), so a locked package needs the network once. Limits: 300 files, 8 MB, `:budget_ms` (default
  30 s) for the whole call. Returns `%{files: %{path => text}, packages: [%{name, version, typed}], truncated}`.
  """
  @spec types(map(), keyword()) :: map()
  def types(lock, opts \\ []) do
    st = %{
      base: opts[:base] || base_url(),
      deadline: System.monotonic_time(:millisecond) + Keyword.get(opts, :budget_ms, @budget_ms),
      bytes: :counters.new(1, []),
      fetched: :counters.new(1, []),
      cached: :counters.new(1, []),
      files: :counters.new(1, []),
      memo: :ets.new(:ket_deps_types, [:public, :set])
    }

    try do
      entries =
        for {pkg, %{} = e} <- lock, into: %{} do
          entry = is_binary(e["types"]) && type_path(e["types"], st.base)
          {pkg, %{version: e["version"], entry: entry || nil}}
        end

      roots = for {_pkg, %{entry: "/" <> _ = p}} <- entries, do: p
      {texts, truncated} = type_graph(roots, MapSet.new(roots), %{}, st)

      packages =
        for {pkg, e} <- Enum.sort(entries),
            do: %{name: pkg, version: e.version, typed: Map.has_key?(texts, e.entry)}

      %{files: type_files(texts, entries, st.base), packages: packages, truncated: truncated}
    after
      :ets.delete(st.memo)
    end
  end

  defp type_files(texts, entries, base) do
    files =
      for {path, src} <- texts, local = type_local(path), local != nil, into: %{} do
        {local, rewrite_types(src, path, base)}
      end

    manifests =
      for {pkg, %{entry: "/" <> _ = p}} <- entries,
          Map.has_key?(texts, p),
          "node_modules/" <> _ = local <- [type_local(p)],
          into: %{} do
        rel = String.replace_prefix(local, "node_modules/#{pkg}/", "")
        {"node_modules/#{pkg}/package.json", Jason.encode!(%{name: pkg, types: rel})}
      end

    Map.merge(files, manifests)
  end

  defp type_path(url, base) do
    case same_origin(url, "/", base) do
      {:ok, p} -> p
      :error -> nil
    end
  end

  defp type_graph([], _seen, acc, _st), do: {acc, false}

  defp type_graph(paths, seen, acc, st) do
    if map_size(acc) + length(paths) > @max_type_files or remaining(st) <= 0 do
      {acc, true}
    else
      loaded =
        for p <- paths, {:ok, src} <- [cached(p, nil, st) || fetch(p, nil, st)], do: {p, src}

      acc = Enum.into(loaded, acc)

      if :counters.get(st.bytes, 1) > @max_type_bytes,
        do: {acc, true},
        else: type_next(loaded, seen, acc, st)
    end
  end

  defp type_next(loaded, seen, acc, st) do
    next =
      for {p, src} <- loaded,
          dep <- type_refs(src, p, st.base),
          not MapSet.member?(seen, dep),
          uniq: true,
          do: dep

    type_graph(next, Enum.into(next, seen), acc, st)
  end

  defp type_refs(src, from, base) do
    refs = for [_, _, _, spec] <- Regex.scan(@reference, src), do: spec
    specs = for [_, _, _, spec] <- Regex.scan(@import, src), do: spec

    for spec <- refs ++ specs,
        p = to_path(spec, from, base),
        p != nil,
        p = typed(p),
        type_local(p) != nil,
        uniq: true,
        do: p
  end

  # `./x.js` in a declaration file means `./x.d.ts`; a path without an extension too
  defp typed(p) do
    cond do
      String.ends_with?(p, ".d.ts") or String.ends_with?(p, ".d.mts") -> p
      String.ends_with?(p, ".js") -> String.replace_suffix(p, ".js", ".d.ts")
      String.ends_with?(p, ".mjs") -> String.replace_suffix(p, ".mjs", ".d.mts")
      true -> p <> ".d.ts"
    end
  end

  # `/<pkg>@<version>/<rest>` (optionally under `/v<n>/`) → `node_modules/<pkg>/<rest>`
  defp type_local(path) do
    case Regex.run(@versioned, path |> String.split("?") |> hd()) do
      [_, pkg, rest] -> "node_modules/#{pkg}/#{rest}"
      _ -> nil
    end
  end

  defp rewrite_types(src, from, base) do
    swap = fn whole, kw, q, spec ->
      with true <- not String.starts_with?(spec, "."),
           p when p != nil <- to_path(spec, from, base),
           "node_modules/" <> bare <- type_local(typed(p)) do
        kw <> q <> String.replace(bare, ~r/\.d\.m?ts$/, "") <> q
      else
        _ -> whole
      end
    end

    Regex.replace(@import, src, swap)
  end

  # --- module graph ------------------------------------------------------------------------------------------

  @doc false
  # the esm paths a module imports: absolute paths, same-origin URLs and relative paths (resolved against `from`)
  def imports(src, from, base) do
    for [_, _, _, spec] <- Regex.scan(@import, src),
        p = to_path(spec, from, base),
        p != nil,
        uniq: true,
        do: p
  end

  @doc false
  def rewrite(src, from, base) do
    body =
      Regex.replace(@import, src, fn whole, kw, q, spec ->
        case to_path(spec, from, base) do
          nil -> whole
          p -> kw <> q <> "./" <> Path.basename(local(p)) <> q
        end
      end)

    "// esm.sh #{from}\n" <> body
  end

  defp to_path("//" <> _, _from, _base), do: nil
  defp to_path("/" <> _ = p, _from, _base), do: p

  defp to_path("." <> _ = rel, from, _base) do
    uri = URI.merge(URI.parse("http://x" <> from), rel)
    uri.path <> if(uri.query, do: "?" <> uri.query, else: "")
  end

  defp to_path(spec, _from, base) do
    if String.starts_with?(spec, base <> "/"),
      do: String.replace_prefix(spec, base, ""),
      else: nil
  end

  @doc "The bundle-local file of an esm path: `deps/<16 hex of sha256(path)>.mjs`."
  def local(path), do: "deps/" <> binary_part(sha256(path), 0, 16) <> ".mjs"

  # --- npm ranges ----------------------------------------------------------------------------------------------

  @doc """
  Whether `version` satisfies the npm `range` (`^`, `~`, x-ranges, comparators, hyphen ranges, `||`). `latest`,
  `*` and the empty range take any version; a range this cannot read is `false` (the build then re-resolves it).
  """
  @spec satisfies?(term(), String.t()) :: boolean()
  def satisfies?(v, range) when range in ["latest", "*", "", "x"], do: is_binary(v)

  def satisfies?(v, range) when is_binary(v) do
    with {:ok, ver} <- Version.parse(v),
         {:ok, req} <- requirement(range) do
      Version.match?(ver, req, allow_pre: ver.pre != [] and String.contains?(range, "-"))
    else
      _ -> false
    end
  end

  def satisfies?(_, _), do: false

  defp requirement(range) do
    alts =
      range
      |> String.split("||")
      |> Enum.map(fn alt ->
        alt
        |> String.trim()
        |> String.replace(~r/\s+-\s+/, " - ")
        |> hyphen()
        |> String.replace(~r/(>=|<=|>|<|=|\^|~)\s+/, "\\1")
        |> String.split(~r/\s+/, trim: true)
        |> Enum.map(&comparator/1)
      end)

    if Enum.any?(alts, &(&1 == [] or Enum.member?(&1, :error))) do
      :error
    else
      alts |> Enum.map_join(" or ", &Enum.join(&1, " and ")) |> Version.parse_requirement()
    end
  end

  defp hyphen(alt) do
    case String.split(alt, " - ") do
      [a, b] -> ">=#{a} <=#{b}"
      _ -> alt
    end
  end

  defp comparator("^" <> v), do: with_parts(v, &caret/1)
  defp comparator("~" <> v), do: with_parts(v, &tilde/1)
  defp comparator(">=" <> v), do: with_parts(v, fn p -> ">= #{full(p)}" end)
  defp comparator("<=" <> v), do: with_parts(v, &lte/1)
  defp comparator(">" <> v), do: with_parts(v, &gt/1)
  defp comparator("<" <> v), do: with_parts(v, fn p -> "< #{full(p)}" end)
  defp comparator("=" <> v), do: comparator(v)
  defp comparator("v" <> v), do: comparator(v)
  defp comparator(v), do: with_parts(v, &xrange/1)

  # {major, minor | nil, patch | nil, pre}
  defp with_parts(v, fun) do
    case Regex.run(~r/^(\d+|[xX*])(?:\.(\d+|[xX*]))?(?:\.(\d+|[xX*]))?(-[0-9A-Za-z.-]+)?$/, v) do
      nil ->
        :error

      [_ | groups] ->
        fun.(groups |> Enum.concat(List.duplicate("", 4 - length(groups))) |> parts())
    end
  end

  defp parts([a, b, c, pre]) do
    num = fn s -> if s in ["", "x", "X", "*"], do: nil, else: String.to_integer(s) end
    {num.(a), num.(b), num.(c), String.trim_leading(pre, "-")}
  end

  defp full({ma, mi, pa, pre}),
    do: "#{ma || 0}.#{mi || 0}.#{pa || 0}" <> if(pre != "", do: "-" <> pre, else: "")

  defp caret({nil, _, _, _}), do: ">= 0.0.0"
  defp caret({0, nil, _, _} = p), do: ">= #{full(p)} and < 1.0.0"
  defp caret({0, 0, nil, _} = p), do: ">= #{full(p)} and < 0.1.0"
  defp caret({0, 0, pa, _} = p), do: ">= #{full(p)} and < 0.0.#{pa + 1}"
  defp caret({0, mi, _, _} = p), do: ">= #{full(p)} and < 0.#{mi + 1}.0"
  defp caret({ma, _, _, _} = p), do: ">= #{full(p)} and < #{ma + 1}.0.0"

  defp tilde({nil, _, _, _}), do: ">= 0.0.0"
  defp tilde({ma, nil, _, _} = p), do: ">= #{full(p)} and < #{ma + 1}.0.0"
  defp tilde({ma, mi, _, _} = p), do: ">= #{full(p)} and < #{ma}.#{mi + 1}.0"

  defp xrange({nil, _, _, _}), do: ">= 0.0.0"
  defp xrange({ma, nil, _, _}), do: ">= #{ma}.0.0 and < #{ma + 1}.0.0"
  defp xrange({ma, mi, nil, _}), do: ">= #{ma}.#{mi}.0 and < #{ma}.#{mi + 1}.0"
  defp xrange(p), do: "== #{full(p)}"

  defp lte({ma, nil, _, _}), do: "< #{(ma || 0) + 1}.0.0"
  defp lte({ma, mi, nil, _}), do: "< #{ma}.#{mi + 1}.0"
  defp lte(p), do: "<= #{full(p)}"

  defp gt({ma, nil, _, _}), do: ">= #{(ma || 0) + 1}.0.0"
  defp gt({ma, mi, nil, _}), do: ">= #{ma}.#{mi + 1}.0"
  defp gt(p), do: "> #{full(p)}"

  defp sha256(bin), do: :crypto.hash(:sha256, bin) |> Base.encode16(case: :lower)

  defp diag(msg, pkg),
    do: %{"source" => "deps", "severity" => "error", "message" => msg, "package" => pkg}
end
