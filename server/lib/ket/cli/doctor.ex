defmodule Ket.CLI.Doctor do
  @moduledoc """
  `ket doctor [--offline] [--json]` (11 §9.1, the 08 §6 preflight): checks the host and the configured stores and
  prints one line per check (✔ ok, ⚠ warn, ✖ error, ℹ info). Exit 1 when any check is an error.

  Host checks: the config parses (`Ket.Config.from_env/2`) and passes `Ket.Config.preflight/2`; the open-files
  limit (`/proc/self/limits`, warn below #{65_536}); free disk under `KET_DATA_DIR` and `KET_WAL_DIR` (error below
  1 GiB, warn below 5 GiB); cgroup v2 delegation for `KET_WORKERD_MODE=process` / `KET_SYMBOLIZER_MODE=process`;
  the esbuild, tsc and ket-symbolizer binaries. Online checks (skipped by `--offline`): the app DB answers
  `SELECT 1`; the analytics DB (ClickHouse, DuckDB, Doris) answers, with its version, cluster or file and clock skew against this host (warn above
  2 s, error above the ingest skew threshold); pending schema versions per store (`ket schema up` applies them).
  On Railway (#574, 27 §16 idea 13) the online checks add `Ket.Cluster.Doctor.railway/3`: detection, the cluster
  strategy, the private DNS answer, the other replicas reachable on the distribution port and epmd, cookie
  agreement and single-node backends. Off Railway they add nothing. `opts[:railway]` passes its test options.
  """

  alias Ket.CLI.Prompt
  alias Ket.Cluster.Doctor, as: ClusterDoctor
  alias Ket.Cluster.Railway, as: RailwayCluster

  @min_nofile 65_536
  @gib 1024 * 1024 * 1024

  @type check :: {String.t(), :ok | :warn | :error | :info, String.t()}

  @doc "Runs the checks and prints them; returns the exit code."
  @spec run([String.t()], keyword) :: non_neg_integer
  def run(args, opts) do
    {flags, _, _} = OptionParser.parse(args, strict: [offline: :boolean, json: :boolean])
    results = checks(opts[:boot], opts[:config_error], flags[:offline] == true, opts)

    if flags[:json],
      do:
        IO.puts(
          JSON.encode!(
            Enum.map(results, fn {n, s, d} ->
              %{check: n, status: s, detail: d, fix: if(s in [:warn, :error], do: fix(n))}
            end)
          )
        ),
      else: print(results, opts)

    if Enum.any?(results, &(elem(&1, 1) == :error)), do: 1, else: 0
  end

  defp print(results, opts) do
    Enum.each(results, fn {name, status, detail} ->
      line_opts = if status in [:warn, :error], do: Keyword.put(opts, :fix, fix(name)), else: opts
      Prompt.status(status, [name, ": ", detail], line_opts)
    end)

    errors = Enum.count(results, &(elem(&1, 1) == :error))
    warns = Enum.count(results, &(elem(&1, 1) == :warn))
    IO.puts("\n#{length(results)} checks, #{errors} errors, #{warns} warnings")
  end

  @doc "How to fix a check that warns or fails, by its name; nil when the detail already says it."
  @spec fix(String.t()) :: String.t() | nil
  def fix("config"),
    do:
      "correct the variable named here and run the doctor again; docs/hosting/configuration.md lists them"

  def fix("preflight"),
    do:
      "give Ket's user write access to the directory (in the image it is `ket`: `docker compose exec -u root ket chown -R ket <dir>`), or correct the variable"

  def fix("app DB"),
    do:
      "check KET_APP_DB_URL, its password, and that the database runs and is reachable from here (`docker compose ps`)"

  def fix("analytics DB"),
    do:
      "set KET_CH_URL (or KET_DORIS_URL), or KET_ANALYTICS_DB=duckdb to run without a database server"

  def fix(name) when name in ["ClickHouse", "Doris"],
    do:
      "check its URL, user and password (KET_CH_* or KET_DORIS_*), that it runs (`docker compose ps`), and that it " <>
        "is a supported version"

  def fix("DuckDB"),
    do:
      "check KET_DUCKDB_PATH: a file on a durable, writable volume that no other process has open"

  def fix("clock skew"),
    do: "turn on time synchronization on both hosts (`timedatectl set-ntp true`)"

  def fix("disk " <> var),
    do:
      "free disk space (`docker system df` shows what Docker holds), or move #{var} to a larger volume"

  def fix("schema " <> _),
    do: "run `ket schema up`, or restart Ket with KET_AUTO_MIGRATE=true"

  def fix("KET_" <> _ = var),
    do: "unset #{var} to use the program in the image, or point it at an executable file"

  def fix(_), do: nil

  @doc "Every check result for `boot` (nil when the config does not parse: `config_error` says why)."
  @spec checks(keyword | nil, String.t() | nil, boolean, keyword) :: [check]
  def checks(boot, config_error, offline?, opts \\ [])

  def checks(boot, config_error, _offline?, _opts)
      when config_error != nil or boot in [nil, []] do
    [{"config", :error, config_error || "no boot config"}]
  end

  def checks(boot, _config_error, offline?, opts) do
    host = [
      {"config", :ok, "parsed"},
      preflight(boot),
      nofile(read("/proc/self/limits")),
      disk("KET_DATA_DIR", boot[:data_dir]),
      disk("KET_WAL_DIR", boot[:wal_dir]),
      cgroups(boot, Keyword.get(opts, :cgroup_root, "/sys/fs/cgroup"), read("/proc/self/cgroup")),
      binary("KET_ESBUILD_BIN", boot[:esbuild_bin]),
      binary("KET_TSC_BIN", boot[:tsc_bin]),
      binary("KET_TAILWIND_BIN", boot[:tailwind_bin]),
      binary("KET_SYMBOLIZER_BIN", boot[:symbolizer_bin])
    ]

    if offline?,
      do: host ++ [{"online checks", :info, "skipped (--offline)"}],
      else: host ++ online(boot, opts)
  end

  defp online(boot, opts) do
    app =
      if boot[:app_db_url],
        do: [app_db(boot, opts)],
        else: [{"app DB", :warn, "KET_APP_DB_URL is not set"}]

    analytics =
      if Ket.Analytics.configured?(boot),
        do: analytics(boot),
        else: [{"analytics DB", :warn, "#{missing_var(boot)} is not set"}]

    app ++ analytics ++ schema(boot, app) ++ railway(boot, opts)
  end

  defp railway(boot, opts) do
    env = opts[:env] || System.get_env()

    if RailwayCluster.detected?(env),
      do: ClusterDoctor.railway(env, boot, opts[:railway] || []),
      else: []
  end

  defp preflight(boot) do
    case Ket.Config.preflight(boot, runtime?: true) do
      :ok -> {"preflight", :ok, "data directories writable, workerd found"}
      {:error, message} -> {"preflight", :error, message}
    end
  end

  # sobelow_skip ["Traversal.FileModule"]
  defp read(path) do
    case File.read(path) do
      {:ok, text} -> text
      _ -> nil
    end
  end

  @doc false
  # `/proc/self/limits` text: the open-files soft limit against @min_nofile
  @spec nofile(String.t() | nil) :: check
  def nofile(nil),
    do:
      {"open files", :info,
       "no /proc/self/limits on this OS: check `ulimit -n` (≥ #{@min_nofile})"}

  def nofile(text) do
    case Regex.run(~r/^Max open files\s+(\S+)\s+(\S+)/m, text) do
      [_, "unlimited", _] ->
        {"open files", :ok, "unlimited"}

      [_, soft, hard] ->
        n = String.to_integer(soft)

        if n >= @min_nofile,
          do: {"open files", :ok, "#{soft} (hard #{hard})"},
          else:
            {"open files", :warn,
             "soft limit #{soft} is below #{@min_nofile}: raise it (docker run --ulimit nofile=#{@min_nofile}:#{@min_nofile})"}

      _ ->
        {"open files", :info, "limit not found in /proc/self/limits"}
    end
  end

  defp disk(var, nil), do: {"disk #{var}", :info, "not set"}

  defp disk(var, dir) do
    case System.cmd("df", ["-Pk", existing_parent(dir)], stderr_to_stdout: true) do
      {out, 0} -> disk_free(var, dir, out)
      {_out, _} -> {"disk #{var}", :warn, "df failed for #{dir}"}
    end
  rescue
    ErlangError -> {"disk #{var}", :info, "no df on this host"}
  end

  defp existing_parent(dir) do
    if File.exists?(dir) or dir in ["/", "."], do: dir, else: existing_parent(Path.dirname(dir))
  end

  @doc false
  # `df -Pk` output: free space on the dir's filesystem
  @spec disk_free(String.t(), String.t(), String.t()) :: check
  def disk_free(var, dir, df_out) do
    with [_header, line | _] <- String.split(df_out, "\n", trim: true),
         [_fs, _blocks, _used, avail | _] <- String.split(line),
         {kib, ""} <- Integer.parse(avail) do
      bytes = kib * 1024
      detail = "#{Float.round(bytes / @gib, 1)} GiB free at #{dir}"

      cond do
        bytes < @gib -> {"disk #{var}", :error, detail}
        bytes < 5 * @gib -> {"disk #{var}", :warn, detail}
        true -> {"disk #{var}", :ok, detail}
      end
    else
      _ -> {"disk #{var}", :warn, "cannot read free space for #{dir}"}
    end
  end

  @doc false
  # cgroup v2 delegation for the sidecars that run in `process` mode (workerd 03 §3.1, ket-symbolizer 06 §2.5.2)
  @spec cgroups(keyword, String.t(), String.t() | nil) :: check
  def cgroups(boot, root, self_cgroup) do
    modes =
      for {k, label} <- [workerd_mode: "KET_WORKERD_MODE", symbolizer_mode: "KET_SYMBOLIZER_MODE"],
          boot[k] == :process,
          do: label

    cond do
      modes == [] ->
        {"cgroups", :ok, "not needed (nocgroup modes)"}

      not File.exists?(Path.join(root, "cgroup.controllers")) ->
        {"cgroups", :warn, "no cgroup v2 at #{root}: set #{Enum.join(modes, " and ")}=nocgroup"}

      Ket.Config.cgroup_delegated?(root, self_cgroup || "") ->
        {"cgroups", :ok, "cgroup v2 subtree is writable"}

      true ->
        {"cgroups", :warn,
         "this process cannot write its cgroup subtree: delegate it or set #{Enum.join(modes, " and ")}=nocgroup"}
    end
  end

  defp binary(var, bin) do
    cond do
      bin in [nil, ""] ->
        {var, :info, "not set"}

      String.contains?(bin, "/") and File.regular?(bin) ->
        {var, :ok, bin}

      not String.contains?(bin, "/") and System.find_executable(bin) ->
        {var, :ok, System.find_executable(bin)}

      true ->
        {var, :warn, "#{inspect(bin)} not found (script builds or symbolication will fail)"}
    end
  end

  defp app_db(boot, opts) do
    case Ket.CLI.ensure_repo(boot, opts) do
      :ok ->
        repo = Ket.Repo.impl()
        repo.query!("SELECT 1")
        {"app DB", :ok, "#{Ket.Repo.dialect(repo)} answers"}

      {:error, message} ->
        {"app DB", :error, message}
    end
  rescue
    e -> {"app DB", :error, "unreachable: " <> Exception.message(e)}
  end

  defp missing_var(boot) do
    case boot[:analytics_db] do
      :doris -> "KET_DORIS_URL"
      _ -> "KET_CH_URL"
    end
  end

  # label and lowest supported major version per analytics backend (DuckDB may report "new file", Doris a MySQL version)
  @backends %{clickhouse: {"ClickHouse", 25}, duckdb: {"DuckDB", 0}, doris: {"Doris", 0}}

  defp analytics(boot) do
    Ket.CLI.ensure_started([:ch, :myxql])
    name = Ket.Analytics.backend(boot).name()
    {label, min_major} = Map.fetch!(@backends, name)

    case Ket.Analytics.server_info(boot) do
      {:ok, %{version: version, now: now}} ->
        skew = abs(DateTime.diff(DateTime.utc_now(), now, :millisecond))
        threshold = boot[:ingest_skew_threshold_ms] || 60_000

        [
          {label, if(major(version) >= min_major, do: :ok, else: :warn),
           "#{version}#{where(name, boot)}"},
          skew_check(skew, threshold, label)
        ]

      {:error, reason} ->
        [{label, :error, "unreachable: #{format(reason)}"}]
    end
  end

  defp where(:clickhouse, boot), do: ", cluster #{boot[:ch_cluster] || "none"}"
  defp where(:duckdb, boot), do: ", file #{boot[:duckdb_path]}"
  defp where(:doris, _boot), do: ""

  defp major(version) do
    case Integer.parse(version) do
      {n, _} -> n
      :error -> 0
    end
  end

  @doc false
  @spec skew_check(non_neg_integer, pos_integer, String.t()) :: check
  def skew_check(ms, threshold, label \\ "ClickHouse") do
    cond do
      ms > threshold ->
        {"clock skew", :error, "#{ms} ms against #{label} (over #{threshold} ms): fix NTP"}

      ms > 2_000 ->
        {"clock skew", :warn, "#{ms} ms against #{label}"}

      true ->
        {"clock skew", :ok, "#{ms} ms against #{label}"}
    end
  end

  # pending schema versions; not when the app DB check already failed
  defp schema(boot, app) do
    if Enum.any?(app, &(elem(&1, 1) == :error)) do
      []
    else
      Enum.map(Ket.Boot.pending(boot), &schema_check/1)
    end
  end

  defp schema_check({store, {:ok, []}}), do: {"schema #{store}", :ok, "up to date"}

  defp schema_check({store, {:ok, vs}}),
    do: {"schema #{store}", :warn, "#{length(vs)} pending: run `ket schema up`"}

  defp schema_check({store, {:error, reason}}), do: {"schema #{store}", :error, format(reason)}

  defp format(reason) when is_binary(reason), do: reason
  defp format(reason), do: inspect(reason)
end
