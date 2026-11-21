defmodule Ket.Health do
  @moduledoc """
  Readiness checks behind `/_health/ready` (01 §12). Live is just "the BEAM answers".

  Ready = boot migrations done, every role subtree up, app DB reachable, key snapshot loaded and fresh
  (`Ket.Keys.Cache.check/1`), ClickHouse reachable (each only when configured) and, on a `scripts` node, at least one
  ready workerd process (`Ket.Scripts.Runtime.check/0`). On an `edge` node the WAL must be writable (01 §12): the log is
  running and not shedding (`Ket.Ingest.WAL.pressure/0`).
  """
  use Boundary, deps: [Ket.Boot, Ket.Keys, Ket.Repo, Ket.CH, Ket.Scripts, Ket.Ingest], exports: []

  alias Ket.Ingest.WAL
  alias Ket.Keys.Cache
  alias Ket.Scripts.Runtime

  @timeout 2_000

  @doc "Named check functions for this node; each returns `:ok` or `{:error, reason}`."
  @spec checks() :: [{atom, (-> :ok | {:error, term})}]
  def checks do
    boot = Application.get_env(:ket, :boot, [])

    [
      migrations: fn -> if Ket.Boot.migrated?(), do: :ok, else: {:error, :pending} end,
      roles: &roles/0
    ] ++
      if(boot[:app_db_url], do: [app_db: &app_db/0, keys: &Cache.check/0], else: []) ++
      if(boot[:ch_url], do: [clickhouse: &clickhouse/0], else: []) ++
      if(:edge in Keyword.get(boot, :roles, []), do: [wal: &wal/0], else: []) ++
      if(:scripts in Keyword.get(boot, :roles, []) and Runtime.enabled?(),
        do: [workerd: &Runtime.check/0],
        else: []
      )
  end

  @doc "Runs the checks concurrently, each bounded to #{@timeout} ms. Returns `{ready?, %{name => :ok | :down}}`."
  @spec ready([{atom, (-> :ok | {:error, term})}]) :: {boolean, %{atom => :ok | :down}}
  def ready(checks \\ checks()) do
    results =
      checks
      |> Task.async_stream(fn {name, fun} -> {name, run(fun)} end,
        timeout: @timeout,
        on_timeout: :kill_task,
        zip_input_on_exit: true
      )
      |> Map.new(fn
        {:ok, {name, result}} -> {name, result}
        {:exit, {{name, _fun}, _reason}} -> {name, :down}
      end)

    {Enum.all?(results, &(elem(&1, 1) == :ok)), results}
  end

  defp run(fun) do
    if fun.() == :ok, do: :ok, else: :down
  rescue
    _ -> :down
  catch
    :exit, _ -> :down
  end

  defp roles do
    up? = fn {_id, pid, _type, _mods} -> is_pid(pid) end
    if Enum.all?(Supervisor.which_children(Ket.Supervisor), up?), do: :ok, else: {:error, :down}
  end

  defp app_db, do: with({:ok, _} <- Ket.Repo.query("SELECT 1"), do: :ok)

  defp wal, do: if(WAL.pressure() == :ok, do: :ok, else: {:error, :unwritable})

  defp clickhouse, do: with({:ok, _} <- Ch.query(Ket.CH.Read, "SELECT 1"), do: :ok)
end
