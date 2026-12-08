defmodule Ket.UiKit.Manifest do
  @moduledoc """
  Push validation of one UI Kit item (19 §4.1, §6.2): the manifest (`ui.json`, `kit.json` for kits), the entry, the
  JSON files (strings, fixtures), locales, variants, the HTML snippet rules of §6.1 step 2 (no inline `<script>`, no
  `on*=` handlers, no `javascript:` URLs, no `<base>`), the import allow-list (§5) and `@ui/<name>` components, and
  the item limits (200 files, 2 MB of sources, 4 MB of assets).

  `check/4` takes the item's files (`%{relative path => bytes}`) and what the commit holds (`components`: names of
  `ui/component/*`, `kits`: `ui/survey_kit/*` paths) plus, optionally, `packages`: the names an instance admin
  vendored (`Ket.UiKit.Vendor.extra_names/0`), allowed beside the bundled list. Diagnostics are `%{"file", "line", "col", "severity", "code",
  "message"}` with repo paths. The compile itself (esbuild, Tailwind, tsc, budgets of the output) is
  `Ket.UiKit.Compile`'s.
  """

  alias Ket.Flags.Schema
  alias Ket.UiKit.Tailwind

  @kinds ~w(survey survey_kit consent_banner feedback_widget crash_dialog in_app component email)
  # 19 §6.6: kind => {default budget, hard maximum} in KB (gzipped JS + CSS)
  @budgets %{
    "survey" => {12, 40},
    "survey_kit" => {8, 24},
    "consent_banner" => {6, 16},
    "feedback_widget" => {12, 40},
    "crash_dialog" => {8, 24},
    "in_app" => {10, 40}
  }
  @prefetch %{
    "consent_banner" => "eager",
    "in_app" => "idle",
    "feedback_widget" => "intent"
  }
  @needs_manifest ~w(survey consent_banner feedback_widget crash_dialog in_app)
  @keys ~w(kind title entry runtime kit sandbox platforms budget_kb prefetch motion props props_schema locales
    variants description)
  @entries ~w(index.tsx index.ts index.jsx index.js index.html)
  @code_exts ~w(.tsx .ts .jsx .js .mjs)
  @asset_dir "assets/"
  @max_files 200
  @max_sources 2 * 1024 * 1024
  @max_assets 4 * 1024 * 1024
  @slug ~r/\A[a-z0-9][a-z0-9_-]{0,63}\z/
  @locale ~r/\A[a-z]{2,3}(-[A-Za-z0-9]{2,8})*\z/
  @preset ~r/\A[a-z0-9][a-z0-9-]{0,39}\z/
  @easing ~r/\A(?:linear|ease|ease-in|ease-out|ease-in-out|cubic-bezier\(\s*-?[0-9.]+\s*(?:,\s*-?[0-9.]+\s*){3}\))\z/
  # 19 §5: the vendored allow-list (web UIs; emails add react-email and @react-email/render)
  @web_pkgs ~w(preact react react-dom motion lucide-react clsx @ket/ui-kit)
  @email_pkgs ~w(react react-email @react-email/render @ket/ui-kit)
  @react_only ~w(motion/react)

  @doc "The packages the allow-list bundled with Ket lets an item of `kind` import (19 §5)."
  def allowed_packages("email"), do: @email_pkgs
  def allowed_packages(_kind), do: @web_pkgs

  @doc "The UI Kit kinds."
  def kinds, do: @kinds

  @doc "`{default, hard maximum}` budget in KB of `kind`, nil for kinds without one."
  def budget(kind), do: Map.get(@budgets, kind)

  @doc "The runtime of a web item (`preact@11.2.0` or `react@19.3.1`), nil for emails."
  def runtime("email", _manifest), do: nil
  def runtime(_kind, %{"runtime" => "react"}), do: "react@19.3.1"
  def runtime(_kind, _manifest), do: "preact@11.2.0"

  @doc """
  Validates item `path` of `kind` with `files`. `{:ok, output, warnings}` (output: the normalized manifest, entry,
  files, imports, kit, locales, variants, fixtures, sizes) or `{:error, diagnostics}` (errors first).
  """
  @spec check(String.t(), String.t(), %{String.t() => binary()}, map()) ::
          {:ok, map(), [map()]} | {:error, [map()]}
  def check(kind, path, files, ctx) do
    st = %{kind: kind, path: path, files: files, ctx: ctx, diags: []}

    st =
      st
      |> limits()
      |> manifest()
      |> json_files()
      |> sources()
      |> html_files()
      |> css_files()
      |> locales()

    {errors, warnings} = Enum.split_with(Enum.reverse(st.diags), &(&1["severity"] == "error"))

    if errors == [],
      do: {:ok, output(st), warnings},
      else: {:error, errors ++ warnings}
  end

  # --- limits ------------------------------------------------------------------------------------------------

  defp limits(st) do
    {assets, sources} = Enum.split_with(st.files, fn {p, _} -> asset?(p) end)
    a = Enum.sum_by(assets, fn {_, b} -> byte_size(b) end)
    s = Enum.sum_by(sources, fn {_, b} -> byte_size(b) end)

    st
    |> Map.put(:sizes, %{"sources" => s, "assets" => a, "files" => map_size(st.files)})
    |> err_if(
      map_size(st.files) > @max_files,
      nil,
      "ui_too_many_files",
      "over #{@max_files} files"
    )
    |> err_if(s > @max_sources, nil, "ui_sources_too_large", "sources over 2 MB")
    |> err_if(a > @max_assets, nil, "ui_assets_too_large", "assets over 4 MB")
  end

  defp asset?(p), do: String.starts_with?(p, @asset_dir)

  # --- the manifest ------------------------------------------------------------------------------------------

  defp manifest(%{kind: "email"} = st) do
    src = Map.get(st.files, "email.tsx", "")
    front = front_matter(src)

    st
    |> Map.merge(%{
      manifest: Map.take(front, ["render", "subject", "preheader"]),
      entry: "email.tsx"
    })
    |> err_if(
      front["render"] not in [nil, "static", "per_message"],
      "email.tsx",
      "ui_manifest_invalid",
      "render must be static or per_message"
    )
    |> default_export("email.tsx")
  end

  defp manifest(%{kind: "survey_kit"} = st) do
    m = decoded(st, "ui.json")
    st = Map.merge(st, %{manifest: if(is_map(m), do: m, else: %{}), entry: nil})

    case decoded(st, "kit.json") do
      %{} = kit -> kit(st, kit)
      nil -> err(st, "kit.json", "ui_manifest_missing", "a survey kit needs kit.json")
      _ -> st
    end
  end

  defp manifest(st) do
    case decoded(st, "ui.json") do
      %{} = m ->
        st |> Map.put(:manifest, m) |> fields(m) |> entry(m["entry"])

      nil when st.kind in @needs_manifest ->
        st
        |> Map.merge(%{manifest: %{}, entry: nil})
        |> err("ui.json", "ui_manifest_missing", "ui.json is missing")

      nil ->
        st |> Map.put(:manifest, %{}) |> entry(nil)

      _ ->
        Map.merge(st, %{manifest: %{}, entry: nil})
    end
  end

  # nil when absent; :bad (already reported) when not a JSON object
  defp decoded(st, file) do
    case Map.fetch(st.files, file) do
      {:ok, body} ->
        case Jason.decode(body) do
          {:ok, %{} = m} -> m
          _ -> :bad
        end

      :error ->
        nil
    end
  end

  defp fields(st, m) do
    unknown = Map.keys(m) -- @keys
    {default, max} = Map.get(@budgets, st.kind, {nil, nil})

    st
    |> warn_if(
      unknown != [],
      "ui.json",
      "ui_manifest_unknown",
      "unknown keys: #{Enum.join(unknown, ", ")}"
    )
    |> bad_unless(m["kind"] in [nil, st.kind], "kind is #{st.kind} (the directory)")
    |> bad_unless(
      opt_string?(m["title"], 200),
      "title must be a string of at most 200 characters"
    )
    |> bad_unless(m["runtime"] in [nil, "preact", "react"], "runtime must be preact or react")
    |> bad_unless(m["sandbox"] in [nil, "shadow", "iframe"], "sandbox must be shadow or iframe")
    |> bad_unless(
      platforms?(m["platforms"]),
      "platforms must be a non-empty list of web, android"
    )
    |> bad_unless(
      m["prefetch"] in [nil, "show", "intent", "idle", "eager"],
      "prefetch must be show, intent, idle or eager"
    )
    |> bad_unless(m["props"] in [nil, "static", "script"], "props must be static or script")
    |> props_schema(m["props_schema"], m["props"])
    |> bad_unless(
      motion?(m["motion"]),
      "motion must map enter/exit to preset names or {preset, duration, easing, spring, stagger}"
    )
    |> bad_unless(
      locales_field?(m["locales"]),
      "locales must be {default: <locale>, rtl: [<locale>]}"
    )
    |> bad_unless(
      variants_field?(m["variants"]),
      "variants must map variant keys to {props: {...}}"
    )
    |> budget(m["budget_kb"], default, max)
    |> kit_ref(m["kit"])
  end

  # 19 §8: script props are checked against props_schema, a `Ket.Flags.Schema` subset checked here at push time
  defp props_schema(st, nil, "script"),
    do:
      warn(
        st,
        "ui.json",
        "ui_props_schema_missing",
        "props: script without props_schema: script results are not validated"
      )

  defp props_schema(st, nil, _props), do: st

  defp props_schema(st, schema, _props) when is_map(schema) do
    case Schema.check(schema) do
      :ok -> st
      {:error, {path, msg}} -> bad(st, "props_schema#{path} #{msg}")
    end
  end

  defp props_schema(st, _schema, _props), do: bad(st, "props_schema must be an object")

  defp budget(st, nil, _default, _max), do: st

  defp budget(st, _kb, nil, _max),
    do: warn(st, "ui.json", "ui_manifest_invalid", "budget_kb is ignored for #{st.kind} items")

  defp budget(st, kb, _default, max) when is_integer(kb) and kb >= 1 and kb <= max, do: st

  defp budget(st, _kb, _default, max),
    do: err(st, "ui.json", "ui_over_budget", "budget_kb must be 1..#{max} for #{st.kind} items")

  defp kit_ref(st, nil), do: st

  defp kit_ref(%{kind: "survey"} = st, kit) when is_binary(kit) do
    if MapSet.member?(st.ctx.kits, kit),
      do: st,
      else: err(st, "ui.json", "ui_kit_missing", "kit #{kit} is not in this commit")
  end

  defp kit_ref(st, _), do: bad(st, "kit must be a ui/survey_kit/<name> path of a survey item")

  defp bad_unless(st, true, _msg), do: st
  defp bad_unless(st, false, msg), do: bad(st, msg)
  defp bad(st, msg), do: err(st, "ui.json", "ui_manifest_invalid", msg)

  defp opt_string?(nil, _max), do: true
  defp opt_string?(s, max), do: is_binary(s) and String.length(s) <= max

  defp platforms?(nil), do: true

  defp platforms?(ps),
    do: is_list(ps) and ps != [] and Enum.all?(ps, &(&1 in ["web", "android"]))

  defp motion?(nil), do: true

  defp motion?(%{} = m),
    do: Enum.all?(m, fn {k, v} -> k in ["enter", "exit", "step", "list"] and motion_spec?(v) end)

  defp motion?(_), do: false

  # a preset name, or the curve editor's {preset, duration, easing, spring, stagger} (19 §13.4)
  defp motion_spec?(v) when is_binary(v), do: Regex.match?(@preset, v)

  defp motion_spec?(%{} = v),
    do:
      Enum.all?(v, fn
        {"preset", p} -> is_binary(p) and Regex.match?(@preset, p)
        {"duration", d} -> is_integer(d) and d in 0..5_000
        {"stagger", d} -> is_integer(d) and d in 0..1_000
        {"easing", e} -> is_binary(e) and Regex.match?(@easing, e)
        {"spring", sp} -> spring?(sp)
        _ -> false
      end)

  defp motion_spec?(_), do: false

  defp spring?(%{} = sp),
    do:
      Enum.all?(sp, fn
        {"stiffness", n} -> is_number(n) and n >= 1 and n <= 2_000
        {"damping", n} -> is_number(n) and n >= 0 and n <= 200
        {"mass", n} -> is_number(n) and n >= 0.1 and n <= 20
        _ -> false
      end)

  defp spring?(_), do: false

  defp locales_field?(nil), do: true

  defp locales_field?(%{} = l),
    do:
      Enum.all?(l, fn
        {"default", d} -> locale?(d)
        {"rtl", rtl} -> is_list(rtl) and Enum.all?(rtl, &locale?/1)
        _ -> false
      end)

  defp locales_field?(_), do: false

  defp locale?(l), do: is_binary(l) and Regex.match?(@locale, l)

  defp variants_field?(nil), do: true

  defp variants_field?(%{} = v),
    do:
      map_size(v) <= 20 and
        Enum.all?(v, fn {k, x} -> Regex.match?(@slug, k) and is_map(x) and props_only?(x) end)

  defp variants_field?(_), do: false

  defp props_only?(x), do: Map.keys(x) -- ["props"] == [] and is_map(Map.get(x, "props", %{}))

  defp entry(st, nil) do
    case Enum.find(@entries, &Map.has_key?(st.files, &1)) do
      nil ->
        st
        |> Map.put(:entry, nil)
        |> err(nil, "ui_entry_missing", "no entry (index.tsx or index.html)")

      e ->
        st |> Map.put(:entry, e) |> entry_export(e)
    end
  end

  defp entry(st, e) when is_binary(e) do
    cond do
      not Map.has_key?(st.files, e) ->
        st
        |> Map.put(:entry, nil)
        |> err("ui.json", "ui_entry_missing", "entry #{e} is not in the item")

      Path.extname(e) not in [".html" | @code_exts] ->
        st |> Map.put(:entry, nil) |> bad("entry must be a .tsx, .ts, .jsx, .js or .html file")

      true ->
        st |> Map.put(:entry, e) |> entry_export(e)
    end
  end

  defp entry(st, _), do: st |> Map.put(:entry, nil) |> bad("entry must be a file name")

  defp entry_export(st, e),
    do: if(Path.extname(e) == ".html", do: st, else: default_export(st, e))

  # components may export named parts only
  defp default_export(%{kind: "component"} = st, _file), do: st

  defp default_export(st, file) do
    if Regex.match?(
         ~r/export\s+default\b|export\s*\{[^}]*\bas\s+default\b/,
         st.files[file] || ""
       ),
       do: st,
       else:
         err(st, file, "ui_entry_no_default", "the entry needs a default export (the component)")
  end

  # --- survey kits -------------------------------------------------------------------------------------------

  defp kit(st, kit) do
    inputs = Map.get(kit, "inputs", %{})
    custom = Map.get(kit, "custom", %{})

    st =
      st
      |> err_if(
        not is_map(inputs),
        "kit.json",
        "ui_manifest_invalid",
        "inputs must map question types to files"
      )
      |> err_if(
        not is_map(custom),
        "kit.json",
        "ui_manifest_invalid",
        "custom must map type names to inputs"
      )
      |> Map.put(:kit_types, if(is_map(inputs), do: Map.keys(inputs), else: []))
      |> Map.put(:kit_custom, if(is_map(custom), do: custom_defs(custom), else: %{}))

    st = if is_map(inputs), do: Enum.reduce(inputs, st, &kit_input/2), else: st
    if is_map(custom), do: Enum.reduce(custom, st, &kit_custom/2), else: st
  end

  defp kit_input({type, file}, st) do
    cond do
      not Regex.match?(@slug, type) ->
        err(
          st,
          "kit.json",
          "ui_manifest_invalid",
          "input type #{inspect(type)} is not a type name"
        )

      not (is_binary(file) and Map.has_key?(st.files, file)) ->
        err(
          st,
          "kit.json",
          "ui_entry_missing",
          "input #{type}: #{inspect(file)} is not in the kit"
        )

      true ->
        st
    end
  end

  defp kit_custom({name, %{"component" => file} = c}, st) when is_binary(file) do
    st
    |> err_if(
      not Regex.match?(@slug, name),
      "kit.json",
      "ui_manifest_invalid",
      "custom type #{inspect(name)}"
    )
    |> err_if(
      not Map.has_key?(st.files, file),
      "kit.json",
      "ui_entry_missing",
      "custom #{name}: #{file} is not in the kit"
    )
    |> err_if(
      not Enum.all?(["settings_schema", "value_schema"], &(c[&1] == nil or is_map(c[&1]))),
      "kit.json",
      "ui_manifest_invalid",
      "custom #{name}: settings_schema and value_schema must be JSON Schema objects"
    )
    |> schema_subset(name, "settings_schema", c["settings_schema"])
    |> schema_subset(name, "value_schema", c["value_schema"])
  end

  defp kit_custom({name, _}, st),
    do: err(st, "kit.json", "ui_manifest_invalid", "custom #{name} needs a component file")

  # surveys validate answers with Ket.Flags.Schema (19 §9.2): a schema outside its subset is refused here
  defp schema_subset(st, name, key, %{} = schema) do
    case Schema.check(schema) do
      :ok ->
        st

      {:error, {path, msg}} ->
        err(st, "kit.json", "ui_manifest_invalid", "custom #{name}: #{key}#{path} #{msg}")
    end
  end

  defp schema_subset(st, _name, _key, _schema), do: st

  # what the survey editor and the surveys Ops need of each custom type (19 §9.2)
  defp custom_defs(custom) do
    for {name, %{} = c} <- custom, into: %{} do
      {name,
       %{
         "label" => if(is_binary(c["label"]), do: c["label"], else: name),
         "settings_schema" => c["settings_schema"],
         "value_schema" => c["value_schema"] || true
       }}
    end
  end

  # --- JSON files --------------------------------------------------------------------------------------------

  defp json_files(st) do
    st.files
    |> Enum.filter(fn {p, _} -> Path.extname(p) == ".json" and not asset?(p) end)
    |> Enum.sort()
    |> Enum.reduce(st, fn {p, body}, st ->
      case Jason.decode(body) do
        {:ok, %{}} ->
          st

        {:ok, _} ->
          err(st, p, "json_invalid", "must be a JSON object")

        {:error, %Jason.DecodeError{position: pos}} ->
          err(st, p, "json_invalid", "invalid JSON", line_of(body, pos))
      end
    end)
  end

  # --- imports -----------------------------------------------------------------------------------------------

  @import_re ~r/(?:\bfrom\s*|\bimport\s*\(\s*|\brequire\s*\(\s*|\bimport\s+)["']([^"'\n]+)["']/

  defp sources(st) do
    code = Enum.filter(st.files, fn {p, _} -> Path.extname(p) in @code_exts and not asset?(p) end)

    Enum.reduce(Enum.sort(code), Map.put(st, :imports, MapSet.new()), fn {p, body}, st ->
      @import_re
      |> Regex.scan(body, return: :index)
      |> Enum.reduce(st, fn [_, {at, len}], st ->
        import_spec(st, p, binary_part(body, at, len), line_of(body, at))
      end)
    end)
  end

  defp import_spec(st, file, "@ui/" <> name, line) do
    name = name |> String.split("/") |> hd()

    if MapSet.member?(st.ctx.components, name),
      do: %{st | imports: MapSet.put(st.imports, name)},
      else:
        err(
          st,
          file,
          "ui_component_missing",
          "component ui/component/#{name} is not in this commit",
          line
        )
  end

  defp import_spec(st, file, "." <> _ = rel, line) do
    if inside?(Path.split(Path.dirname(file)) ++ Path.split(rel)),
      do: st,
      else: err(st, file, "ui_import_outside", "#{rel} leaves the item", line)
  end

  defp import_spec(st, file, spec, line) do
    pkg = package(spec)
    allowed = allowed_packages(st.kind)

    vendored = Map.get(st.ctx, :packages, MapSet.new())

    cond do
      pkg not in allowed and not MapSet.member?(vendored, pkg) ->
        err(
          st,
          file,
          "ui_import_not_allowed",
          "#{spec} is not in the allow-list; ask an instance admin to vendor it",
          line
        )

      spec in @react_only and st.manifest["runtime"] != "react" ->
        err(
          st,
          file,
          "ui_runtime_mismatch",
          "#{spec} needs \"runtime\": \"react\" in ui.json",
          line
        )

      true ->
        st
    end
  end

  # a relative import stays under the item directory
  defp inside?(segs) do
    segs
    |> Enum.reduce_while(0, fn
      ".", d -> {:cont, d}
      "..", 0 -> {:halt, :outside}
      "..", d -> {:cont, d - 1}
      _, d -> {:cont, d + 1}
    end)
    |> is_integer()
  end

  defp package("@" <> _ = spec), do: spec |> String.split("/") |> Enum.take(2) |> Enum.join("/")
  defp package(spec), do: spec |> String.split("/") |> hd()

  # --- HTML snippets (19 §6.1 step 2) -------------------------------------------------------------------------

  @html_rules [
    {~r/<script\b(?![^>]*\bsrc\s*=)[^>]*>/i, "html_inline_script",
     "inline <script> is not allowed: use <script type=\"module\" src=\"./behaviour.ts\">"},
    {~r/<script\b[^>]*\bsrc\s*=\s*(?:["'](?!\.\/)|(?!["'.]))/i, "html_script_src",
     "a <script src> must be a relative ./ module of the item"},
    {~r/<[a-z][^>]*\s(on[a-z]+)\s*=/i, "html_event_handler",
     "on* attributes are not allowed: use data-ket-action"},
    {~r/javascript\s*:/i, "html_javascript_url", "javascript: URLs are not allowed"},
    {~r/<base\b/i, "html_base", "<base> is not allowed"}
  ]

  defp html_files(st) do
    st.files
    |> Enum.filter(fn {p, _} -> Path.extname(p) in [".html", ".htm"] and not asset?(p) end)
    |> Enum.sort()
    |> Enum.reduce(st, fn {p, body}, st ->
      Enum.reduce(@html_rules, st, &html_rule(&1, &2, p, body))
    end)
  end

  defp html_rule({re, code, msg}, st, p, body) do
    case Regex.run(re, body, return: :index) do
      [{at, _} | _] -> err(st, p, code, msg, line_of(body, at))
      nil -> st
    end
  end

  # --- stylesheets (Tailwind directives that run code or read outside the item) ---------------------------

  defp css_files(st) do
    for {p, body} <- Enum.sort(st.files),
        Path.extname(p) == ".css" and not asset?(p),
        {line, msg} <- Tailwind.css_violations(body),
        reduce: st do
      st -> err(st, p, "ui_css_not_allowed", msg, {line, 1})
    end
  end

  # --- locales (19 §11.3) ------------------------------------------------------------------------------------

  defp locales(st) do
    strings =
      for {"strings/" <> f, body} <- st.files, Path.extname(f) == ".json", into: %{} do
        {Path.rootname(f), decode_map(body)}
      end

    default = get_in(st.manifest, ["locales", "default"]) || "en"

    st =
      strings
      |> Map.keys()
      |> Enum.reduce(Map.put(st, :locales, strings |> Map.keys() |> Enum.sort()), fn l, st ->
        err_if(
          st,
          not locale?(l),
          "strings/#{l}.json",
          "ui_locale_invalid",
          "#{l} is not a locale tag"
        )
      end)

    cond do
      strings == %{} ->
        st

      not Map.has_key?(strings, default) ->
        err(
          st,
          "strings/#{default}.json",
          "ui_locale_missing",
          "the default locale #{default} has no strings"
        )

      true ->
        keys = strings[default] |> Map.keys() |> MapSet.new()

        Enum.reduce(strings, st, fn {l, m}, st ->
          missing = keys |> MapSet.difference(MapSet.new(Map.keys(m))) |> Enum.sort()

          warn_if(
            st,
            missing != [],
            "strings/#{l}.json",
            "ui_strings_missing",
            "missing keys (the default locale's are used): #{Enum.join(Enum.take(missing, 10), ", ")}"
          )
        end)
    end
  end

  defp decode_map(body) do
    case Jason.decode(body) do
      {:ok, %{} = m} -> m
      _ -> %{}
    end
  end

  # --- the output --------------------------------------------------------------------------------------------

  defp output(st) do
    m = st.manifest

    variants =
      for(p <- Map.keys(st.files), ["variants", k | _] <- [String.split(p, "/")], do: k)
      |> Enum.concat(Map.keys(m["variants"] || %{}))
      |> Enum.uniq()
      |> Enum.sort()

    fixtures =
      for p <- Map.keys(st.files),
          String.starts_with?(p, "fixtures/") and Path.extname(p) == ".json",
          do: p |> Path.basename() |> Path.rootname()

    %{
      "manifest" => Map.merge(m, settings(st.kind, m)),
      "entry" => st.entry,
      "imports" =>
        st.imports |> MapSet.to_list() |> Enum.sort() |> Enum.map(&("ui/component/" <> &1)),
      "kit" => m["kit"],
      "kit_types" => Map.get(st, :kit_types, []) |> Enum.sort(),
      "kit_custom" => Map.get(st, :kit_custom, %{}),
      "locales" => st.locales,
      "variants" => variants,
      "fixtures" => Enum.sort(fixtures),
      "sizes" => st.sizes,
      "compiled" => false
    }
  end

  defp settings(kind, _m) when kind in ["email", "component"], do: %{}

  defp settings(kind, m) do
    {default_budget, _} = Map.get(@budgets, kind, {nil, nil})

    Map.merge(
      %{
        "runtime" => "preact",
        "sandbox" => "shadow",
        "platforms" => ["web"],
        "prefetch" => Map.get(@prefetch, kind, "show"),
        "props" => "static",
        "budget_kb" => default_budget
      },
      Map.reject(Map.take(m, ~w(runtime sandbox platforms prefetch props budget_kb)), fn {_, v} ->
        is_nil(v)
      end)
    )
  end

  # --- diagnostics -------------------------------------------------------------------------------------------

  defp line_of(body, pos) do
    pre = binary_part(body, 0, min(max(pos, 0), byte_size(body)))
    lines = String.split(pre, "\n")
    {length(lines), String.length(List.last(lines)) + 1}
  end

  defp err_if(st, true, file, code, msg), do: err(st, file, code, msg)
  defp err_if(st, false, _file, _code, _msg), do: st
  defp warn_if(st, true, file, code, msg), do: warn(st, file, code, msg)
  defp warn_if(st, false, _file, _code, _msg), do: st

  defp err(st, file, code, msg, at \\ {1, 1}), do: diag(st, "error", file, code, msg, at)
  defp warn(st, file, code, msg), do: diag(st, "warning", file, code, msg, {1, 1})

  defp diag(st, severity, file, code, msg, {line, col}) do
    d = %{
      "file" => if(file, do: full(st, file), else: st.path),
      "line" => line,
      "col" => col,
      "severity" => severity,
      "code" => code,
      "message" => msg
    }

    %{st | diags: [d | st.diags]}
  end

  defp full(%{kind: "email", path: path}, _file), do: path
  defp full(st, file), do: st.path <> "/" <> file

  @doc "Front matter fields (`key: value` lines between leading `---` lines) of an email source."
  def front_matter("---\n" <> rest), do: front_fields(rest)
  def front_matter("---\r\n" <> rest), do: front_fields(rest)
  def front_matter(_), do: %{}

  defp front_fields(rest) do
    case String.split(rest, ~r/\r?\n---\r?\n/, parts: 2) do
      [fm, _] ->
        for line <- String.split(fm, ~r/\r?\n/),
            [k, v] <- [String.split(line, ":", parts: 2)],
            into: %{},
            do: {String.trim(k), v |> String.trim() |> String.trim("\"") |> String.trim("'")}

      _ ->
        %{}
    end
  end
end
