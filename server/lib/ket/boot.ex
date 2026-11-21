defmodule Ket.Boot do
  @moduledoc """
  Boot wiring from the parsed `Ket.Config`: app DB repo, ClickHouse pools, then migrations (01 §10.3).

  Migrations run on nodes with the `jobs` role when `KET_AUTO_MIGRATE` is true, before the role
  subtrees start. A failed migration crashes boot. Ecto's migrator locks the app DB itself;
  `Ket.CH.Migrator` has no guard, so run `jobs` on one node at a time.
  """
  use Boundary, deps: [Ket.Repo, Ket.CH], exports: []

  @doc "Child specs, in start order: repo, migrations, CH pools."
  @spec child_specs(keyword) :: [Supervisor.child_spec() | {module, keyword}]
  def child_specs(boot) do
    repo =
      case boot[:app_db_url] do
        nil -> []
        url -> [{Ket.Repo, url: url, pool_size: boot[:app_db_pool_size]}]
      end

    ch =
      case boot[:ch_url] do
        nil -> []
        url -> Ket.CH.child_specs(Ket.CH.conn_opts(url))
      end

    # migrate before the CH pools: they connect eagerly and the database may not exist yet
    repo ++ [%{id: :migrate, start: {__MODULE__, :migrate, [boot]}, restart: :temporary}] ++ ch
  end

  @doc false
  # A start function that does its work and returns :ignore, so boot blocks until it is done.
  # Nodes that do not migrate never set the flag: `migrated?/1` then waits for the schema instead.
  def migrate(boot) do
    if migrating?(boot) do
      with_lock(fn -> run_migrations(boot) end)

      :persistent_term.put({__MODULE__, :migrated}, true)
    end

    :ignore
  end

  defp run_migrations(boot) do
    if boot[:app_db_url], do: Ecto.Migrator.run(Ket.Repo.impl(), :up, all: true)
    if boot[:ch_url], do: Ket.CH.migrate(boot[:ch_url], boot[:ch_cluster])
  end

  @doc false
  # One migrator at a time across the libcluster mesh (01 §10.3): libSQL's Ecto lock is a no-op and the
  # CH migrator has no guard. shortcut: nodes not connected to each other do not exclude one another
  # (they only share the CH database); upgrade to a lock row in CH if unclustered multi-node is supported.
  def with_lock(fun) do
    {:ok, result} =
      case :global.trans({{__MODULE__, :migrate}, self()}, fn -> {:ok, fun.()} end, [
             node() | Node.list()
           ]) do
        :aborted -> {:error, :lock_aborted}
        ok -> ok
      end

    result
  end

  defp migrating?(boot), do: boot[:auto_migrate] and :jobs in boot[:roles]

  @doc """
  True once this node's schema is current: its own boot migrations finished, or, on a node that does
  not migrate (no `jobs` role or `KET_AUTO_MIGRATE=false`), no app DB or CH migration is pending.
  Raises or returns false while the databases are unreachable; callers treat both as not ready.
  """
  @spec migrated?(keyword) :: boolean
  def migrated?(boot \\ Application.get_env(:ket, :boot, [])) do
    cond do
      :persistent_term.get({__MODULE__, :migrated}, false) -> true
      migrating?(boot) -> false
      pending?(boot) -> false
      true -> :persistent_term.put({__MODULE__, :migrated}, true) == :ok
    end
  end

  defp pending?(boot) do
    (boot[:app_db_url] != nil and
       Enum.any?(Ecto.Migrator.migrations(Ket.Repo.impl()), &(elem(&1, 0) == :down))) or
      (boot[:ch_url] != nil and Ket.CH.pending?(boot[:ch_url]))
  end
end
