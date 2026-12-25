# KET_TEST_DB=postgres|libsql (default libsql) picks the app DB adapter for the whole suite.
{url, repo_opts} =
  case System.get_env("KET_TEST_DB", "libsql") do
    "postgres" ->
      host = System.get_env("KET_DEPS_HOST", "127.0.0.1")
      db = System.get_env("KET_TEST_PG_DB", "ket_test")

      # shared-sandbox tests queue many writers on one connection, and an async test waits for another's uncommitted
      # row with the same unique value (the org `acme`): do not drop them when the machine is loaded. ExUnit's timeout
      # is the one that ends a test.
      {"postgres://ket:ket@#{host}:15432/#{db}",
       pool: Ecto.Adapters.SQL.Sandbox,
       queue_target: 5_000,
       queue_interval: 10_000,
       timeout: 120_000,
       ownership_timeout: :infinity}

    "libsql" ->
      dir = Path.join(Mix.Project.build_path(), "repo_test")
      File.rm_rf!(dir)
      File.mkdir_p!(dir)
      # no sandbox, see Ket.RepoCase
      {"file:" <> Path.join(dir, "app.db"), []}

    other ->
      raise "KET_TEST_DB must be postgres or libsql, got #{inspect(other)}"
  end

# Fresh schema every run: real migrations plus the test-only fixture migration.
{repo, opts} = Ket.Repo.config(url)

if repo == Ket.Repo.PG do
  repo.__adapter__().storage_down(opts)
  :ok = repo.__adapter__().storage_up(opts)
end

Ket.IngestWALMemory.init()

{:ok, _} = Ket.Repo.start_link([url: url] ++ repo_opts)

Ecto.Migrator.run(repo, [Ecto.Migrator.migrations_path(repo), "test/support/migrations"], :up,
  all: true,
  log: false
)

if repo == Ket.Repo.PG, do: Ecto.Adapters.SQL.Sandbox.mode(repo, :manual)

ExUnit.start(
  # IPv6 distribution cases (27 §12) need an IPv6 loopback;
  # the real KRM agent (26 §20): KET_TEST_KRM_BIN or a `cargo build` in packages/krm
  exclude:
    [:ch_cluster, :ch_s3, :ch_spike] ++
      if(System.get_env("KET_TEST_TURSO_URL"), do: [], else: [:turso]) ++
      if(System.find_executable(System.get_env("KET_WORKERD_BIN", "workerd")),
        do: [],
        else: [:workerd]
      ) ++
      if(System.get_env("KET_TEST_CGROUP") == "1", do: [], else: [:cgroup]) ++
      if(System.find_executable(System.get_env("KET_ESBUILD_BIN", "esbuild")),
        do: [],
        else: [:esbuild]
      ) ++
      if(System.find_executable("git"), do: [], else: [:git_interop]) ++
      if(
        match?({:ok, ifs} when is_list(ifs), :inet.getifaddrs()) and
          Enum.any?(elem(:inet.getifaddrs(), 1), fn {_, f} ->
            {:addr, {0, 0, 0, 0, 0, 0, 0, 1}} in f
          end),
        do: [],
        else: [:ipv6]
      ) ++
      if(System.find_executable("escript"), do: [], else: [:escript]) ++
      if(
        File.regular?(
          System.get_env("KET_TEST_KRM_BIN") ||
            Path.expand("../../packages/krm/target/debug/krm", __DIR__)
        ),
        do: [],
        else: [:krm_binary]
      ) ++
      if(System.find_executable(System.get_env("KET_NODE_BIN", "node")), do: [], else: [:node])
)
