defmodule Ket.Scripts.ElixirHooks.Loader do
  @moduledoc false
  # Loads and unloads Elixir hook code on this node (03 §13 Loading), one process per node so code loading is
  # serialized. ETS `:ket_elixir_hooks` `{key, entry}`, read without a process hop by the runner:
  #
  #   entry = %{key, kind: :version | :plugin, module, modules: [module], ext: %{name => fun/1},
  #             manifest, sha256, app, loaded_at}
  #
  # A version's key is its `scv_` id, a plugin's `plugin:<app>`. Unloading drops the row first (new invocations
  # are `script_unavailable`), then deletes each module (current -> old) and soft-purges it every 200 ms until no
  # process runs it any more (in-flight invocations finish on the code they started on), at the latest after
  # `@hard_purge_ms`, when `:code.purge/1` kills the stragglers. `unload/2` with `delay_ms` keeps the row that long
  # first (03 §13: 10 min after a version's last deployment ends); a load of the same key cancels the pending unload.
  use GenServer

  alias Ket.Error
  alias Ket.Scripts.ElixirHooks.{Build, Plugins}

  require Logger

  @table :ket_elixir_hooks
  @topic "scripts:elixir_hooks"
  @purge_tick_ms 200
  # the longest durable hook deadline (03 §10)
  @hard_purge_ms 15 * 60_000

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  def topic, do: @topic

  @doc "The entry of `key` on this node, or nil."
  def fetch(key) do
    case :ets.lookup(@table, key) do
      [{_, entry}] -> entry
      [] -> nil
    end
  rescue
    ArgumentError -> nil
  end

  @doc "Every entry loaded on this node."
  def entries do
    for {_, e} <- :ets.tab2list(@table), do: e
  rescue
    ArgumentError -> []
  end

  @doc "Loads `archive` (a version build) under `key`; replaces what `key` had."
  def load(key, archive, meta \\ %{}),
    do: GenServer.call(__MODULE__, {:load, key, archive, meta}, 30_000)

  @doc """
  The entry of `key`, loading the archive `fetch.()` returns when this node does not have it yet (a deployed
  version's first dispatch on a node). Never reloads a loaded key, so concurrent callers do not kill each other's
  in-flight code.
  """
  def ensure(key, fetch, meta \\ %{}) do
    case fetch(key) do
      nil -> GenServer.call(__MODULE__, {:ensure, key, fetch, meta}, 30_000)
      entry -> {:ok, entry}
    end
  end

  @doc """
  A temporary load for one dry run: `{:ok, false}` when `key` is loaded for good already, `{:ok, true}` when this
  call holds a temporary reference (pair it with `release_temp/1`). The code goes once the last temporary holder
  releases it, unless a regular `load/3` came in between.
  """
  def load_temp(key, fetch, meta \\ %{}),
    do: GenServer.call(__MODULE__, {:load_temp, key, fetch, meta}, 30_000)

  @doc "Drops a temporary reference of `load_temp/3`."
  def release_temp(key), do: GenServer.call(__MODULE__, {:release_temp, key})

  @doc "Unloads `key` now, or after `delay_ms`. `:ok` also when nothing was loaded."
  def unload(key, delay_ms \\ 0), do: GenServer.call(__MODULE__, {:unload, key, delay_ms})

  @doc "Unloads every plugin and loads `dir` again. Returns the plugin reports."
  def reload_plugins(dir), do: GenServer.call(__MODULE__, {:reload_plugins, dir}, 60_000)

  @doc "The plugin reports of the last (re)load on this node."
  def plugins, do: GenServer.call(__MODULE__, :plugins)

  @doc "Modules still waiting to be purged (unloaded, but some process ran their code)."
  def pending_purges, do: GenServer.call(__MODULE__, :pending)

  # --- server ------------------------------------------------------------------------------------------------

  @impl true
  def init(opts) do
    :ets.new(@table, [:named_table, :set, :protected, read_concurrency: true])
    if Process.whereis(Ket.PubSub), do: Phoenix.PubSub.subscribe(Ket.PubSub, @topic)

    st = %{timers: %{}, purging: %{}, plugins: [], fetch: opts[:fetch], temps: %{}}

    # plugins first: they need no app DB
    st =
      if opts[:enabled] != false and opts[:plugins_dir],
        do: %{st | plugins: elem(do_reload_plugins(opts[:plugins_dir], st), 0)},
        else: st

    {:ok, st}
  end

  @impl true
  def handle_call({:load, key, archive, meta}, _from, st) do
    st = st |> cancel_timer(key) |> forget_temp(key)

    case decode(archive) do
      {:ok, %{namespace: ns, modules: modules}} ->
        {reply, st} = install(key, ns, modules, meta, st)
        {:reply, reply, st}

      :error ->
        {:reply, {:error, Error.new(:invalid_input, "not an Elixir hook archive")}, st}
    end
  end

  def handle_call({:ensure, key, fetch, meta}, _from, st) do
    case fetch(key) do
      nil -> fetch_install(key, fetch, meta, st)
      entry -> {:reply, {:ok, entry}, st}
    end
  end

  def handle_call({:load_temp, key, fetch, meta}, _from, st) do
    cond do
      Map.has_key?(st.temps, key) ->
        {:reply, {:ok, true}, %{st | temps: Map.update!(st.temps, key, &(&1 + 1))}}

      fetch(key) != nil ->
        {:reply, {:ok, false}, st}

      true ->
        case fetch_install(key, fetch, meta, st) do
          {:reply, {:ok, _}, st} ->
            {:reply, {:ok, true}, %{st | temps: Map.put(st.temps, key, 1)}}

          other ->
            other
        end
    end
  end

  def handle_call({:release_temp, key}, _from, st) do
    case st.temps do
      %{^key => 1} -> {:reply, :ok, drop(forget_temp(st, key), key)}
      %{^key => n} -> {:reply, :ok, %{st | temps: Map.put(st.temps, key, n - 1)}}
      _ -> {:reply, :ok, st}
    end
  end

  def handle_call({:unload, key, 0}, _from, st),
    do: {:reply, :ok, drop(st |> cancel_timer(key) |> forget_temp(key), key)}

  def handle_call({:unload, key, delay}, _from, st) when is_integer(delay) and delay > 0 do
    st = st |> cancel_timer(key) |> forget_temp(key)
    ref = make_ref()
    Process.send_after(self(), {:delayed_unload, key, ref}, delay)
    {:reply, :ok, %{st | timers: Map.put(st.timers, key, ref)}}
  end

  def handle_call({:reload_plugins, dir}, _from, st) do
    st = Enum.reduce(st.plugins, st, fn p, acc -> drop_plugin(acc, p) end)
    {reports, st} = do_reload_plugins(dir, %{st | plugins: []})
    {:reply, reports, %{st | plugins: reports}}
  end

  def handle_call(:pending, _from, st), do: {:reply, Map.keys(st.purging), st}
  def handle_call(:plugins, _from, st), do: {:reply, st.plugins, st}

  @impl true
  def handle_info({:delayed_unload, key, ref}, st) do
    case st.timers do
      %{^key => ^ref} -> {:noreply, drop(%{st | timers: Map.delete(st.timers, key)}, key)}
      _ -> {:noreply, st}
    end
  end

  def handle_info(:purge_tick, st) do
    now = now_ms()

    purging =
      for {m, deadline} <- st.purging, reduce: %{} do
        acc ->
          cond do
            :code.soft_purge(m) ->
              acc

            now >= deadline ->
              Logger.warning("killing processes still running unloaded Elixir hook #{inspect(m)}")
              :code.purge(m)
              acc

            true ->
              Map.put(acc, m, deadline)
          end
      end

    if purging != %{}, do: Process.send_after(self(), :purge_tick, @purge_tick_ms)
    {:noreply, %{st | purging: purging}}
  end

  # cluster: another node changed what is loaded (Ket.Scripts.ElixirHooks broadcasts)
  def handle_info({:elixir_hooks, :load, key, ref, meta}, st) do
    st = st |> cancel_timer(key) |> forget_temp(key)

    with fetch when is_function(fetch, 1) <- st.fetch,
         {:ok, archive} <- fetch.(ref),
         {:ok, %{namespace: ns, modules: modules}} <- decode(archive) do
      {_, st} = install(key, ns, modules, meta, st)
      {:noreply, st}
    else
      other ->
        Logger.error(
          "could not load Elixir hook #{key} from storage: #{inspect(other, limit: 3)}"
        )

        {:noreply, st}
    end
  end

  def handle_info({:elixir_hooks, :unload, key, delay}, st) do
    {:reply, :ok, st} = handle_call({:unload, key, delay}, nil, st)
    {:noreply, st}
  end

  def handle_info({:elixir_hooks, :reload_plugins, dir}, st) do
    {:reply, _, st} = handle_call({:reload_plugins, dir}, nil, st)
    {:noreply, st}
  end

  def handle_info(_, st), do: {:noreply, st}

  # --- loading -----------------------------------------------------------------------------------------------

  # the archive is ours (written by Build, sha-checked by the caller): it may create atoms
  # the archive is ours (written by Build, sha256-checked by the caller) and names new modules, so :safe cannot apply
  # sobelow_skip ["Misc.BinToTerm"]
  defp decode(archive) when is_binary(archive) do
    case :erlang.binary_to_term(archive) do
      %{v: 1, namespace: ns, modules: [_ | _] = modules} when is_atom(ns) ->
        {:ok, %{namespace: ns, modules: modules}}

      _ ->
        :error
    end
  rescue
    ArgumentError -> :error
  end

  defp decode(_), do: :error

  # ns is the namespace of a verified archive
  # sobelow_skip ["DOS.ModuleConcat"]
  defp install(key, ns, modules, meta, st) do
    # a reload of the same key replaces its code: the old row's modules are the same names
    :ets.delete(@table, key)

    results =
      for {m, beam} <- modules do
        # a straggler of an earlier load still running old code is killed: the new code must load
        :code.purge(m)
        :code.load_binary(m, ~c"#{key}", beam)
      end

    entry_mod = Module.concat(ns, Hooks)

    with nil <- Enum.find(results, &match?({:error, _}, &1)),
         {:ok, manifest} <- manifest(entry_mod) do
      entry = %{
        key: key,
        kind: :version,
        module: entry_mod,
        modules: Enum.map(modules, &elem(&1, 0)),
        ext: ext(entry_mod),
        manifest: manifest,
        sha256: meta[:sha256],
        app: nil,
        loaded_at: DateTime.utc_now()
      }

      :ets.insert(@table, {key, entry})
      atoms()
      {{:ok, entry}, st}
    else
      {:error, reason} ->
        for {m, _} <- modules, do: Build.unload_module(m)
        {{:error, Error.new(:script_load_error, "could not load #{key}: #{brief(reason)}")}, st}
    end
  end

  defp manifest(entry_mod) do
    Build.manifest(entry_mod)
  rescue
    e -> {:error, Exception.message(e)}
  end

  @doc false
  def ext(mod) do
    if function_exported?(mod, :ext_functions, 0) do
      try do
        for {name, fun} <- mod.ext_functions(),
            is_binary(name),
            is_function(fun, 1),
            into: %{},
            do: {name, fun}
      rescue
        _ -> %{}
      end
    else
      %{}
    end
  end

  defp drop(st, key) do
    case fetch(key) do
      nil ->
        st

      entry ->
        :ets.delete(@table, key)
        purge(st, entry.modules)
    end
  end

  defp purge(st, modules) do
    deadline = now_ms() + @hard_purge_ms

    purging =
      Enum.reduce(modules, st.purging, fn m, acc ->
        # old code of an earlier load (superseded by a reload) goes first, so current -> old can happen
        if :erlang.check_old_code(m) and not :code.soft_purge(m), do: :code.purge(m)
        # current -> old; never loaded: nothing to delete
        :code.delete(m)
        if :code.soft_purge(m), do: Map.delete(acc, m), else: Map.put(acc, m, deadline)
      end)

    if purging != %{} and st.purging == %{},
      do: Process.send_after(self(), :purge_tick, @purge_tick_ms)

    %{st | purging: purging}
  end

  defp cancel_timer(st, key), do: %{st | timers: Map.delete(st.timers, key)}

  # a regular load or unload of `key` takes it over from the temporary holders: their release leaves it alone
  defp forget_temp(st, key), do: %{st | temps: Map.delete(st.temps, key)}

  defp fetch_install(key, fetch, meta, st) do
    with {:ok, archive} <- fetch.(),
         {:ok, %{namespace: ns, modules: modules}} <- decode(archive) do
      {reply, st} = install(key, ns, modules, meta, st)
      {:reply, reply, st}
    else
      {:error, %Error{}} = e -> {:reply, e, st}
      _ -> {:reply, {:error, Error.new(:invalid_input, "not an Elixir hook archive")}, st}
    end
  end

  # --- plugins -----------------------------------------------------------------------------------------------

  defp do_reload_plugins(dir, st) do
    reports = Plugins.scan(dir)

    reports =
      for r <- reports do
        case r do
          %{status: "loaded", entry: entry} ->
            :ets.insert(@table, {entry.key, entry})
            Map.delete(r, :entry)

          other ->
            other
        end
      end

    atoms()
    {reports, st}
  end

  defp drop_plugin(st, %{status: "loaded", key: key} = p) do
    st = drop(st, key)
    Plugins.unload(p)
    st
  end

  # a library's modules go too, so a reload picks up its new code
  defp drop_plugin(st, %{status: "library"} = p) do
    st = purge(st, Map.get(p, :modules, []))
    Plugins.unload(p)
    st
  end

  defp drop_plugin(st, _p), do: st

  # 03 §13 risk: every version adds atoms that are never reclaimed; warn at half the table
  defp atoms do
    count = :erlang.system_info(:atom_count)
    limit = :erlang.system_info(:atom_limit)

    :telemetry.execute(
      [:ket, :scripts, :elixir, :atoms],
      %{count: count, ratio: count / limit},
      %{}
    )

    if count * 2 >= limit,
      do:
        Logger.warning(
          "atom table #{count}/#{limit}: unload unused Elixir hook versions and restart"
        )
  end

  defp now_ms, do: System.monotonic_time(:millisecond)
  defp brief(term), do: if(is_binary(term), do: term, else: inspect(term, limit: 5))
end
