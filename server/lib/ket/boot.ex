defmodule Ket.Boot do
  @moduledoc """
  Boot wiring from the parsed `Ket.Config`: app DB repo, migrations, then the analytics backend's pools
  (`Ket.Analytics`, 01 §10.3).

  Migrations run on nodes with the `jobs` role when `KET_AUTO_MIGRATE` is true, before the role
  subtrees start. A failed migration crashes boot. `with_lock/1` serializes the migrators of all `jobs`
  nodes through the app DB, so no clustering is needed (Ecto's own lock is a no-op on libSQL and
  the analytics migrators have none).
  """
  use Boundary, deps: [Ket.Repo, Ket.Analytics, Ket.Config, Ket.Proxy], exports: []

  @doc "Child specs, in start order: repo, migrations, stored instance settings, analytics pools."
  @spec child_specs(keyword) :: [Supervisor.child_spec() | {module, keyword}]
  def child_specs(boot) do
    repo =
      case boot[:app_db_url] do
        nil -> []
        url -> [{Ket.Repo, url: url, pool_size: boot[:app_db_pool_size]}]
      end

    # every node with an app DB beats, so `ket migrate` can refuse while one runs (11 §10.3)
    heartbeat = if boot[:app_db_url], do: [Ket.Boot.Heartbeat], else: []

    # instance settings (Ket.Config.Instance) once the table exists, before every reader of `config :ket, :boot`
    settings =
      if boot[:app_db_url],
        do: [
          %{id: :instance_settings, start: {Ket.Config.Instance, :load, []}, restart: :temporary},
          # the stored preset ranges (12 §3.2) and the KET_INGEST_TRUSTED_PROXIES deprecation warning
          %{id: :proxy_ranges, start: {Ket.Proxy, :load, []}, restart: :temporary}
        ],
        else: []

    # migrate before the analytics pools: they connect eagerly and the database may not exist yet
    repo ++
      [%{id: :migrate, start: {__MODULE__, :migrate, [boot]}, restart: :temporary}] ++
      settings ++ heartbeat ++ Ket.Analytics.child_specs(boot)
  end

  @doc false
  # A start function that does its work and returns :ignore, so boot blocks until it is done.
  # Nodes that do not migrate never set the flag: `migrated?/1` then waits for the schema instead.
  def migrate(boot) do
    if migrating?(boot) do
      locked_migrations(boot)

      :persistent_term.put({__MODULE__, :migrated}, true)
    end

    :ignore
  end

  @doc """
  `ket schema up` (11 §9.1): the boot migrations (app DB, then the analytics backend) under the same lock, whatever the node's
  roles and `KET_AUTO_MIGRATE`. Needs `Ket.Repo` started when `boot` has an app DB URL.
  """
  @spec migrate_now(keyword) :: :ok
  def migrate_now(boot) do
    locked_migrations(boot)
    :ok
  end

  @doc """
  `ket schema status`: the pending versions per configured store, `[{:app_db | <analytics backend name>,
  {:ok, versions} | {:error, reason}}]`.
  """
  @spec pending(keyword) :: [{atom, {:ok, [integer]} | {:error, term}}]
  def pending(boot) do
    app =
      if boot[:app_db_url],
        do: [
          app_db: {:ok, for({:down, v, _} <- Ecto.Migrator.migrations(Ket.Repo.impl()), do: v)}
        ],
        else: []

    analytics =
      if Ket.Analytics.configured?(boot),
        do: [{Ket.Analytics.backend(boot).name(), Ket.Analytics.pending_versions(boot)}],
        else: []

    app ++ analytics
  end

  # no app DB: nothing shared to lock on
  defp locked_migrations(boot) do
    if boot[:app_db_url],
      do: with_lock(fn -> run_migrations(boot) end),
      else: run_migrations(boot)
  end

  defp run_migrations(boot) do
    if boot[:app_db_url], do: Ecto.Migrator.run(Ket.Repo.impl(), :up, all: true)

    if Ket.Analytics.configured?(boot), do: Ket.Analytics.migrate(boot)
  end

  @lock_key 7_243_001_001
  @lock_ttl_ms :timer.minutes(15)

  @doc false
  # One migrator at a time across all nodes sharing the app DB (01 §10.3), clustered or not.
  # Postgres: a session advisory lock on one checked-out connection (freed if the node dies).
  # libSQL: a row in `ket_boot_locks`, acquired by an atomic upsert that also steals an expired row.
  # shortcut: no heartbeat, a libSQL holder running past the 15 min TTL can be stolen from; add one if
  # migrations ever take that long.
  def with_lock(fun) do
    repo = Ket.Repo.impl()

    if Ket.Repo.dialect(repo) == :postgres do
      # no timeouts: the default 15 s closes the connection under a first boot on a slow host, or while another
      # node migrates
      repo.checkout(
        fn ->
          repo.query!("SELECT pg_advisory_lock($1)", [@lock_key], timeout: :infinity)

          try do
            fun.()
          after
            repo.query!("SELECT pg_advisory_unlock($1)", [@lock_key])
          end
        end,
        timeout: :infinity
      )
    else
      repo.query!(
        "CREATE TABLE IF NOT EXISTS ket_boot_locks (name TEXT PRIMARY KEY, owner TEXT NOT NULL, expires_at INTEGER NOT NULL)"
      )

      owner = Base.encode16(:crypto.strong_rand_bytes(8))
      acquire(repo, owner, 50)

      try do
        fun.()
      after
        repo.query!("DELETE FROM ket_boot_locks WHERE name = 'migrate' AND owner = ?", [owner])
      end
    end
  end

  defp acquire(repo, owner, wait_ms) do
    now = System.system_time(:millisecond)

    %{num_rows: n} =
      repo.query!(
        """
        INSERT INTO ket_boot_locks (name, owner, expires_at) VALUES ('migrate', ?1, ?2)
        ON CONFLICT (name) DO UPDATE SET owner = excluded.owner, expires_at = excluded.expires_at
        WHERE ket_boot_locks.expires_at < ?3
        """,
        [owner, now + @lock_ttl_ms, now]
      )

    if n == 0 do
      Process.sleep(wait_ms)
      acquire(repo, owner, min(wait_ms * 2, 1_000))
    end
  end

  @doc """
  Why the app DB behind `repo` is in use, or `nil`: a node heartbeat (`Ket.Boot.Heartbeat`) newer than `window_ms`, or
  a held migrate lock (`with_lock/1`). `ket migrate` refuses then (11 §10.3). `repo` is a repo module; the caller
  sets its dynamic repo first.
  """
  @spec in_use(module, non_neg_integer) :: String.t() | nil
  def in_use(repo, window_ms \\ 30_000) do
    now = System.system_time(:millisecond)
    pg? = Ket.Repo.dialect(repo) == :postgres

    sql =
      "SELECT count(*) FROM ket_node_heartbeats WHERE seen_at > " <> if(pg?, do: "$1", else: "?")

    cond do
      count(repo, sql, [now - window_ms]) > 0 ->
        "a Ket node heartbeated in the last #{div(window_ms, 1000)} s: stop every node first"

      lock_held?(repo, pg?, now) ->
        "a node holds the migrate lock (migrations are running)"

      true ->
        nil
    end
  end

  # the free lock is taken and given back in one statement, so it never stays held
  defp lock_held?(repo, true, _now) do
    sql =
      "SELECT CASE WHEN pg_try_advisory_lock($1) THEN NOT pg_advisory_unlock($1) ELSE true END"

    match?({:ok, %{rows: [[true]]}}, repo.query(sql, [@lock_key]))
  end

  defp lock_held?(repo, false, now),
    do: count(repo, "SELECT count(*) FROM ket_boot_locks WHERE expires_at > ?", [now]) > 0

  # a missing table (never booted) counts as none
  defp count(repo, sql, params) do
    case repo.query(sql, params) do
      {:ok, %{rows: [[n]]}} -> n
      {:error, _} -> 0
    end
  end

  defp migrating?(boot), do: boot[:auto_migrate] and :jobs in boot[:roles]

  @doc """
  True once this node's schema is current: its own boot migrations finished, or, on a node that does
  not migrate (no `jobs` role or `KET_AUTO_MIGRATE=false`), no app DB or analytics migration is pending.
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
      (Ket.Analytics.configured?(boot) and Ket.Analytics.pending?(boot))
  end
end
