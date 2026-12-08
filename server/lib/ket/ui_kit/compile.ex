defmodule Ket.UiKit.Compile do
  @moduledoc """
  The UI compiler on the server (19 §6, roadmap #374): one UI Kit item (validated by `Ket.UiKit.Manifest`) becomes
  content-addressed browser modules, CSS and assets with SRI, against the vendored allow-list (`Ket.UiKit.Vendor`).
  Nothing is fetched: esbuild resolves only the item, its components and the vendor directories.

  1. **Collect**: the item's files into `<tmp>/src/item/`, the `component` items it imports (transitively) into
     `<tmp>/src/components/<name>/` (`@ui/<name>` aliases), `@ket/ui-kit` into `<tmp>/node_modules`.
  2. **Entries**: TSX/JS items use their entry; an HTML snippet becomes a generated module
     (`htmlUi(html, behaviours)` of `@ket/ui-kit/runtime`): its `<script type="module" src="./x.ts">` tags are
     bundled as behaviour modules and removed from the markup (the snippet rules of §6.1 step 2 are the manifest
     check's), asset references are rewritten to the hashed files; a survey kit becomes
     `kit({type: () => import("./inputs/x.tsx")}, custom)` with one lazy chunk per input; an email
     (`templates/<key>/email.tsx`) is bundled whole with its renderer (a generated entry exporting `__ketRender`;
     React, react-email and `@react-email/render` inlined, front matter blanked) for
     `Ket.Messaging.Templates.ReactEmail` on the sandbox pool (#378).
  3. **Type-check** (TS 7 tsc, `KET_TSC_BIN`) against `@ket/ui-kit` and the vendored `.d.ts`: the project setting
     `ui.require_typecheck` (default true) makes errors fail the compile, else they are warnings.
  4. **Bundle** (esbuild, `KET_ESBUILD_BIN`): ESM, es2020, minified, automatic JSX from `preact` or `react`, the
     runtime family (§7.4) external and linked to the **shared runtime chunks**, assets through the file loader.
  5. **Tailwind** (`Ket.UiKit.Tailwind`): `styles.css` or a generated import, with the look theme block, rewritten
     for shadow roots under `sandbox: shadow`.
  6. **Hash and store**: every file is renamed `<sha256>.<ext>` (chunks after the files they import, so the names
     are stable), SRI `sha384`, stored in `Ket.Storage` at `ui/<project>/<file>` (with the runtime chunks it needs).
     With `inline: true` the build also carries every file's content (`inline`, for the dashboard's preview frame).
  7. **Checks**: the kind contracts (a `consent_banner` without a reachable deny action is the error
     `consent_reject_missing`; surveys, feedback widgets and crash dialogs without `submit`, in-app UIs without
     `dismiss` warn) and the budget (gzipped JS + CSS without the runtime against `budget_kb`: `ui_over_budget` is
     a warning here and an error at deploy, `Ket.UiKit.Source.check_tree/3`).

  Runtime chunks (one family per runtime: `preact` = preact, hooks, compat, jsx-runtime, `@ket/ui-kit/runtime`,
  motion; `react` = react, react-dom, the client, jsx-runtime, `@ket/ui-kit/runtime`, motion incl. `motion/react`)
  are built once per vendor lock and node from the lock's entries with esbuild code splitting, so two UIs on a
  page share them. Results are cached in `Ket.Storage` (`ui-compiles/<key>.json`) by the item's content, its
  components, the vendor `lock_sha`, the kind and path, the type-check mode and whether files are stored; at most
  `KET_UI_COMPILE_CONCURRENCY` (default 2) compiles run at once per node, the rest queue (up to 2 minutes).
  """
  require Logger

  alias Ket.Scripts.Build
  alias Ket.UiKit.{Manifest, Tailwind, Vendor}

  @version "2"
  @cmd_ms 10_000
  @queue_ms 120_000
  @slots Ket.UiKit.Compile.Slots
  @code_exts ~w(.tsx .ts .jsx .js .mjs)
  @asset_exts ~w(.png .jpg .jpeg .gif .webp .avif .svg .ico .woff .woff2 .ttf .otf .mp4 .webm .mp3 .wav .lottie)
  @families %{
    "preact" =>
      ~w(preact preact/hooks preact/compat preact/jsx-runtime @ket/ui-kit/runtime motion motion/mini),
    "react" =>
      ~w(react react-dom react-dom/client react/jsx-runtime @ket/ui-kit/runtime motion motion/mini motion/react)
  }
  @aliases %{
    "preact" => %{
      "react" => "preact/compat",
      "react-dom" => "preact/compat",
      "react-dom/client" => "preact/compat",
      "react/jsx-runtime" => "preact/jsx-runtime",
      "@ket/ui-kit" => "@ket/ui-kit/runtime"
    },
    "react" => %{"@ket/ui-kit" => "@ket/ui-kit/runtime"}
  }
  # 19 §6.2: what a kind's UI must call (error) or should call (warning)
  @contracts %{
    "consent_banner" =>
      {:error, ~r/\bdenyAll\b/, "consent_reject_missing",
       "the banner needs a reachable deny action: actions.denyAll() or data-ket-action=\"denyAll\""},
    "survey" =>
      {:warning, ~r/\bsubmit\b/, "survey_submit_missing", "the survey never calls submit"},
    "feedback_widget" =>
      {:warning, ~r/\bsubmit\b/, "ui_submit_missing", "the widget never calls submit"},
    "crash_dialog" =>
      {:warning, ~r/\bsubmit\b/, "ui_submit_missing", "the dialog never calls submit"},
    "in_app" =>
      {:warning, ~r/\bdismiss\b/, "in_app_dismiss_missing", "the message never calls dismiss"}
  }
  # `@ket/ui-kit/render` of each family: how the kit runtime's mountUi renders a component (19 §7.3)
  @render %{
    "preact" => """
    import { h, render } from "preact";
    import { useLayoutEffect, useRef } from "preact/hooks";
    export { h };
    export function mountComponent(C, el, props) {
      render(h(C, props), el);
      return { update(p) { render(h(C, p), el); }, unmount() { render(null, el); } };
    }
    // a DOM island the family does not manage: `mount(el, args)` returns {update, unmount} (KitInput, 19 §9.1)
    export function Host(p) {
      const el = useRef(null);
      const m = useRef(null);
      useLayoutEffect(() => {
        if (m.current) m.current.update(p.args);
        else m.current = p.mount(el.current, p.args);
      });
      useLayoutEffect(() => () => { if (m.current) m.current.unmount(); m.current = null; }, []);
      return h("div", { ref: el, "data-ket-kit-input": "" });
    }
    """,
    "react" => """
    import { createElement as h, useLayoutEffect, useRef } from "react";
    import { createRoot } from "react-dom/client";
    export { h };
    export function mountComponent(C, el, props) {
      const root = createRoot(el);
      root.render(h(C, props));
      return { update(p) { root.render(h(C, p)); }, unmount() { queueMicrotask(() => root.unmount()); } };
    }
    // a DOM island the family does not manage: `mount(el, args)` returns {update, unmount} (KitInput, 19 §9.1)
    export function Host(p) {
      const el = useRef(null);
      const m = useRef(null);
      useLayoutEffect(() => {
        if (m.current) m.current.update(p.args);
        else m.current = p.mount(el.current, p.args);
      });
      useLayoutEffect(() => () => { if (m.current) m.current.unmount(); m.current = null; }, []);
      return h("div", { ref: el, "data-ket-kit-input": "" });
    }
    """
  }
  # kinds the SDK loader mounts: their entry also exports the kit runtime's mountUi as `__ket_mount`
  @shown ~w(survey consent_banner feedback_widget crash_dialog in_app)
  # the entry of an email (19 §10): the template plus its renderer, run by Ket.Messaging.Templates.ReactEmail on the
  # sandbox pool. Renders run one at a time per isolate: the @ket/ui-kit/email helpers read the render's nonce.
  @email_module """
  import Email from "./email.tsx";
  import { render } from "@react-email/render";
  import { createElement } from "react";
  import { __ketBegin, __ketProps } from "@ket/ui-kit/email";
  let chain = Promise.resolve();
  export function __ketRender(input) {
    const run = async () => {
      __ketBegin(input.nonce);
      const props = input.mode === "static" ? __ketProps(input.roots) : input.props || {};
      const el = createElement(Email, props);
      return { html: await render(el), text: await render(el, { plainText: true }) };
    };
    const p = chain.then(run, run);
    chain = p.catch(() => {});
    return p;
  }
  export default Email;
  """
  # diagnostics of the machine, not of the item: such results are not cached
  @transient ~w(ui_tool_missing ui_compile_timeout ui_internal ui_busy)

  @type input :: %{
          required(:project_id) => String.t(),
          required(:kind) => String.t(),
          required(:path) => String.t(),
          required(:files) => %{String.t() => binary()},
          required(:manifest) => map(),
          optional(:components) => %{String.t() => %{String.t() => binary()}},
          optional(:typecheck) => :required | :advisory | :off,
          optional(:store) => boolean(),
          optional(:inline) => boolean()
        }

  @doc false
  def child_specs, do: [Registry.child_spec(keys: :duplicate, name: @slots)]

  @doc "The runtime families and their specifiers (19 §7.4)."
  def families, do: @families

  @doc """
  Compiles one item (see the moduledoc). `manifest` is `Ket.UiKit.Manifest.check/4`'s output. Returns
  `{:ok, build, warnings}` (`build`: entry, css, chunks, assets, runtime, integrity, sizes, modules, lock) or
  `{:error, diagnostics}` (errors first). Diagnostics use repo paths.
  """
  @spec run(input()) :: {:ok, map(), [map()]} | {:error, [map()]}
  def run(input) do
    input = Map.merge(%{components: %{}, typecheck: :required, store: true, inline: false}, input)

    case Vendor.state() do
      {:ok, vendor} ->
        key = cache_key(input, vendor)

        case cache_get(key) do
          {:ok, res} -> res
          :miss -> key |> compile_slot(input, vendor) |> answer()
        end

      {:error, e} ->
        {:error, [diag(input.path, "error", "ui_tool_missing", e.message)]}
    end
  end

  defp answer({:ok, build, diags}), do: {:ok, build, diags}
  defp answer({:error, diags}), do: {:error, sort(diags)}

  defp compile_slot(key, input, vendor) do
    deadline = System.monotonic_time(:millisecond) + @queue_ms

    case acquire(deadline) do
      :ok ->
        try do
          res = compile(input, vendor)
          cache_put(key, res)
          res
        after
          Registry.unregister(@slots, :compile)
        end

      :busy ->
        {:error,
         [diag(input.path, "error", "ui_busy", "too many UI compiles running, retry later")]}
    end
  end

  # register first, then count (the pattern of Ket.Scripts.Render): the limit is never exceeded
  defp acquire(deadline) do
    {:ok, _} = Registry.register(@slots, :compile, nil)

    cond do
      Registry.count_match(@slots, :compile, :_) <= concurrency() ->
        :ok

      System.monotonic_time(:millisecond) >= deadline ->
        Registry.unregister(@slots, :compile)
        :busy

      true ->
        Registry.unregister(@slots, :compile)
        Process.sleep(20 + :rand.uniform(80))
        acquire(deadline)
    end
  end

  @doc "Compiles at once per node (`KET_UI_COMPILE_CONCURRENCY`, default 2)."
  def concurrency,
    do: Keyword.get(Application.get_env(:ket, :boot, []), :ui_compile_concurrency) || 2

  # --- cache -------------------------------------------------------------------------------------------------

  defp cache_key(input, vendor) do
    comps = input.components |> Enum.sort() |> Enum.map(fn {n, fs} -> {n, Enum.sort(fs)} end)

    :crypto.hash(
      :sha256,
      :erlang.term_to_binary(
        {@version, vendor.lock_sha, input.project_id, input.kind, input.path,
         Enum.sort(input.files), comps, input.typecheck, input.store, input.inline}
      )
    )
    |> Base.encode16(case: :lower)
  end

  defp cache_get(key) do
    with {:ok, bin} <- Ket.Storage.get("ui-compiles/#{key}.json"),
         {:ok, %{"ok" => ok?, "build" => build, "diagnostics" => diags}} <- Jason.decode(bin) do
      if ok?, do: {:ok, {:ok, build, diags}}, else: {:ok, {:error, diags}}
    else
      _ -> :miss
    end
  end

  defp cache_put(key, res) do
    {ok?, build, diags} =
      case res do
        {:ok, b, d} -> {true, b, d}
        {:error, d} -> {false, nil, d}
      end

    unless Enum.any?(diags, &(&1["code"] in @transient)) do
      json = Jason.encode!(%{"ok" => ok?, "build" => build, "diagnostics" => diags})
      _ = Ket.Storage.put("ui-compiles/#{key}.json", json)
    end

    :ok
  end

  # --- the pipeline --------------------------------------------------------------------------------------------

  # the dir is a random private dir under System.tmp_dir!/0
  # sobelow_skip ["Traversal.FileModule"]
  defp compile(input, vendor) do
    dir =
      Path.join(
        System.tmp_dir!(),
        "ket-ui-" <> Base.encode16(:crypto.strong_rand_bytes(8), case: :lower)
      )

    try do
      write_sources(dir, input)
      family = family(input)
      assets = source_assets(input.files)
      {entry, gen} = entry(dir, input, assets)
      entry = mount_entry(dir, entry, input)
      tc = Task.async(fn -> typecheck(dir, input, vendor, family) end)

      case build(dir, entry, input, vendor, family, assets) do
        {:ok, build, diags} ->
          finish(input, build, gen ++ diags ++ Task.await(tc, :infinity))

        {:error, diags} ->
          Task.shutdown(tc, :brutal_kill)
          {:error, gen ++ diags}
      end
    rescue
      e ->
        Logger.error(
          "UI compile of #{input.path} crashed: " <> Exception.format(:error, e, __STACKTRACE__)
        )

        {:error, [diag(input.path, "error", "ui_internal", "internal compile error")]}
    after
      File.rm_rf(dir)
    end
  end

  # advisory tsc diagnostics arrive as warnings (typecheck/4), so any error fails the compile
  defp finish(input, build, diags) do
    diags = diags ++ contract(input, build) ++ budget(input, build)

    if Enum.any?(diags, &(&1["severity"] == "error")) do
      {:error, diags}
    else
      if input.store, do: store(input.project_id, build["blobs"])
      out = Map.delete(build, "blobs")

      {:ok, if(input.inline, do: Map.put(out, "inline", inline(build["blobs"])), else: out),
       diags}
    end
  end

  defp sort(diags) do
    {e, w} = Enum.split_with(diags, &(&1["severity"] == "error"))
    e ++ w
  end

  # sources are item-relative paths the manifest check accepted (no ..), component names are slugs
  # sobelow_skip ["Traversal.FileModule"]
  defp write_sources(dir, input) do
    write_tree(Path.join([dir, "src", "item"]), prepare_files(input))

    for {name, files} <- input.components,
        do: write_tree(Path.join([dir, "src", "components", name]), files)

    write_tree(Path.join([dir, "node_modules", "@ket", "ui-kit"]), Vendor.kit_files())

    File.write!(Path.join(dir, "ket-env.d.ts"), [
      for(
        e <- @asset_exts,
        do: ~s(declare module "*#{e}" { const url: string; export default url; }\n)
      ),
      ~s(declare module "*.css";\n)
    ])
  end

  # an email's front matter lines are blanked, so esbuild and tsc read TSX with the same line numbers
  defp prepare_files(%{kind: "email", files: files}) do
    Map.update(files, "email.tsx", "", fn src ->
      case String.split(src, ~r/\r?\n---\r?\n/, parts: 2) do
        ["---" <> fm, body] -> String.duplicate("\n", count_lines(fm) + 2) <> body
        _ -> src
      end
    end)
  end

  defp prepare_files(input), do: input.files

  defp count_lines(s), do: s |> :binary.matches("\n") |> length()

  # sobelow_skip ["Traversal.FileModule"]
  defp write_tree(root, files) do
    for {rel, bin} <- files do
      path = Path.join(root, rel)
      File.mkdir_p!(Path.dirname(path))
      File.write!(path, bin)
    end
  end

  defp family(%{kind: "email"}), do: nil
  defp family(%{manifest: %{"manifest" => %{"runtime" => "react"}}}), do: "react"
  defp family(_), do: "preact"

  # assets/<path> => {hashed file name, bytes}
  defp source_assets(files) do
    for {"assets/" <> _ = p, bin} <- files, into: %{} do
      {p, {sha_name(bin, Path.extname(p)), bin}}
    end
  end

  # --- entries ---------------------------------------------------------------------------------------------------

  # {entry path relative to dir, diagnostics}
  # generated modules sit next to the files they import
  # sobelow_skip ["Traversal.FileModule"]
  defp entry(dir, %{kind: "email"}, _assets) do
    File.write!(Path.join([dir, "src", "item", "__ket_email.js"]), @email_module)
    {"src/item/__ket_email.js", []}
  end

  # sobelow_skip ["Traversal.FileModule"]
  defp entry(dir, %{kind: "survey_kit", files: files}, _assets) do
    kit = decode(files["kit.json"])
    src = kit_module(kit)
    File.write!(Path.join([dir, "src", "item", "__ket_kit.js"]), src)
    {"src/item/__ket_kit.js", []}
  end

  # the manifest's entry passed Manifest.check (no `..`, inside the item)
  # sobelow_skip ["Traversal.FileModule"]
  defp entry(dir, %{manifest: %{"entry" => e}, files: files}, assets) when is_binary(e) do
    if Path.extname(e) == ".html" do
      rel =
        case Path.dirname(e) do
          "." -> "__ket_html.js"
          d -> d <> "/__ket_html.js"
        end

      File.write!(Path.join([dir, "src", "item", rel]), html_module(files[e], assets))
      {"src/item/" <> rel, []}
    else
      {"src/item/" <> e, []}
    end
  end

  defp entry(_dir, input, _assets),
    do: {nil, [diag(input.path, "error", "ui_entry_missing", "the item has no entry to compile")]}

  # the entry of a shown kind re-exports the item and the kit runtime's mount (19 §7.3)
  # a fixed name next to the item's files in the private compile dir
  # sobelow_skip ["Traversal.FileModule"]
  defp mount_entry(dir, "src/item/" <> rel, %{kind: kind}) when kind in @shown do
    src = js("./" <> rel)

    File.write!(
      Path.join([dir, "src", "item", "__ket_entry.js"]),
      "export * from #{src};
export { default } from #{src};
" <>
        ~s|export { mountUi as __ket_mount } from "@ket/ui-kit/runtime";
|
    )

    "src/item/__ket_entry.js"
  end

  defp mount_entry(_dir, entry, _input), do: entry

  @doc false
  # the generated module of a survey kit: one lazy chunk per input
  def kit_module(kit) do
    inputs =
      for {type, file} <- Enum.sort(map(kit["inputs"])), is_binary(file) do
        "#{js(type)}: () => import(#{js("./" <> file)})"
      end

    custom =
      for {name, %{"component" => file} = c} <- Enum.sort(map(kit["custom"])), is_binary(file) do
        props =
          for k <- ~w(label settings_schema value_schema), c[k] != nil, do: "#{k}: #{js(c[k])}"

        fields = ["load: () => import(#{js("./" <> file)})" | props]

        "#{js(name)}: {#{Enum.join(fields, ", ")}}"
      end

    ~s|import { kit } from "@ket/ui-kit/runtime";\nexport default kit({#{Enum.join(inputs, ", ")}}, {#{Enum.join(custom, ", ")}});\n|
  end

  @script_tag ~r/<script\b[^>]*\bsrc\s*=\s*["'](\.\/[^"']+)["'][^>]*>\s*<\/script\s*>/i

  @doc false
  # the generated module of an HTML snippet (19 §6.1 step 2, §6.5)
  def html_module(html, assets) do
    scripts = for [_, src] <- Regex.scan(@script_tag, html), uniq: true, do: src
    markup = @script_tag |> Regex.replace(html, "") |> rewrite_assets(assets)

    imports = for {src, i} <- Enum.with_index(scripts), do: "import * as b#{i} from #{js(src)};\n"
    bs = Enum.map_join(0..(length(scripts) - 1)//1, ", ", &"b#{&1}")

    Enum.join(imports) <>
      ~s|import { htmlUi } from "@ket/ui-kit/runtime";\nexport default htmlUi(#{Jason.encode!(markup, escape: :javascript_safe)}, [#{bs}]);\n|
  end

  @asset_ref ~r/(?<![\w\/.-])(?:\.\/)?(assets\/[A-Za-z0-9_.\/@-]+)/

  @doc false
  # `./assets/x.png` / `assets/x.png` references (HTML attributes, CSS url()) → `./<sha256>.png`
  def rewrite_assets(text, assets) do
    Regex.replace(@asset_ref, text, fn whole, path ->
      case assets[path] do
        {file, _} -> "./" <> file
        nil -> whole
      end
    end)
  end

  # --- esbuild -----------------------------------------------------------------------------------------------

  @common ~w(--bundle --format=esm --target=es2020 --minify --outdir=out --metafile=meta.json --entry-names=[name]
             --chunk-names=c-[hash] --asset-names=a-[name]-[hash] --legal-comments=none --charset=utf8
             --log-level=warning --color=false --log-limit=0 --loader:.css=empty)

  defp build(_dir, nil, _input, _vendor, _family, _assets), do: {:error, []}

  defp build(dir, entry, input, vendor, family, assets) do
    externals = externals(family)

    args =
      [entry | @common] ++
        [~s(--define:process.env.NODE_ENV="production")] ++
        platform(input.kind) ++
        jsx(family) ++
        Enum.map(externals, &"--external:#{&1}") ++
        for(
          n <- Enum.sort(Map.keys(input.components)),
          do: "--alias:@ui/#{n}=./src/components/#{n}"
        ) ++
        Enum.map(@asset_exts, &"--loader:#{&1}=file") ++
        if(input.kind == "survey_kit", do: ["--splitting"], else: [])

    with {:ok, d1} <- esbuild(dir, args, vendor, input),
         {:ok, meta} <- read_json(Path.join(dir, "meta.json"), input),
         :ok <- inside(meta, dir, vendor, input),
         {:ok, rt} <- runtime(vendor, family),
         {:ok, css, d2} <- css(dir, input, assets),
         {:ok, build, d3} <- link(dir, meta, entry, rt, css, assets, input) do
      {:ok, build, d1 ++ d2 ++ d3}
    end
  end

  defp platform("email"),
    do:
      ~w(--platform=neutral --main-fields=module,main --conditions=worker,browser --external:node:*)

  defp platform(_), do: ["--platform=browser"]

  defp jsx(nil), do: ~w(--jsx=automatic --jsx-import-source=react)
  defp jsx(family), do: ["--jsx=automatic", "--jsx-import-source=#{family}"]

  defp externals(nil), do: []

  defp externals(family),
    do:
      Enum.sort(@families[family] ++ Map.keys(@aliases[family]) ++ ["@ket/ui-kit"]) |> Enum.uniq()

  defp esbuild(dir, args, vendor, input) do
    bin = Keyword.get(Application.get_env(:ket, :boot, []), :esbuild_bin) || "esbuild"

    if System.find_executable(bin) do
      env = Tailwind.tool_env(dir, [{"NODE_PATH", Enum.join(vendor.node_paths, ":")}])

      case MuonTrap.cmd(bin, args, cd: dir, env: env, stderr_to_stdout: true, timeout: @cmd_ms) do
        {out, 0} ->
          {:ok, Enum.map(Build.parse_esbuild(out), &from_tool(&1, input, "esbuild"))}

        {_, :timeout} ->
          {:error,
           [diag(input.path, "error", "ui_compile_timeout", "esbuild timed out after 10 s")]}

        {out, _} ->
          {:error, esbuild_failed(out, input)}
      end
    else
      {:error,
       [
         diag(
           input.path,
           "error",
           "ui_tool_missing",
           "esbuild is not installed (KET_ESBUILD_BIN=#{bin})"
         )
       ]}
    end
  end

  # esbuild's own diagnostics, or its raw output when it printed none
  defp esbuild_failed(out, input) do
    ds = Enum.map(Build.parse_esbuild(out), &from_tool(&1, input, "esbuild"))

    if Enum.any?(ds, &(&1["severity"] == "error")),
      do: ds,
      else: ds ++ [diag(input.path, "error", "esbuild", String.slice(out, 0, 2_000))]
  end

  # fixed names inside the private compile dir
  # sobelow_skip ["Traversal.FileModule"]
  defp read_json(path, input) do
    with {:ok, bin} <- File.read(path), {:ok, m} <- Jason.decode(bin) do
      {:ok, m}
    else
      _ -> {:error, [diag(input.path, "error", "ui_internal", "esbuild wrote no metafile")]}
    end
  end

  # every bundled input is the item, a component, @ket/ui-kit or a vendored file
  defp inside(meta, dir, vendor, input) do
    roots = [Path.expand(dir) | Enum.map(vendor.node_paths, &Path.expand/1)]

    outside =
      for p <- Map.keys(meta["inputs"] || %{}),
          full = Path.expand(p, dir),
          not Enum.any?(roots, &String.starts_with?(full, &1 <> "/")),
          do: p

    case outside do
      [] ->
        unlisted_import(meta, dir, input)

      [p | _] ->
        {:error,
         [
           diag(
             input.path,
             "error",
             "ui_import_outside",
             "#{p} is outside the item and the vendored packages"
           )
         ]}
    end
  end

  # an edge from the item or a component into node_modules must name an allow-listed or admin-vendored package
  # (19 §5): the push-time regex misses e.g. `require()` chains, the metafile sees every edge esbuild followed
  defp unlisted_import(meta, dir, input) do
    src = Path.expand("src", dir) <> "/"

    allowed =
      MapSet.union(MapSet.new(Manifest.allowed_packages(input.kind)), Vendor.extra_names())

    bad =
      for {p, i} <- Enum.sort(meta["inputs"] || %{}),
          String.starts_with?(Path.expand(p, dir), src),
          %{"path" => t} = imp <- i["imports"] || [],
          imp["external"] != true,
          [_ | [_ | _] = rest] <- [String.split(t, "node_modules/")],
          pkg = package(List.last(rest)),
          not MapSet.member?(allowed, pkg),
          uniq: true,
          do: {p, imp["original"] || pkg}

    case bad do
      [] ->
        :ok

      _ ->
        {:error,
         for {p, spec} <- bad do
           diag(
             repo_path(String.replace_prefix(p, "src/", ""), input),
             "error",
             "ui_import_not_allowed",
             "#{spec} is not in the allow-list; ask an instance admin to vendor it"
           )
         end}
    end
  end

  defp package("@" <> _ = spec), do: spec |> String.split("/") |> Enum.take(2) |> Enum.join("/")
  defp package(spec), do: spec |> String.split("/") |> hd()

  # --- CSS -----------------------------------------------------------------------------------------------------

  defp css(_dir, %{kind: kind}, _assets) when kind in ["email", "component"], do: {:ok, nil, []}

  # a fixed name inside the private compile dir
  # sobelow_skip ["Traversal.FileModule"]
  defp css(dir, input, assets) do
    # class names in imported components count: Tailwind scans the whole compile dir
    if Tailwind.needed?(input.files) or
         Enum.any?(input.components, fn {_, fs} ->
           Tailwind.needed?(Map.delete(fs, "styles.css"))
         end) do
      case css_violations(input) do
        [] ->
          src = Map.get(input.files, "styles.css", ~s(@import "tailwindcss";\n))

          File.write!(Path.join([dir, "src", "item", "__ket_tw.css"]), [
            src,
            "\n",
            Tailwind.theme()
          ])

          tailwind(dir, input, assets)

        ds ->
          {:error, ds}
      end
    else
      {:ok, nil, []}
    end
  end

  # every stylesheet Tailwind could reach: the item's and its components'
  defp css_violations(input) do
    for {prefix, files} <- [
          {"item/", input.files}
          | Enum.map(input.components, fn {n, fs} -> {"components/#{n}/", fs} end)
        ],
        {p, body} <- Enum.sort(files),
        Path.extname(p) == ".css",
        {line, msg} <- Tailwind.css_violations(body) do
      %{diag(repo_path(prefix <> p, input), "error", "ui_css_not_allowed", msg) | "line" => line}
    end
  end

  defp tailwind(dir, input, assets) do
    case Tailwind.run(dir, "src/item/__ket_tw.css") do
      {:ok, css} ->
        css = if sandbox(input) == "shadow", do: Tailwind.shadow(css), else: css
        {:ok, rewrite_assets(css, assets), []}

      {:error, ds} ->
        {:error, Enum.map(ds, &Map.put(&1, "file", input.path <> "/styles.css"))}
    end
  end

  defp sandbox(input), do: get_in(input.manifest, ["manifest", "sandbox"]) || "shadow"

  # --- runtime chunks (19 §7.4) ------------------------------------------------------------------------------

  @doc """
  The shared runtime chunks of `family` for the vendor state: `{:ok, %{"imports" => %{specifier => file},
  "deps" => %{file => [file]}, "files" => %{file => bytes}}}`; built once per lock and node.
  """
  def runtime(_vendor, nil), do: {:ok, %{"imports" => %{}, "deps" => %{}, "files" => %{}}}

  def runtime(vendor, family) do
    memo = {__MODULE__, :runtime, vendor.lock_sha, family}

    case :persistent_term.get(memo, nil) do
      nil ->
        with {:ok, rt} <- build_runtime(vendor, family) do
          :persistent_term.put(memo, rt)
          {:ok, rt}
        end

      rt ->
        {:ok, rt}
    end
  end

  # sobelow_skip ["Traversal.FileModule"]
  defp build_runtime(vendor, family) do
    dir =
      Path.join(
        System.tmp_dir!(),
        "ket-ui-rt-" <> Base.encode16(:crypto.strong_rand_bytes(8), case: :lower)
      )

    try do
      write_tree(
        Path.join([dir, "node_modules", "@ket", "ui-kit"]),
        Map.put(Vendor.kit_files(), "render.js", @render[family])
      )

      kit = Path.join([dir, "node_modules", "@ket", "ui-kit", "runtime.js"])
      entries = Map.put(vendor.entries, "@ket/ui-kit/runtime", {kit, false})

      specs =
        for {spec, i} <-
              Enum.with_index(Enum.filter(@families[family], &Map.has_key?(entries, &1))) do
          {file, default?} = entries[spec]
          ref = js(file || spec)

          src =
            "export * from #{ref};\n" <>
              if(default?, do: "export { default } from #{ref};\n", else: "")

          write_tree(Path.join(dir, "rt"), %{"e#{i}.js" => src})
          {spec, "e#{i}"}
        end

      args =
        Enum.map(specs, fn {_, e} -> "rt/#{e}.js" end) ++
          ~w(--bundle --splitting --format=esm --platform=browser --target=es2020 --minify --outdir=out
             --metafile=meta.json --entry-names=[name] --chunk-names=c-[hash] --legal-comments=none --charset=utf8
             --log-level=warning --color=false --log-limit=0) ++
          [~s(--define:process.env.NODE_ENV="production")]

      input = %{path: "ui", kind: "runtime"}

      with {:ok, _} <- esbuild(dir, args, vendor, input),
           {:ok, meta} <- read_json(Path.join(dir, "meta.json"), input) do
        outs = outputs(dir, meta)
        {names, files, deps} = rename(outs, fn _name, bin -> bin end)

        {:ok,
         %{
           "imports" => Map.new(specs, fn {spec, e} -> {spec, names[e <> ".js"]} end),
           "deps" => deps,
           "files" => files
         }}
      else
        {:error, ds} ->
          {:error, Enum.map(ds, &Map.put(&1, "message", "runtime #{family}: " <> &1["message"]))}
      end
    after
      File.rm_rf(dir)
    end
  end

  # [{basename, bytes, local deps (basenames)}] of esbuild's outputs
  # names come from esbuild's metafile, inside the private dir
  # sobelow_skip ["Traversal.FileModule"]
  defp outputs(dir, meta) do
    for {path, o} <- meta["outputs"] || %{}, not String.ends_with?(path, ".map") do
      deps =
        for %{"path" => p} = i <- o["imports"] || [], i["external"] != true, do: Path.basename(p)

      {Path.basename(path), File.read!(Path.join(dir, path)), Enum.uniq(deps), o}
    end
  end

  # content-hash renames in dependency order: `{old => new, new => bytes, new => [new deps]}`; `fix` rewrites a
  # file's text before its local references are renamed
  defp rename(outs, fix) do
    by_name = Map.new(outs, fn {n, bin, deps, _} -> {n, {bin, deps}} end)
    rename_loop(Enum.map(outs, &elem(&1, 0)), by_name, fix, %{}, %{}, %{})
  end

  defp rename_loop([], _by_name, _fix, names, files, deps), do: {names, files, deps}

  defp rename_loop(todo, by_name, fix, names, files, deps) do
    {ready, wait} =
      Enum.split_with(todo, fn n -> Enum.all?(elem(by_name[n], 1), &Map.has_key?(names, &1)) end)

    # a cycle between chunks: rename the rest without their mutual references
    ready = if ready == [], do: wait, else: ready
    wait = if ready == wait, do: [], else: wait

    {names, files, deps} =
      ready
      |> Enum.sort()
      |> Enum.reduce({names, files, deps}, fn n, {names, files, deps} ->
        {bin, ds} = by_name[n]
        bin = if text?(n), do: replace_names(fix.(n, bin), names), else: bin
        new = sha_name(bin, Path.extname(n))

        {Map.put(names, n, new), Map.put(files, new, bin),
         Map.put(deps, new, for(d <- ds, Map.has_key?(names, d), do: names[d]))}
      end)

    rename_loop(wait, by_name, fix, names, files, deps)
  end

  defp text?(n), do: Path.extname(n) in [".js", ".css"]

  defp replace_names(bin, names) do
    Enum.reduce(names, bin, fn {old, new}, acc ->
      String.replace(acc, "./" <> old, "./" <> new)
    end)
  end

  # --- link ----------------------------------------------------------------------------------------------------

  defp link(dir, meta, entry, rt, css, assets, input) do
    outs = outputs(dir, meta)
    map = runtime_map(input, rt)

    missing =
      outs
      |> Enum.flat_map(fn {_, _, _, o} -> externals_of(o) end)
      |> Enum.uniq()
      |> Enum.reject(&Map.has_key?(map, &1))

    if missing != [] do
      {:error,
       for(
         s <- missing,
         do:
           diag(
             input.path,
             "error",
             "ui_runtime_missing",
             "#{s} is not in the vendored runtime (KET_UI_VENDOR_DIR)"
           )
       )}
    else
      {names, files, _deps} = rename(outs, fn _n, bin -> rewrite_externals(bin, map) end)
      {entry_out, _, _, _} = Enum.find(outs, fn {_, _, _, o} -> o["entryPoint"] == entry end)
      entry_file = names[entry_out]
      js = for {old, new} <- names, Path.extname(old) == ".js", new != entry_file, do: new
      css_file = css && sha_name(css, ".css")

      asset_list =
        for {p, {f, bin}} <- Enum.sort(assets),
            do: %{"path" => p, "file" => f, "bytes" => byte_size(bin)}

      rt_used =
        outs
        |> Enum.flat_map(fn {_, _, _, o} -> externals_of(o) end)
        |> Enum.map(&map[&1])
        |> closure(rt["deps"])

      blobs =
        files
        |> Map.merge(Map.new(assets, fn {_, {f, bin}} -> {f, bin} end))
        |> Map.merge(Map.take(rt["files"], rt_used))
        |> then(&if css_file, do: Map.put(&1, css_file, css), else: &1)

      item_js = [entry_file | js]
      js_gz = Enum.sum_by(item_js, &gz(files[&1]))
      css_gz = if css, do: gz(css), else: 0

      {:ok,
       %{
         "compiled" => true,
         "entry" => entry_file,
         "chunks" => Enum.sort(js),
         "css" => css_file,
         "assets" => asset_list,
         "runtime" => %{
           "family" => family(input),
           "imports" =>
             outs
             |> Enum.flat_map(fn {_, _, _, o} -> externals_of(o) end)
             |> Enum.map(&map[&1])
             |> Enum.uniq()
             |> Enum.sort(),
           "files" => Enum.sort(rt_used)
         },
         "integrity" => Map.new(blobs, fn {f, bin} -> {f, sri(bin)} end),
         "sizes" => %{
           "js_gz" => js_gz,
           "css_gz" => css_gz,
           "total_gz" => js_gz + css_gz,
           "runtime_gz" => Enum.sum_by(rt_used, &gz(rt["files"][&1])),
           "assets" => Enum.sum_by(asset_list, & &1["bytes"]),
           "budget_kb" => get_in(input.manifest, ["manifest", "budget_kb"])
         },
         "modules" => modules(outs, input),
         "blobs" => blobs
       }, []}
    end
  end

  defp externals_of(o), do: for(%{"path" => p, "external" => true} <- o["imports"] || [], do: p)

  # specifier => runtime file (aliases resolved)
  defp runtime_map(input, rt) do
    case family(input) do
      nil ->
        %{}

      f ->
        imports = rt["imports"]

        aliased =
          for {a, target} <- @aliases[f],
              Map.has_key?(imports, target),
              into: %{},
              do: {a, imports[target]}

        Map.merge(imports, aliased)
    end
  end

  defp closure(files, deps) do
    Enum.reduce(files, MapSet.new(), &walk(&1, deps, &2)) |> MapSet.to_list()
  end

  defp walk(nil, _deps, acc), do: acc

  defp walk(f, deps, acc) do
    if MapSet.member?(acc, f),
      do: acc,
      else: Enum.reduce(Map.get(deps, f, []), MapSet.put(acc, f), &walk(&1, deps, &2))
  end

  @doc false
  # `from"spec"`, `import"spec"` and `import("spec")` of runtime specifiers → `./<file>`
  def rewrite_externals(bin, map) when map == %{}, do: bin

  # the alternatives are escaped runtime specifiers from the vendor lock
  # sobelow_skip ["DOS.Regex"]
  def rewrite_externals(bin, map) do
    alts =
      map |> Map.keys() |> Enum.sort_by(&(-byte_size(&1))) |> Enum.map_join("|", &Regex.escape/1)

    re = Regex.compile!(~S/(\bfrom\s*|\bimport\s*\(\s*|\bimport\s*)(["'])(/ <> alts <> ~S/)\2/)
    Regex.replace(re, bin, fn _, pre, q, spec -> pre <> q <> "./" <> map[spec] <> q end)
  end

  # the per-module size breakdown of the item's own JS (the size meter, 19 §6.6)
  defp modules(outs, input) do
    outs
    |> Enum.filter(fn {n, _, _, _} -> Path.extname(n) == ".js" end)
    |> Enum.flat_map(fn {_, _, _, o} -> Map.to_list(o["inputs"] || %{}) end)
    |> Enum.group_by(fn {p, _} -> module_name(p, input) end, fn {_, i} ->
      i["bytesInOutput"] || 0
    end)
    |> Enum.map(fn {p, bs} -> %{"path" => p, "bytes" => Enum.sum(bs)} end)
    |> Enum.reject(&(&1["bytes"] == 0))
    |> Enum.sort_by(&{-&1["bytes"], &1["path"]})
    |> Enum.take(50)
  end

  defp module_name(p, input) do
    case String.split(p, "node_modules/") do
      [_ | [_ | _] = rest] -> List.last(rest)
      _ -> repo_path(String.replace_prefix(p, "src/", ""), input)
    end
  end

  # --- tsc ---------------------------------------------------------------------------------------------------

  defp typecheck(_dir, %{typecheck: :off}, _vendor, _family), do: []

  # fixed names inside the private compile dir
  # sobelow_skip ["Traversal.FileModule"]
  defp typecheck(dir, input, vendor, family) do
    bin = Keyword.get(Application.get_env(:ket, :boot, []), :tsc_bin) || "tsc"
    ts? = Enum.any?(input.files, fn {p, _} -> Path.extname(p) in [".ts", ".tsx"] end)

    cond do
      not ts? ->
        []

      System.find_executable(bin) == nil ->
        [
          diag(
            input.path,
            "info",
            "ui_typecheck_skipped",
            "type-check skipped: tsc is not installed (KET_TSC_BIN=#{bin})"
          )
        ]

      true ->
        File.write!(Path.join(dir, "tsconfig.json"), tsconfig(vendor, family || "react"))
        tsc(bin, dir, input)
    end
  end

  defp tsc(bin, dir, input) do
    sev = if input.typecheck == :required, do: "error", else: "warning"
    opts = [cd: dir, env: Tailwind.tool_env(dir), stderr_to_stdout: true, timeout: @cmd_ms]

    case MuonTrap.cmd(bin, ["-p", "tsconfig.json", "--pretty", "false"], opts) do
      {_, 0} ->
        []

      {_, :timeout} ->
        [diag(input.path, "warning", "ui_compile_timeout", "type-check timed out after 10 s")]

      {out, _} ->
        out |> Build.parse_tsc(sev) |> Enum.map(&from_tool(&1, input, "tsc"))
    end
  end

  defp tsconfig(vendor, family) do
    nps = vendor.node_paths
    kit = ["./node_modules/@ket/ui-kit/index.d.ts"]

    compat =
      if family == "preact" do
        np = hd(nps)

        %{
          "react" => [Path.join(np, "preact/compat")],
          "react-dom" => [Path.join(np, "preact/compat")],
          "react-dom/client" => [Path.join(np, "preact/compat")],
          "react/jsx-runtime" => [Path.join(np, "preact/jsx-runtime")]
        }
      else
        %{}
      end

    Jason.encode!(%{
      "compilerOptions" => %{
        "target" => "es2020",
        "lib" => ["es2022", "dom", "dom.iterable"],
        "module" => "esnext",
        "moduleResolution" => "bundler",
        "jsx" => "react-jsx",
        "jsxImportSource" => family,
        "strict" => true,
        "noEmit" => true,
        "skipLibCheck" => true,
        "resolveJsonModule" => true,
        "allowImportingTsExtensions" => true,
        "types" => [],
        "paths" =>
          Map.merge(compat, %{
            "@ket/ui-kit" => kit,
            "@ket/ui-kit/runtime" => kit,
            "@ket/ui-kit/email" => ["./node_modules/@ket/ui-kit/email.d.ts"],
            "@ui/*" => ["./src/components/*"],
            "*" => Enum.flat_map(nps, &[Path.join(&1, "*"), Path.join(&1, "@types/*")])
          })
      },
      "include" => ["src", "ket-env.d.ts"]
    })
  end

  # --- checks --------------------------------------------------------------------------------------------------

  # checked on the minified item JS (entry + chunks, not the runtime), so a comment or dead string does not count
  defp contract(input, build),
    do: contract_check(input, Enum.map_join([build["entry"] | build["chunks"]], "
", &build["blobs"][&1]))

  @doc false
  # also the agent eval's check of an accepted ui_kit proposal (#379): on the source files, no build
  def contract(input) do
    text =
      [input.files | Map.values(input.components)]
      |> Enum.flat_map(&Map.to_list/1)
      |> Enum.filter(fn {p, _} -> Path.extname(p) in [".html" | @code_exts] end)
      |> Enum.map_join(
        "
",
        &elem(&1, 1)
      )

    contract_check(input, text)
  end

  defp contract_check(%{kind: kind} = input, text) do
    case @contracts[kind] do
      nil ->
        []

      {sev, re, code, msg} ->
        if Regex.match?(re, text), do: [], else: [diag(input.path, to_string(sev), code, msg)]
    end
  end

  defp budget(input, build) do
    kb = get_in(build, ["sizes", "budget_kb"])
    total = get_in(build, ["sizes", "total_gz"]) || 0

    if is_integer(kb) and total > kb * 1024 do
      [
        Map.put(
          diag(input.path, "warning", "ui_over_budget", over_budget(total, kb, input.kind)),
          "file",
          input.path <> "/ui.json"
        )
      ]
    else
      []
    end
  end

  @doc false
  def over_budget(total, kb, kind) do
    max =
      case Manifest.budget(kind) do
        {_, m} -> m
        nil -> kb
      end

    "#{Float.round(total / 1024, 1)} KB gzipped (JS + CSS without the runtime) is over the #{kb} KB budget; " <>
      "raise budget_kb in ui.json (at most #{max}) or deploys fail"
  end

  # --- storage -------------------------------------------------------------------------------------------------

  defp store(pid, blobs) do
    for {file, bin} <- blobs, do: {:ok, _} = Ket.Storage.put("ui/#{pid}/#{file}", bin)
    :ok
  end

  # every compiled file by name, for the dashboard's preview frame (19 §13.3): JS and CSS as text, the rest base64
  defp inline(blobs) do
    Map.new(blobs, fn {f, bin} ->
      if text?(f) and String.valid?(bin),
        do: {f, %{"encoding" => "utf-8", "content" => bin}},
        else: {f, %{"encoding" => "base64", "content" => Base.encode64(bin)}}
    end)
  end

  @doc "The stored compiled file `file` of project `pid` (`<sha256>.<ext>`)."
  @spec file(String.t(), String.t()) :: {:ok, binary()} | {:error, term()}
  def file(pid, file), do: Ket.Storage.get("ui/#{pid}/#{file}")

  # --- helpers -------------------------------------------------------------------------------------------------

  defp from_tool(d, input, source) do
    %{
      "file" => if(d["file"], do: repo_path(d["file"], input), else: input.path),
      "line" => d["line"] || 1,
      "col" => d["column"] || 1,
      "severity" => d["severity"],
      "code" => d["code"] || source,
      "message" => d["message"]
    }
  end

  # a compile-dir path (without src/) → the repo path
  defp repo_path("item/" <> rest, %{kind: "email", path: path}) when rest in ["email.tsx"],
    do: path

  defp repo_path("item/" <> rest, input), do: input.path <> "/" <> rest
  defp repo_path("components/" <> rest, _input), do: "ui/component/" <> rest
  defp repo_path(other, _input), do: other

  defp diag(file, sev, code, msg),
    do: %{
      "file" => file,
      "line" => 1,
      "col" => 1,
      "severity" => sev,
      "code" => code,
      "message" => msg
    }

  defp sha_name(bin, ext), do: Base.encode16(:crypto.hash(:sha256, bin), case: :lower) <> ext

  defp sri(bin), do: "sha384-" <> Base.encode64(:crypto.hash(:sha384, bin))

  defp gz(nil), do: 0
  defp gz(bin), do: byte_size(:zlib.gzip(bin))

  defp js(v), do: Jason.encode!(v, escape: :javascript_safe)

  defp map(%{} = m), do: m
  defp map(_), do: %{}

  defp decode(nil), do: %{}

  defp decode(bin) do
    case Jason.decode(bin) do
      {:ok, %{} = m} -> m
      _ -> %{}
    end
  end
end
