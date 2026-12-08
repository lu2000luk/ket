defmodule Ket.Scripts.ElixirHooks.Build do
  @moduledoc false
  # 03 §13 Build: compiles the `.ex` files of one version into the namespace `KetHooks.V<hex>` and returns the
  # `[{module, beam}]` archive, the manifest read from `Hooks.hooks/0` and the diagnostics. The modules are purged
  # from the build node afterwards; loading is `Ket.Scripts.ElixirHooks.Loader`'s job.
  #
  # Namespacing is an AST rewrite, not a textual wrapper: every top-level `defmodule X…` of the version and every
  # alias whose first segment is such an `X` become `KetHooks.V<hex>.X…`, so references between the version's
  # modules resolve in any order and nested modules keep Elixir's own aliasing.
  alias Ket.Scripts.Bridge.Catalog
  alias Ket.Scripts.{Capabilities, HookCatalog, Manifest}

  @timeout_ms 10_000
  @max_heap_words div(512 * 1024 * 1024, :erlang.system_info(:wordsize))
  @max_bytes 1_048_576
  @max_files 50
  @file_name ~r/\A[a-z0-9_][a-z0-9_\-\/]{0,99}\.exs?\z/
  @ext_name ~r/\A[a-zA-Z_][a-zA-Z0-9_]{0,63}\z/
  @hook_opts ~w(priority timeout_ms durable fail_mode sample decide ttl_ms auth when cors rate_limit provider node)a
  # roots a version may not define: they would capture references to Ket itself or the standard library
  @reserved ~w(Ket KetWeb KetHooks Elixir Kernel)a

  @doc "The module namespace of version `scv_id`: `KetHooks.V<16 hex of sha256(id)>`."
  # one namespace per version, from the sha256 of its id
  # sobelow_skip ["DOS.ModuleConcat"]
  def namespace(scv_id) when is_binary(scv_id) do
    hex = :crypto.hash(:sha256, scv_id) |> Base.encode16(case: :lower) |> binary_part(0, 16)
    Module.concat(["KetHooks", "V" <> hex])
  end

  @doc """
  Builds `files` (`%{"hooks.ex" => source}`) of version `scv_id`. `{:ok, build}` with `namespace`, `module` (the
  entry `Hooks` module), `archive` (binary), `sha256` (hex), `bytes`, `manifest` and `diagnostics` (warnings), or
  `{:failed, diagnostics}`.
  """
  def run(scv_id, files) do
    ns = namespace(scv_id)

    with :ok <- check_files(files) do
      task =
        Task.Supervisor.async_nolink(Ket.Scripts.ElixirHooks.TaskSup, fn ->
          Process.flag(:max_heap_size, %{size: @max_heap_words, kill: true, error_logger: false})
          compile(ns, files)
        end)

      result =
        case Task.yield(task, @timeout_ms) || Task.shutdown(task, :brutal_kill) do
          {:ok, res} -> res
          nil -> {:failed, [diag("error", "the build took longer than 10 s")]}
          {:exit, :killed} -> {:failed, [diag("error", "the build used more than 512 MB")]}
          {:exit, reason} -> {:failed, [diag("error", "the build crashed: " <> brief(reason))]}
        end

      # whatever got defined, the build node does not keep it
      purge_namespace(ns)
      result
    end
  end

  @doc "Purges every loaded module under `ns` (`KetHooks.V<hex>`)."
  def purge_namespace(ns) do
    prefix = Atom.to_string(ns)

    for {m, _} <- :code.all_loaded(),
        s = Atom.to_string(m),
        s == prefix or String.starts_with?(s, prefix <> "."),
        do: unload_module(m)

    :ok
  end

  @doc false
  def unload_module(m) do
    :code.purge(m)
    :code.delete(m)
    :code.purge(m)
    :ok
  end

  @doc false
  def check_files(files) when is_map(files) and map_size(files) in 1..@max_files do
    cond do
      not Enum.all?(files, fn {k, v} -> is_binary(k) and is_binary(v) end) ->
        {:failed, [diag("error", "files must map file names to source strings")]}

      bad = Enum.find(Map.keys(files), &(not Regex.match?(@file_name, &1) or &1 =~ "..")) ->
        {:failed,
         [diag("error", "invalid file name #{inspect(bad)} (lowercase path ending .ex)")]}

      files |> Map.values() |> Enum.map(&byte_size/1) |> Enum.sum() > @max_bytes ->
        {:failed, [diag("error", "the sources are over 1 MB")]}

      true ->
        :ok
    end
  end

  def check_files(_),
    do: {:failed, [diag("error", "a version needs 1 to #{@max_files} .ex files")]}

  # All files compile as one block, so references between them are checked once every module exists. Each file is
  # parsed at its own line offset (`layout`), which maps diagnostics back to file and line.
  # ns is the version namespace from namespace/1
  # sobelow_skip ["DOS.ModuleConcat"]
  defp compile(ns, files) do
    layout = layout(files)

    {result, diagnostics} =
      Code.with_diagnostics(fn ->
        try do
          {:ok, do_compile(ns, files, layout)}
        rescue
          e -> {:error, e}
        end
      end)

    diagnostics = Enum.map(diagnostics, &diagnostic(&1, layout))

    case result do
      {:ok, {:error, message}} ->
        {:failed, diagnostics ++ [diag("error", message)]}

      {:ok, {:ok, modules, manifest}} ->
        archive = :erlang.term_to_binary(%{v: 1, namespace: ns, modules: modules}, compressed: 6)

        {:ok,
         %{
           namespace: Atom.to_string(ns),
           module: Atom.to_string(Module.concat(ns, Hooks)),
           archive: archive,
           sha256: :crypto.hash(:sha256, archive) |> Base.encode16(case: :lower),
           bytes: byte_size(archive),
           manifest: manifest,
           diagnostics: diagnostics
         }}

      {:error, e} ->
        # a CompileError repeats what the diagnostics already say
        extra =
          if diagnostics != [] and match?(%CompileError{}, e),
            do: [],
            else: [exception(e, layout)]

        {:failed, diagnostics ++ extra}
    end
  end

  # sorted by name, `hooks.ex` last: a file that uses another file's structs or macros must sort after it
  # (shortcut: no dependency ordering between files; Kernel.ParallelCompiler needs files on disk)
  defp layout(files) do
    files
    |> Enum.sort_by(fn {name, _} -> {name == "hooks.ex", name} end)
    |> Enum.map_reduce(1, fn {name, src}, base ->
      lines = length(String.split(src, "
"))
      {{name, src, base, base + lines - 1}, base + lines + 1}
    end)
    |> elem(0)
  end

  defp locate(line, layout) when is_integer(line) do
    case Enum.find(layout, fn {_, _, first, last} -> line >= first and line <= last end) do
      {name, _, first, _} -> {name, line - first + 1}
      nil -> {nil, nil}
    end
  end

  defp locate(_line, _layout), do: {nil, nil}

  # compiling the hook author's code is the feature (03 §13); script authors are trusted admins (R-1)
  # sobelow_skip ["DOS.ModuleConcat", "RCE.Compile"]
  defp do_compile(ns, _files, layout) do
    quoted =
      Enum.map(layout, fn {name, src, base, _} ->
        {name, Code.string_to_quoted!(src, file: name, line: base, columns: true)}
      end)

    tops = quoted |> Enum.flat_map(fn {_, ast} -> top_modules(ast) end) |> MapSet.new()

    case Enum.find(tops, &reserved?/1) do
      nil ->
        block = {:__block__, [], Enum.map(quoted, fn {_, ast} -> rewrite(ast, ns, tops) end)}
        block |> Code.compile_quoted("hooks") |> entry(ns)

      root ->
        {:error, "a top-level module may not be named #{root} (it shadows an existing module)"}
    end
  end

  # ns is the version namespace from namespace/1
  # sobelow_skip ["DOS.ModuleConcat"]
  defp entry(modules, ns) do
    entry = Module.concat(ns, Hooks)
    prefix = Atom.to_string(ns) <> "."
    stray = for {m, _} <- modules, not String.starts_with?(Atom.to_string(m), prefix), do: m

    cond do
      # a defmodule nested in an expression or named by an atom escapes the rewrite: it would be global
      stray != [] ->
        Enum.each(stray, &unload_module/1)

        {:error,
         "#{inspect(hd(stray))} is not under the version's namespace: define modules with a plain top-level defmodule Name"}

      not Enum.any?(modules, &(elem(&1, 0) == entry)) ->
        {:error, "the entry module Hooks is missing (defmodule Hooks do use Ket.Hooks ...)"}

      not (function_exported?(entry, :hooks, 0) and function_exported?(entry, :handle, 3)) ->
        {:error, "Hooks must define hooks/0 and handle/3 (use Ket.Hooks)"}

      true ->
        with {:ok, manifest} <- manifest(entry), do: {:ok, modules, manifest}
    end
  end

  # root is a top-level alias of the trusted author's source
  # sobelow_skip ["DOS.ModuleConcat"]
  defp reserved?(root),
    do: root in @reserved or Code.ensure_loaded?(Module.concat([root]))

  defp top_modules({:__block__, _, forms}), do: Enum.flat_map(forms, &top_modules/1)

  defp top_modules({:defmodule, _, [{:__aliases__, _, [h | _]}, _]}) when is_atom(h), do: [h]
  defp top_modules(_), do: []

  # the segments of our own KetHooks.V<hex> namespace
  # sobelow_skip ["DOS.StringToAtom"]
  defp rewrite(ast, ns, tops) do
    segments = ns |> Module.split() |> Enum.map(&String.to_atom/1)

    Macro.prewalk(ast, fn
      {:__aliases__, meta, [h | t]} = node when is_atom(h) ->
        if MapSet.member?(tops, h), do: {:__aliases__, meta, segments ++ [h | t]}, else: node

      node ->
        node
    end)
  end

  # --- manifest (03 §9.2 step 7, the same checks as a JS version) --------------------------------------------

  def manifest(entry) do
    with {:ok, hooks} <- hooks(entry),
         :ok <- check_values(hooks),
         {:ok, ext} <- ext_names(entry),
         {:ok, caps} <- capabilities(entry) do
      {:ok, %{"hooks" => hooks, "ext_functions" => ext, "capabilities" => caps}}
    end
  end

  # option values get the JS manifest's checks (auth, cors, rate_limit, fail_mode, ranges)
  defp check_values(hooks) do
    case Manifest.check(%{"hooks" => js_hooks(hooks)}) do
      {:ok, _, _, _} -> :ok
      {:error, [d | _]} -> {:error, "hooks/0: " <> d["message"] <> hook_suffix(d)}
    end
  end

  defp hook_suffix(%{"hook" => h}), do: " (#{h})"
  defp hook_suffix(_), do: ""

  @doc "The manifest hooks of an Elixir version in the JS manifest's option names (`Ket.Scripts.Manifest`)."
  def js_hooks(hooks),
    do: for(%{"id" => id, "options" => o} <- hooks, do: %{"id" => id, "options" => js_options(o)})

  @js_names %{
    "timeout_ms" => "timeoutMs",
    "fail_mode" => "onError",
    "ttl_ms" => "ttlMs",
    "rate_limit" => "rateLimit"
  }

  @doc false
  # `decide` is not a JS option: JS derives it from the ai capability
  def js_options(o),
    do: for({k, v} <- o, k != "decide", into: %{}, do: {Map.get(@js_names, k, k), js_value(k, v)})

  defp js_value("cors", %{} = c), do: rename(c, %{"max_age" => "maxAge"})

  # 05 §11.4.1: `provider: %{label: "Acme", config_schema: %{...}}` on `messaging.provider.send:<slug>`
  defp js_value("provider", %{} = p), do: rename(p, %{"config_schema" => "configSchema"})

  defp js_value("rate_limit", %{} = r),
    do: rename(r, %{"per_second" => "perSecond", "rate" => "perSecond"})

  defp js_value(_, v), do: v

  defp rename(m, names), do: Map.new(m, fn {k, v} -> {Map.get(names, k, k), v} end)

  defp hooks(entry) do
    case entry.hooks() do
      list when is_list(list) -> Enum.reduce_while(list, {:ok, []}, &add_hook/2)
      _ -> {:error, "hooks/0 must return a list of {hook_id, opts}"}
    end
  end

  defp add_hook(item, {:ok, acc}) do
    case hook(item, acc) do
      {:ok, h} -> {:cont, {:ok, acc ++ [h]}}
      {:error, _} = e -> {:halt, e}
    end
  end

  defp hook({id, opts}, acc) when is_binary(id) and is_list(opts) do
    with {:ok, parsed} <- parse(id),
         :ok <- unique(id, acc),
         :ok <- options(id, parsed, opts),
         {:ok, options} <- json(Map.new(opts, fn {k, v} -> {Atom.to_string(k), v} end), id) do
      {:ok, %{"id" => id, "options" => options}}
    end
  end

  defp hook(other, _acc), do: {:error, "hooks/0: #{brief(other)} is not {hook_id, opts}"}

  defp parse(id) do
    case HookCatalog.parse_id(id) do
      {:ok, parsed} -> {:ok, parsed}
      {:error, e} -> {:error, "hooks/0: " <> e.message}
    end
  end

  defp unique(id, acc) do
    if Enum.any?(acc, &(&1["id"] == id)),
      do: {:error, "hooks/0: #{id} is listed twice"},
      else: :ok
  end

  defp options(id, parsed, opts) do
    cond do
      not Keyword.keyword?(opts) ->
        {:error, "hooks/0: options of #{id} must be a keyword list"}

      bad = Enum.find(Keyword.keys(opts), &(&1 not in @hook_opts)) ->
        {:error, "hooks/0: unknown option #{bad} for #{id}"}

      opts[:durable] == true and parsed.variant != :background ->
        {:error, "hooks/0: durable is only for .background hooks (#{id})"}

      true ->
        numbers(id, opts)
    end
  end

  defp numbers(id, opts) do
    cond do
      not valid_number?(opts[:priority], &is_integer/1) ->
        {:error, "hooks/0: priority of #{id} must be an integer"}

      not valid_number?(opts[:timeout_ms], &(is_integer(&1) and &1 > 0)) ->
        {:error, "hooks/0: timeout_ms of #{id} must be a positive integer"}

      not valid_number?(opts[:sample], &(is_number(&1) and &1 >= 0 and &1 <= 1)) ->
        {:error, "hooks/0: sample of #{id} must be between 0 and 1"}

      true ->
        :ok
    end
  end

  defp valid_number?(nil, _check), do: true
  defp valid_number?(v, check), do: check.(v)

  defp ext_names(entry) do
    if function_exported?(entry, :ext_functions, 0),
      do: check_ext(entry.ext_functions()),
      else: {:ok, []}
  end

  defp check_ext(list) when is_list(list) do
    names = for {name, fun} <- list, is_binary(name), is_function(fun, 1), do: name

    cond do
      length(names) != length(list) ->
        {:error, "ext_functions/0 must return [{name, fn args -> ... end}]"}

      bad = Enum.find(names, &(not Regex.match?(@ext_name, &1))) ->
        {:error, "ext_functions/0: invalid name #{inspect(bad)}"}

      length(Enum.uniq(names)) != length(names) ->
        {:error, "ext_functions/0: duplicate names"}

      true ->
        {:ok, names}
    end
  end

  defp check_ext(_), do: {:error, "ext_functions/0 must return a list"}

  defp capabilities(entry) do
    if function_exported?(entry, :capabilities, 0),
      do: check_caps(entry.capabilities()),
      else: {:ok, []}
  end

  defp check_caps(caps) when is_list(caps) do
    if Enum.all?(caps, &(is_binary(&1) and capability?(&1))),
      do: {:ok, Enum.uniq(caps)},
      else: {:error, "capabilities/0 must list permissions such as kv:read"}
  end

  # the JS capability map (03 §9.4) works too, so a version can name connectors as a deployment grants them
  defp check_caps(%{} = caps), do: Capabilities.validate(caps)
  defp check_caps("all"), do: Capabilities.validate("all")
  defp check_caps(_), do: {:error, "capabilities/0 must return a list or a capability map"}

  # a permission, or a capability a bridge op asks for (kv:read, ...)
  defp capability?(cap), do: Ket.Authz.valid?(cap) or cap in Catalog.capabilities()

  defp json(map, id) do
    case Jason.encode(map) do
      {:ok, enc} -> {:ok, Jason.decode!(enc)}
      {:error, _} -> {:error, "hooks/0: options of #{id} must be JSON values"}
    end
  end

  # --- diagnostics -------------------------------------------------------------------------------------------

  defp diagnostic(d, layout) do
    {line, col} =
      case d[:position] do
        {l, c} -> {l, c}
        l when is_integer(l) -> {l, nil}
        _ -> {nil, nil}
      end

    {file, line} = locate(line, layout)

    %{
      "severity" => Atom.to_string(d.severity),
      "message" => d.message |> to_string() |> String.slice(0, 2_000),
      "file" => file,
      "line" => line,
      "column" => col
    }
  end

  defp exception(e, layout) do
    {file, line} =
      case e do
        %{line: l} -> locate(l, layout)
        _ -> {nil, nil}
      end

    %{
      diag("error", Exception.message(e) |> String.slice(0, 2_000))
      | "file" => file,
        "line" => line
    }
  end

  defp diag(severity, message),
    do: %{
      "severity" => severity,
      "message" => message,
      "file" => nil,
      "line" => nil,
      "column" => nil
    }

  defp brief(term), do: inspect(term, limit: 5, printable_limit: 100)
end
