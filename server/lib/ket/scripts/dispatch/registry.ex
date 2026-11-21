defmodule Ket.Scripts.Dispatch.Registry do
  @moduledoc false
  # The compiled handler registry of each env (03 §6.3 step 1): one row `{{:scripts, env_id}, version, compiled}`
  # in `:ket_scripts_cfg`, the `:ket_cfg` snapshot convention (01 §5.5), with
  # `compiled = %{project_id, org_id, hooks: %{hook_id => {family_id, variant, [handler]}}, events: MapSet}`.
  # One row per env, so `install/2` is a single atomic insert and a dispatch reads one consistent version.
  # shortcut: own table until `Ket.Cache` creates `:ket_cfg` on every node; the whole env row is copied per
  # lookup, split it per hook if registries grow large.
  alias Ket.Scripts.HookCatalog

  @table :ket_scripts_cfg

  def create, do: :ets.new(@table, [:set, :public, :named_table, read_concurrency: true])

  # whether this node runs the dispatcher (the scripts role)
  def running?, do: :ets.whereis(@table) != :undefined

  def install(env_id, %{version: v, project_id: p, org_id: o, hooks: hooks})
      when is_binary(env_id) and is_binary(p) and is_binary(o) and is_map(hooks) do
    parsed = for {id, [_ | _] = hs} <- hooks, do: {id, hs, HookCatalog.parse_id(id)}

    case Enum.find(parsed, &match?({_, _, {:error, _}}, &1)) do
      {_, _, error} ->
        error

      nil ->
        compiled = %{
          project_id: p,
          org_id: o,
          # 03 §6.2 rule 1: priority ascending, then script slug
          hooks:
            Map.new(parsed, fn {id, hs, {:ok, x}} ->
              {id,
               {x.family, x.variant, Enum.sort_by(hs, &{Map.get(&1, :priority, 0), &1.script})}}
            end),
          events:
            MapSet.new(for {_, _, {:ok, %{family: "events.trigger", key: k}}} <- parsed, do: k)
        }

        :ets.insert(@table, {{:scripts, env_id}, v, compiled})
        :ok
    end
  end

  def lookup(env_id, hook_id) do
    case read(env_id) do
      %{hooks: %{^hook_id => {family_id, variant, handlers}}} = env ->
        {family_id, variant, handlers, env}

      _ ->
        nil
    end
  end

  def handlers(env_id, hook_id) do
    case lookup(env_id, hook_id) do
      {_, _, handlers, _} -> handlers
      nil -> []
    end
  end

  # [{hook_id, handler}] of the sync `http.route` hooks that `script` handles
  def routes(env_id, script) do
    case read(env_id) do
      %{hooks: hooks} ->
        for {"http.route:" <> _ = id, {_, :sync, hs}} <- hooks,
            h <- hs,
            h.script == script,
            do: {id, h}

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
    case :ets.lookup(@table, {:scripts, env_id}) do
      [{_, _, compiled}] -> compiled
      [] -> nil
    end
  rescue
    # this node does not run the scripts role
    ArgumentError -> nil
  end
end
