defmodule Ket.Scripts.Dispatch.Registry do
  @moduledoc false
  # The compiled handler registry of each env (03 §6.3 step 1): one row `{{:scripts, env_id}, version, compiled}`
  # in `:ket_scripts_cfg`, the `:ket_cfg` snapshot convention (01 §5.5), with
  # `compiled = %{project_id, org_id, hooks: %{hook_id => {family_id, variant, [handler]}}, events: MapSet,
  # routing: %{hook_id => {family_id, variant, %{slug => %{flags: [key], branches: %{branch => handler | :none}}}}}}`
  # (branch routing, 03 §21.7, `Ket.Scripts.BranchRouting`; a hook only branch deployments handle is there alone).
  # One row per env, so `install/2` is a single atomic insert and a dispatch reads one consistent version.
  #
  # Every node holds the table (this GenServer is started per node by `Ket.Application`): edge and API nodes read
  # handlers (`/c/v1/compute`, `/c/v1/fn`, ingest's `subscribed?/2`) and forward the invocation to a scripts node.
  # `install/2` applies locally and broadcasts on PubSub `scripts:registry`; a node keeps the newer version of two.
  # A starting node asks the others for their rows (`:sync`), so a restarted node catches up without a deploy.
  # shortcut: the env row is copied per lookup; split it per hook if registries grow large.
  #
  # A second row per env, `{{:durable_events, env_id}, version, MapSet, any?}`, holds the event names with a durable
  # `events.trigger.background:<name>` handler: the hook WAL consumer checks it per WAL record (03 §10.1) without
  # copying the registry, and `durable_any?/0` lets it skip reading the WAL while no env has one.
  #
  # With `load: true` (an app DB is configured) the process reloads every env with a live deployment at boot
  # (`Ket.Scripts.Deployments.live_envs/0`, retried until the DB answers); `ready?/0` is false until then, so the
  # hook WAL consumer holds its checkpoint instead of skipping records whose env has not loaded yet.
  use GenServer

  require Logger

  alias Ket.Scripts.{Deployments, Dispatch, EventHooks, HookCatalog}

  @table :ket_scripts_cfg
  @topic "scripts:registry"

  def start_link(opts \\ []), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @doc false
  # every env's registry is on this node (the boot load finished, or there is none)
  def ready?, do: :persistent_term.get({__MODULE__, :ready}, true)

  @doc false
  def set_ready(ready) when is_boolean(ready) do
    if ready?() != ready, do: :persistent_term.put({__MODULE__, :ready}, ready)
    :ok
  end

  @doc false
  # installs every env with a live deployment from the app DB, then marks the registry ready
  def boot_load(attempt \\ 0) do
    for env_id <- Deployments.live_envs() do
      case Dispatch.reload(env_id) do
        {:ok, _} ->
          :ok

        {:error, e} ->
          Logger.error(
            "ket scripts: the registry of #{env_id} did not load at boot: #{e.message}"
          )
      end
    end

    set_ready(true)
  rescue
    e ->
      # the app DB may still be migrating: back off and retry (at most every 30 s)
      if attempt == 0,
        do:
          Logger.warning(
            "ket scripts: the hook registry waits for the app DB: #{Exception.message(e)}"
          )

      Process.sleep(min(1_000 * (attempt + 1), 30_000))
      boot_load(attempt + 1)
  end

  @doc false
  def topic, do: @topic

  # the table without its process (tests that start only `Ket.Scripts.Dispatch`); every node also keeps the
  # anonymous-event dedupe table of `Ket.Scripts.EventHooks` (ingest's receiving edge node)
  def create do
    if :ets.whereis(@table) == :undefined,
      do: :ets.new(@table, [:set, :public, :named_table, read_concurrency: true])

    EventHooks.create_tables()
  end

  def install(env_id, %{version: v, project_id: p, org_id: o, hooks: hooks} = registry)
      when is_binary(env_id) and is_binary(p) and is_binary(o) and is_map(hooks) and
             is_integer(v) do
    parsed = for {id, [_ | _] = hs} <- hooks, do: {id, hs, HookCatalog.parse_id(id)}

    case Enum.find(parsed, &match?({_, _, {:error, _}}, &1)) do
      {_, _, error} -> error
      nil -> install_parsed(env_id, v, p, o, parsed, routing(registry))
    end
  end

  def install(_env_id, _registry),
    do:
      {:error,
       Ket.Error.new(:invalid_input, "a registry needs version, project_id, org_id and hooks")}

  defp routing(registry) do
    for {id, per_slug} <- Map.get(registry, :routing) || %{},
        map_size(per_slug) > 0,
        {:ok, x} <- [HookCatalog.parse_id(id)],
        into: %{},
        do: {id, {x.family, x.variant, per_slug}}
  end

  defp install_parsed(env_id, v, p, o, parsed, routing) do
    compiled = %{
      project_id: p,
      org_id: o,
      # 03 §6.2 rule 1: priority ascending, then script slug
      hooks:
        Map.new(parsed, fn {id, hs, {:ok, x}} ->
          {id, {x.family, x.variant, Enum.sort_by(hs, &{Map.get(&1, :priority, 0), &1.script})}}
        end),
      events:
        MapSet.new(
          for({_, _, {:ok, %{family: "events.trigger", key: k}}} <- parsed, do: k) ++
            for(
              {id, {"events.trigger", _, _}} <- routing,
              {:ok, %{key: k}} <- [HookCatalog.parse_id(id)],
              do: k
            )
        ),
      routing: routing
    }

    put(env_id, v, compiled)
    broadcast({:scripts_registry, env_id, v, compiled})
    :ok
  end

  # the newer of two versions wins (an equal one replaces: a re-install of the same version is a reload)
  defp put(env_id, v, compiled) do
    durable = durable_names(compiled.hooks)
    put_row({:scripts, env_id}, v, [compiled])
    put_row({:durable_events, env_id}, v, [durable, MapSet.size(durable) > 0])
  rescue
    ArgumentError -> :ok
  end

  defp put_row(key, v, rest) do
    row = List.to_tuple([key, v | rest])

    unless :ets.insert_new(@table, row) do
      pattern = List.to_tuple([key, :"$1" | Enum.map(rest, fn _ -> :_ end)])
      replace = List.to_tuple([{:const, key}, v | Enum.map(rest, &{:const, &1})])
      :ets.select_replace(@table, [{pattern, [{:"=<", :"$1", v}], [{replace}]}])
    end

    :ok
  end

  defp durable_names(hooks) do
    for {"events.trigger.background:" <> name, {_, _, hs}} <- hooks,
        Enum.any?(hs, &(&1[:durable] == true)),
        into: MapSet.new(),
        do: name
  end

  # the event names of `env_id` with a durable event hook, nil when none
  def durable_events(env_id) do
    case :ets.lookup(@table, {:durable_events, env_id}) do
      [{_, _, names, true}] -> names
      _ -> nil
    end
  rescue
    ArgumentError -> nil
  end

  def durable_any? do
    :ets.select_count(@table, [{{{:durable_events, :_}, :_, :_, true}, [], [true]}]) > 0
  rescue
    ArgumentError -> false
  end

  @doc false
  # forgets the env's row on every node (its source has no registry); a later install of any version applies.
  # shortcut: a starting node's sync answered by a node that has not seen the clear yet brings the row back,
  # upgrade to a tombstone version if that matters once #52 deploys
  def clear(env_id) do
    delete(env_id)
    broadcast({:scripts_registry_clear, env_id})
    :ok
  end

  defp delete(env_id) do
    :ets.delete(@table, {:scripts, env_id})
    :ets.delete(@table, {:durable_events, env_id})
  rescue
    ArgumentError -> true
  end

  # from this node's registry process: the caller already wrote the local table, and the registry re-applying the
  # message later would briefly undo a clear or install that followed it
  defp broadcast(msg) do
    if Process.whereis(Ket.PubSub),
      do:
        Phoenix.PubSub.broadcast_from(
          Ket.PubSub,
          Process.whereis(__MODULE__) || self(),
          @topic,
          msg
        )
  end

  @doc false
  # `{version, compiled}` of an env, or nil
  def entry(env_id) do
    case :ets.lookup(@table, {:scripts, env_id}) do
      [{_, v, compiled}] -> {v, compiled}
      [] -> nil
    end
  rescue
    ArgumentError -> nil
  end

  # the envs with an installed registry on this node
  def envs do
    :ets.select(@table, [{{{:scripts, :"$1"}, :_, :_}, [], [:"$1"]}])
  rescue
    ArgumentError -> []
  end

  # a hook only branch deployments handle has no env-set handlers: dispatch routes them (03 §21.7)
  def lookup(env_id, hook_id) do
    case read(env_id) do
      %{hooks: %{^hook_id => {family_id, variant, handlers}}} = env ->
        {family_id, variant, handlers, env}

      %{routing: %{^hook_id => {family_id, variant, _}}} = env ->
        {family_id, variant, [], env}

      _ ->
        nil
    end
  end

  # every handler the hook may run: the env set's, plus a branch handler of each script only branches have
  # (whether the hook has handlers and their options, e.g. a compute's TTL)
  def handlers(env_id, hook_id) do
    case lookup(env_id, hook_id) do
      {_, _, handlers, env} -> handlers ++ branch_only(env, hook_id, handlers)
      nil -> []
    end
  end

  defp branch_only(env, hook_id, handlers) do
    case env[:routing][hook_id] do
      {_, _, per_slug} ->
        slugs = MapSet.new(handlers, & &1.script)

        for {slug, e} <- per_slug,
            not MapSet.member?(slugs, slug),
            h <- first_branch(e.branches),
            do: h

      nil ->
        []
    end
  end

  # the first live branch handler (by branch name), as a 0..1 list
  defp first_branch(branches), do: Enum.take(for({_, %{} = h} <- Enum.sort(branches), do: h), 1)

  @doc false
  # every branch handler of the hook (durable retries find their deployment among them)
  def branch_handlers(env, hook_id) do
    case env[:routing][hook_id] do
      {_, _, per_slug} -> for {_, e} <- per_slug, {_, %{} = h} <- e.branches, do: h
      nil -> []
    end
  end

  # [{hook_id, handler}] of the sync `http.route` hooks that `script` handles
  def routes(env_id, script) do
    case read(env_id) do
      %{hooks: hooks} = env ->
        own =
          for {"http.route:" <> _ = id, {_, :sync, hs}} <- hooks,
              h <- hs,
              h.script == script,
              do: {id, h}

        # routes only a branch of the script has (dispatch routes the request by its flags)
        ids = MapSet.new(own, &elem(&1, 0))

        branch =
          for {"http.route:" <> _ = id, {_, :sync, per_slug}} <- env[:routing] || %{},
              not MapSet.member?(ids, id),
              %{branches: bs} <- [per_slug[script]],
              h <- first_branch(bs),
              do: {id, h}

        own ++ branch

      nil ->
        []
    end
  end

  def subscribed?(env_id, name) do
    case read(env_id) do
      %{events: events} -> MapSet.member?(events, name)
      nil -> false
    end
  end

  defp read(env_id) do
    case entry(env_id) do
      {_, compiled} -> compiled
      nil -> nil
    end
  end

  @impl true
  def init(opts) do
    create()

    if opts[:load] do
      set_ready(false)
      {:ok, _} = Task.start_link(fn -> boot_load() end)
    else
      set_ready(true)
    end

    Phoenix.PubSub.subscribe(Ket.PubSub, @topic)

    # a peer that connects after this boot never saw the broadcast below: ask it directly on nodeup
    _ = :net_kernel.monitor_nodes(true)
    broadcast({:scripts_registry_sync, self()})
    {:ok, nil}
  end

  @impl true
  def handle_info({:nodeup, node}, st) do
    send({__MODULE__, node}, {:scripts_registry_sync, self()})
    {:noreply, st}
  end

  def handle_info({:scripts_registry, env_id, v, compiled}, st) do
    put(env_id, v, compiled)
    {:noreply, st}
  end

  def handle_info({:scripts_registry_clear, env_id}, st) do
    delete(env_id)
    {:noreply, st}
  end

  def handle_info({:scripts_registry_sync, from}, st) do
    for {{:scripts, env_id}, v, compiled} <- :ets.tab2list(@table),
        do: send(from, {:scripts_registry, env_id, v, compiled})

    {:noreply, st}
  end

  def handle_info(_, st), do: {:noreply, st}
end
