defmodule Ket.Scripts.ElixirHooks.Plugins do
  @moduledoc false
  # Compiled plugins (03 §13): OTP apps in `KET_PLUGINS_DIR`, one directory each (`<dir>/<app>[-<vsn>]/ebin`), built
  # against the release's OTP/Elixir. The `.app` file's env carries `ket_plugin_api: 1` (the version of the
  # `Ket.Hooks` contract it was built for) and optionally `ket_hooks: Module` (the module implementing `Ket.Hooks`;
  # otherwise the first module of the app declaring the behaviour). Loading is `:code.add_patha/1` +
  # `Application.load/1` + `Code.ensure_loaded/1`; NIFs and Hex deps ship inside the app or as sibling apps: an app
  # without `ket_plugin_api` is a library (`status: "library"`), loaded onto the code path with no hook checks.
  alias Ket.Scripts.ElixirHooks.{Build, Loader}

  @api 1

  @doc "The plugin contract version this release accepts in `.app` env `ket_plugin_api`."
  def api, do: @api

  @doc "Loads every plugin under `dir`: one report per app directory (`status` loaded | library | error)."
  def scan(dir) do
    case File.ls(dir) do
      {:ok, names} ->
        for name <- Enum.sort(names),
            ebin = Path.join([dir, name, "ebin"]),
            File.dir?(ebin),
            do: load(ebin)

      {:error, reason} ->
        [
          %{
            status: "error",
            key: nil,
            app: nil,
            path: dir,
            error: "cannot read #{dir}: #{reason}"
          }
        ]
    end
  end

  defp load(ebin) do
    base = %{
      status: "error",
      key: nil,
      app: nil,
      vsn: nil,
      path: ebin,
      hooks: [],
      ext_functions: []
    }

    case app_file(ebin) do
      {:ok, app, props} ->
        base = %{
          base
          | app: Atom.to_string(app),
            key: "plugin:#{app}",
            vsn: to_string(props[:vsn])
        }

        load(ebin, app, props, base)

      {:error, msg} ->
        Map.put(base, :error, msg)
    end
  end

  defp load(ebin, app, props, base) do
    if get_in(props, [:env, :ket_plugin_api]) == nil,
      do: library(ebin, app, props, base),
      else: plugin(ebin, app, props, base)
  end

  # a dependency of a plugin (a Hex package compiled next to it): code path only
  defp library(ebin, app, props, base) do
    with true <- :code.add_patha(String.to_charlist(ebin)),
         :ok <- app_load(app),
         :ok <- ensure_loaded(props[:modules] || []) do
      Map.merge(base, %{status: "library", key: nil, error: nil, modules: props[:modules] || []})
    else
      other ->
        cleanup(ebin, app)
        Map.put(base, :error, message(other))
    end
  rescue
    e ->
      cleanup(ebin, app)
      Map.put(base, :error, Exception.message(e))
  end

  defp plugin(ebin, app, props, base) do
    modules = props[:modules] || []

    with :ok <- check_api(props),
         true <- :code.add_patha(String.to_charlist(ebin)),
         :ok <- app_load(app),
         :ok <- ensure_loaded(modules),
         {:ok, mod} <- hooks_module(props, modules),
         {:ok, manifest} <- Build.manifest(mod) do
      entry = %{
        key: base.key,
        kind: :plugin,
        module: mod,
        modules: modules,
        ext: Loader.ext(mod),
        manifest: manifest,
        sha256: nil,
        app: base.app,
        loaded_at: DateTime.utc_now()
      }

      Map.merge(base, %{
        status: "loaded",
        error: nil,
        hooks: manifest["hooks"],
        ext_functions: manifest["ext_functions"],
        entry: entry
      })
    else
      other ->
        cleanup(ebin, app)
        Map.put(base, :error, message(other))
    end
  rescue
    e ->
      cleanup(ebin, app)
      Map.put(base, :error, Exception.message(e))
  end

  defp message({:error, msg}) when is_binary(msg), do: msg
  defp message(other), do: inspect(other, limit: 5)

  # the .app file of an operator-installed plugin (trusted, R-1)
  # sobelow_skip ["DOS.Consult"]
  defp app_file(ebin) do
    case Path.wildcard(Path.join(ebin, "*.app")) do
      [file] ->
        case :file.consult(String.to_charlist(file)) do
          {:ok, [{:application, app, props}]} when is_atom(app) and is_list(props) ->
            {:ok, app, props}

          _ ->
            {:error, "#{Path.basename(file)} is not an application resource file"}
        end

      [] ->
        {:error, "no .app file in #{ebin}"}

      _ ->
        {:error, "more than one .app file in #{ebin}"}
    end
  end

  defp check_api(props) do
    case get_in(props, [:env, :ket_plugin_api]) do
      @api -> :ok
      nil -> {:error, "the .app env has no ket_plugin_api key (expected #{@api})"}
      v -> {:error, "ket_plugin_api #{inspect(v)} is not supported (this release: #{@api})"}
    end
  end

  defp app_load(app) do
    case Application.load(app) do
      :ok -> :ok
      {:error, {:already_loaded, ^app}} -> :ok
      {:error, reason} -> {:error, "Application.load: #{inspect(reason, limit: 5)}"}
    end
  end

  defp ensure_loaded(modules) do
    # old code of an earlier reload still pending its soft purge would block loading the new file
    for m <- modules, :erlang.check_old_code(m), do: :code.purge(m)

    case Enum.find(modules, &(not match?({:module, _}, Code.ensure_loaded(&1)))) do
      nil -> :ok
      m -> {:error, "module #{inspect(m)} does not load"}
    end
  end

  defp hooks_module(props, modules) do
    mod =
      get_in(props, [:env, :ket_hooks]) ||
        Enum.find(modules, fn m ->
          Ket.Hooks in List.flatten(Keyword.get_values(m.module_info(:attributes), :behaviour))
        end)

    cond do
      mod == nil ->
        {:error, "no module implements Ket.Hooks (set ket_hooks in the .app env)"}

      not (function_exported?(mod, :hooks, 0) and function_exported?(mod, :handle, 3)) ->
        {:error, "#{inspect(mod)} must define hooks/0 and handle/3"}

      true ->
        {:ok, mod}
    end
  end

  @doc "Takes a loaded plugin's app and code path out of the VM (the loader deletes and purges its modules)."
  def unload(%{app: app, path: ebin}), do: cleanup(ebin, String.to_existing_atom(app))

  defp cleanup(ebin, app) do
    Application.unload(app)
    :code.del_path(String.to_charlist(ebin))
    :ok
  rescue
    _ -> :ok
  end
end
