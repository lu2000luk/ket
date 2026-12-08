defmodule Ket.UiKit.Vendor do
  @moduledoc """
  The vendored library allow-list of UI Kit compiles (19 §5): no CDN and no npm at compile time or at runtime.

  - **Bundled**: the image holds the allow-list (`@pins`) as npm package trees under `KET_UI_VENDOR_DIR` (default
    `/opt/ket/ui-vendor`, built by `deploy/docker/ui-vendor`): `node_modules/<package>/…` plus `ket-esm/*.js` ESM
    entry wrappers of the CommonJS packages (React), and `lock.json`:
    `{"version": 1, "packages": {name: {version, license}}, "entries": {specifier: {file?, default}}, "files":
    {relative path: sha256 hex}}`. `lock/0` checks every file's sha256 once per lock content and node (a mismatch
    fails every compile); `entries` are the runtime specifiers the shared chunks are built from (19 §7.4).
  - **@ket/ui-kit**: Ket's own kit runtime contract (`priv/ui_kit/ket-ui-kit`), versioned with the server and
    written into each compile's `node_modules/@ket/ui-kit`.
  - **Admin-vendored** (`Ket.UiKit.VendorPackage`, Op `ui_kit.vendor_add`): `add/3` downloads the npm tarball once
    from `KET_UI_NPM_REGISTRY`, checks the registry `integrity`, refuses install scripts and native code, stores the
    tarball in `Ket.Storage` (`ui-vendor/<sha256>.tgz`) for every project, pinned for good (a new version is a new
    entry; compiles use the newest one of a name). `node_paths/0` extracts them once per node into the temp dir.

  `state/0` gives a compile its `NODE_PATH` list, the lock's entries and `lock_sha` (the lock, the kit files and the
  admin-vendored packages): compile caches are keyed by it, so a new lock or package recompiles.
  """
  import Ecto.Query, only: [from: 2]

  alias Ket.{Error, Repo}
  alias Ket.UiKit.VendorPackage

  @kit_dir Path.expand("../../../priv/ui_kit/ket-ui-kit", __DIR__)
  @kit_names ["package.json", "runtime.js", "kit.js", "index.d.ts", "email.js", "email.d.ts"]
  for f <- @kit_names, do: @external_resource(Path.join(@kit_dir, f))
  @kit_files Map.new(@kit_names, &{&1, File.read!(Path.join(@kit_dir, &1))})
  @kit_sha :crypto.hash(:sha256, :erlang.term_to_binary(Enum.sort(@kit_files)))

  # 19 §5: the bundled allow-list {package, version, licence}; `@ket/ui-kit` ships with the server
  @pins [
    {"preact", "11.2.0", "MIT"},
    {"react", "19.3.1", "MIT"},
    {"react-dom", "19.3.1", "MIT"},
    {"motion", "14.14.0", "MIT"},
    {"lucide-react", "1.77.0", "ISC"},
    {"clsx", "2.1.1", "MIT"},
    {"react-email", "6.11.14", "MIT"},
    {"@react-email/render", "2.3.1", "MIT"}
  ]
  @name ~r/\A(?:@[a-z0-9][a-z0-9._~-]{0,100}\/)?[a-z0-9][a-z0-9._~-]{0,100}\z/
  @semver ~r/\A\d{1,6}\.\d{1,6}\.\d{1,6}(?:-[0-9A-Za-z.-]{1,64})?\z/
  @max_tarball 20 * 1024 * 1024
  @max_unpacked 64 * 1024 * 1024
  @max_files 5_000
  @install_scripts ~w(preinstall install postinstall)

  @doc "The bundled allow-list `[{package, version, licence}]` (19 §5)."
  def pins, do: @pins

  @doc "The bundled package names plus `@ket/ui-kit`."
  def bundled_names, do: ["@ket/ui-kit" | Enum.map(@pins, &elem(&1, 0))]

  @doc "The files of `@ket/ui-kit` (`%{name => text}`)."
  def kit_files, do: @kit_files

  @doc "The vendor directory (`KET_UI_VENDOR_DIR`)."
  def dir, do: boot(:ui_vendor_dir, "/opt/ket/ui-vendor")

  defp boot(key, default), do: Keyword.get(Application.get_env(:ket, :boot, []), key) || default

  # --- the bundled lock ----------------------------------------------------------------------------------------

  @doc """
  The verified lock of `dir/0`: `{:ok, %{lock: map, sha: binary}}`, or `{:error, %Ket.Error{}}` when it is missing,
  invalid or a file does not match its sha256. Verified once per lock content, directory and node.
  """
  @spec lock() :: {:ok, %{lock: map(), sha: binary()}} | {:error, Error.t()}
  def lock do
    dir = dir()

    with {:ok, bin} <- read_lock(dir),
         sha = :crypto.hash(:sha256, bin),
         {:ok, lock} <- decode_lock(bin) do
      with :ok <- verify_once(dir, lock, sha), do: {:ok, %{lock: lock, sha: sha}}
    end
  end

  defp verify_once(dir, lock, sha) do
    memo = {__MODULE__, :verified, dir, sha}

    with nil <- :persistent_term.get(memo, nil),
         :ok <- verify(dir, lock) do
      :persistent_term.put(memo, true)
    else
      true -> :ok
      e -> e
    end
  end

  # the lock file path is the configured vendor dir plus a fixed name
  # sobelow_skip ["Traversal.FileModule"]
  defp read_lock(dir) do
    case File.read(Path.join(dir, "lock.json")) do
      {:ok, bin} ->
        {:ok, bin}

      {:error, _} ->
        {:error,
         Error.new(
           :unavailable,
           "the UI vendor directory #{dir} has no lock.json (KET_UI_VENDOR_DIR)"
         )}
    end
  end

  defp decode_lock(bin) do
    case Jason.decode(bin) do
      {:ok, %{"files" => %{}, "entries" => %{}} = lock} -> {:ok, lock}
      _ -> {:error, Error.new(:unavailable, "the UI vendor lock.json is not a valid lock")}
    end
  end

  # paths come from the lock and must stay inside the vendor dir
  # sobelow_skip ["Traversal.FileModule"]
  defp verify(dir, lock) do
    Enum.find_value(lock["files"], :ok, fn {rel, hex} ->
      with true <- safe_rel?(rel),
           {:ok, bin} <- File.read(Path.join(dir, rel)),
           ^hex <- Base.encode16(:crypto.hash(:sha256, bin), case: :lower) do
        nil
      else
        _ ->
          {:error,
           Error.new(:unavailable, "the UI vendor file #{rel} does not match its lock entry")}
      end
    end)
  end

  defp safe_rel?(rel),
    do:
      is_binary(rel) and rel != "" and Path.type(rel) == :relative and
        ".." not in Path.split(rel)

  # --- compile state ---------------------------------------------------------------------------------------------

  @doc """
  What a compile needs: `{:ok, %{dir, node_paths, entries, lock_sha, extras}}`. `node_paths` are the bundled
  `node_modules` and one per admin-vendored package (newest version of each name); `entries` map runtime specifiers
  to `{absolute wrapper file | nil, default export?}`; `lock_sha` (hex) covers the lock, `@ket/ui-kit` and the extras.
  """
  @spec state() :: {:ok, map()} | {:error, Error.t()}
  def state do
    with {:ok, %{lock: lock, sha: sha}} <- lock(),
         extras = active_extras(),
         {:ok, extra_paths} <- extract_all(extras) do
      dir = dir()

      # an entry with a file is an ESM wrapper of a CommonJS package; without one the specifier resolves as is
      entries =
        for {spec, %{} = e} <- lock["entries"],
            e["file"] == nil or safe_rel?(e["file"]),
            into: %{} do
          {spec, {e["file"] && Path.join(dir, e["file"]), e["default"] == true}}
        end

      extra_ids = Enum.map(extras, &"#{&1.name}@#{&1.version}:#{&1.sha256}")

      lock_sha =
        :crypto.hash(:sha256, :erlang.term_to_binary({sha, @kit_sha, extra_ids}))
        |> Base.encode16(case: :lower)

      {:ok,
       %{
         dir: dir,
         node_paths: [Path.join(dir, "node_modules") | extra_paths],
         entries: entries,
         lock_sha: lock_sha,
         extras: Enum.map(extras, & &1.name)
       }}
    end
  end

  # --- admin-vendored packages -------------------------------------------------------------------------------------

  @doc "Every admin-vendored package, by name, newest first per name."
  def extras,
    do:
      Repo.all(
        from(p in VendorPackage, order_by: [asc: p.name, desc: p.inserted_at, desc: p.version])
      )

  @doc "The admin-vendored package compiles use: the newest version of each name."
  def active_extras, do: Enum.uniq_by(extras(), & &1.name)

  @doc "The names of the admin-vendored packages (the allow-list beside `bundled_names/0`)."
  def extra_names, do: MapSet.new(active_extras(), & &1.name)

  @doc """
  Downloads and vendors npm `name@version` (Op `ui_kit.vendor_add`, run outside a transaction): the registry
  metadata, its tarball (≤ 20 MB, `integrity` checked), no install scripts, no native code, stored in `Ket.Storage`.
  `{:ok, attrs}` for `insert/2`, with `missing`: dependencies that are neither bundled nor vendored.
  """
  @spec fetch(String.t(), String.t()) :: {:ok, map()} | {:error, Error.t()}
  def fetch(name, version) do
    with :ok <- check_name(name, version),
         {:ok, meta} <- get_json(registry() <> "/" <> encode_name(name) <> "/" <> version),
         :ok <- check_meta(meta, name, version),
         {:ok, tgz} <- get_tarball(meta["dist"]["tarball"]),
         :ok <- check_integrity(tgz, meta["dist"]["integrity"]),
         {:ok, files} <- unpack(tgz),
         :ok <- check_files(files) do
      sha = Base.encode16(:crypto.hash(:sha256, tgz), case: :lower)

      case Ket.Storage.put(tarball_key(sha), tgz) do
        {:ok, _} ->
          deps = Map.merge(map(meta["peerDependencies"]), map(meta["dependencies"]))

          {:ok,
           %{
             name: name,
             version: version,
             license: license(meta["license"]),
             integrity: meta["dist"]["integrity"],
             sha256: sha,
             bytes: byte_size(tgz),
             files: length(files),
             dependencies: deps,
             missing: missing(deps)
           }}

        {:error, e} ->
          {:error, Error.new(:unavailable, "storing the tarball failed: #{inspect(e)}")}
      end
    end
  end

  @doc "Inserts the package `fetch/2` returned, added by `by`."
  @spec insert(map(), String.t() | nil) :: {:ok, VendorPackage.t()} | {:error, Error.t()}
  def insert(attrs, by) do
    if Repo.get_by(VendorPackage, name: attrs.name, version: attrs.version) do
      {:error, Error.new(:conflict, "#{attrs.name}@#{attrs.version} is already vendored")}
    else
      row =
        struct(
          VendorPackage,
          attrs
          |> Map.take(~w(name version license integrity sha256 bytes files dependencies)a)
          |> Map.merge(%{added_by: by, inserted_at: DateTime.utc_now()})
        )

      {:ok, Repo.insert!(row)}
    end
  end

  defp check_name(name, version) do
    cond do
      not (is_binary(name) and Regex.match?(@name, name)) ->
        {:error,
         Error.new(:invalid_input, "package must be an npm package name", %{field: "package"})}

      not (is_binary(version) and Regex.match?(@semver, version)) ->
        {:error,
         Error.new(:invalid_input, "version must be an exact version (1.2.3)", %{field: "version"})}

      name in bundled_names() ->
        {:error, Error.new(:conflict, "#{name} is bundled with Ket's allow-list")}

      Repo.get_by(VendorPackage, name: name, version: version) ->
        {:error, Error.new(:conflict, "#{name}@#{version} is already vendored")}

      true ->
        :ok
    end
  end

  defp check_meta(%{"name" => name, "version" => version} = meta, name, version) do
    scripts = Map.keys(map(meta["scripts"])) |> Enum.filter(&(&1 in @install_scripts))

    cond do
      scripts != [] ->
        refuse("#{name}@#{version} has install scripts (#{Enum.join(scripts, ", ")})")

      meta["gypfile"] == true ->
        refuse("#{name}@#{version} builds native code (gypfile)")

      not (is_binary(get_in(meta, ["dist", "tarball"])) and
               is_binary(get_in(meta, ["dist", "integrity"]))) ->
        refuse("the registry metadata has no dist.tarball and dist.integrity")

      true ->
        :ok
    end
  end

  defp check_meta(_meta, name, version),
    do: refuse("the registry answered metadata for another package than #{name}@#{version}")

  defp check_integrity(tgz, "sha512-" <> b64), do: digest(tgz, :sha512, b64)
  defp check_integrity(tgz, "sha384-" <> b64), do: digest(tgz, :sha384, b64)
  defp check_integrity(tgz, "sha256-" <> b64), do: digest(tgz, :sha256, b64)

  defp check_integrity(_tgz, _),
    do: refuse("the registry integrity is not a sha256/384/512 SRI hash")

  defp digest(bin, alg, b64) do
    if Base.encode64(:crypto.hash(alg, bin)) == b64,
      do: :ok,
      else: refuse("the tarball does not match the registry integrity")
  end

  # [{relative path inside package/, bytes}]; admin-only, the tarball capped at 20 MB and the unpacked size checked
  # sobelow_skip ["DOS.Tar"]
  defp unpack(tgz) do
    case :erl_tar.extract({:binary, tgz}, [:compressed, :memory]) do
      {:ok, entries} ->
        files =
          for {name, bin} <- entries,
              path = to_string(name),
              do: {String.replace_prefix(path, "package/", ""), bin}

        total = Enum.sum_by(files, fn {_, b} -> byte_size(b) end)

        cond do
          length(files) > @max_files -> refuse("the package has over #{@max_files} files")
          total > @max_unpacked -> refuse("the package unpacks to over 64 MB")
          true -> {:ok, files}
        end

      {:error, _} ->
        refuse("the tarball is not a gzipped tar")
    end
  end

  defp check_files(files) do
    Enum.find_value(files, :ok, fn {path, _} ->
      cond do
        not safe_rel?(path) -> refuse("the tarball holds an unsafe path #{inspect(path)}")
        Path.extname(path) == ".node" -> refuse("the package ships native code (#{path})")
        Path.basename(path) == "binding.gyp" -> refuse("the package builds native code")
        true -> nil
      end
    end)
  end

  defp missing(deps) do
    have = MapSet.union(MapSet.new(bundled_names()), extra_names())
    deps |> Map.keys() |> Enum.reject(&MapSet.member?(have, &1)) |> Enum.sort()
  end

  defp license(l) when is_binary(l), do: l
  defp license(%{"type" => l}) when is_binary(l), do: l
  defp license(_), do: nil

  defp map(%{} = m), do: m
  defp map(_), do: %{}

  defp refuse(msg), do: {:error, Error.new(:invalid_input, msg, %{field: "package"})}

  defp tarball_key(sha), do: "ui-vendor/#{sha}.tgz"

  defp encode_name("@" <> _ = name), do: String.replace(name, "/", "%2f")
  defp encode_name(name), do: name

  @doc "The npm registry base URL (`KET_UI_NPM_REGISTRY`)."
  def registry,
    do: String.trim_trailing(boot(:ui_npm_registry, "https://registry.npmjs.org"), "/")

  defp get_json(url) do
    with {:ok, body} <- get(url, 4 * 1024 * 1024) do
      case Jason.decode(body) do
        {:ok, %{} = m} -> {:ok, m}
        _ -> {:error, Error.new(:unavailable, "the npm registry answered invalid JSON")}
      end
    end
  end

  # the tarball must come from the registry's origin
  defp get_tarball(url) do
    if origin(url) == origin(registry()),
      do: get(url, @max_tarball),
      else: refuse("the tarball URL is not on the registry's origin")
  end

  defp origin(url) do
    case URI.parse(url) do
      %URI{scheme: s, host: h, port: p} when s in ["http", "https"] and is_binary(h) -> {s, h, p}
      _ -> nil
    end
  end

  defp get(url, cap) do
    fun = fn
      {:status, s}, {_, b, n} -> {:cont, {s, b, n}}
      {:data, d}, {s, _b, n} when n + byte_size(d) > cap -> {:halt, {s, :too_large, n}}
      {:data, d}, {s, b, n} -> {:cont, {s, [b, d], n + byte_size(d)}}
      _, acc -> {:cont, acc}
    end

    req = Finch.build(:get, url, [{"user-agent", "ket-ui-vendor"}, {"accept", "*/*"}])

    case Finch.stream_while(req, Ket.UiKit.Finch, {nil, [], 0}, fun, receive_timeout: 30_000) do
      {:ok, {_, :too_large, _}} ->
        refuse("the download is over #{div(cap, 1024 * 1024)} MB")

      {:ok, {200, body, _}} ->
        {:ok, IO.iodata_to_binary(body)}

      {:ok, {404, _, _}} ->
        {:error, Error.new(:not_found, "the npm registry has no #{URI.parse(url).path}")}

      {:ok, {s, _, _}} ->
        {:error, Error.new(:unavailable, "the npm registry answered #{s}")}

      {:error, e, _} ->
        {:error, Error.new(:unavailable, "the npm registry is unreachable: #{inspect(e)}")}
    end
  end

  # --- extraction for compiles --------------------------------------------------------------------------------

  # one node_modules dir per package, extracted from its stored tarball once per node
  defp extract_all(extras) do
    Enum.reduce_while(extras, {:ok, []}, fn p, {:ok, acc} ->
      case extract(p) do
        {:ok, path} -> {:cont, {:ok, acc ++ [path]}}
        {:error, _} = e -> {:halt, e}
      end
    end)
  end

  # under the node's temp dir, named by the tarball sha256; paths passed check_files/1 at vendoring
  # sobelow_skip ["Traversal.FileModule"]
  defp extract(%VendorPackage{} = p) do
    base = Path.join([System.tmp_dir!(), "ket-ui-vendor", p.sha256])
    nm = Path.join(base, "node_modules")

    if File.exists?(Path.join(base, ".ok")) do
      {:ok, nm}
    else
      with {:ok, tgz} <- Ket.Storage.get(tarball_key(p.sha256)),
           true <- Base.encode16(:crypto.hash(:sha256, tgz), case: :lower) == p.sha256,
           {:ok, files} <- unpack(tgz),
           :ok <- check_files(files) do
        write_files(Path.join(nm, p.name), files)
        File.write!(Path.join(base, ".ok"), "")
        {:ok, nm}
      else
        _ ->
          {:error,
           Error.new(:unavailable, "the vendored package #{p.name}@#{p.version} is not readable")}
      end
    end
  end

  # sobelow_skip ["Traversal.FileModule"]
  defp write_files(dir, files) do
    for {rel, bin} <- files do
      path = Path.join(dir, rel)
      File.mkdir_p!(Path.dirname(path))
      File.write!(path, bin)
    end
  end
end
