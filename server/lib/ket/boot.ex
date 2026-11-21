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
  def migrate(boot) do
    if boot[:auto_migrate] and :jobs in boot[:roles] do
      if boot[:app_db_url], do: Ecto.Migrator.run(Ket.Repo.impl(), :up, all: true)
      if boot[:ch_url], do: Ket.CH.migrate(boot[:ch_url], boot[:ch_cluster])
    end

    :persistent_term.put({__MODULE__, :migrated}, true)
    :ignore
  end

  @doc "True once boot migrations finished (or were not due on this node)."
  @spec migrated?() :: boolean
  def migrated?, do: :persistent_term.get({__MODULE__, :migrated}, false)
end
