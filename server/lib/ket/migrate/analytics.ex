defmodule Ket.Migrate.Analytics do
  @moduledoc """
  `ket migrate <from> <to>` between analytics kinds (`clickhouse | duckdb | doris`, 11 §10): asks (or reads from
  flags and the environment) both sides' connection details, tests each connection, checks the preconditions, shows
  the plan, copies with per-table progress and verifies. The data moves in `Ket.Analytics.Migrate`.

  Sides: `--from-url` / `--to-url` give a side outright (`http://user:pass@host:8123/db`, a DuckDB file path,
  `mysql://user:pass@fe:9030/db?http_port=8030&replication=3`); `--from-password-file` / `--to-password-file`
  replace the URL's password. Without a URL, a side whose kind is the configured `KET_ANALYTICS_DB` is prefilled
  from the environment; on a TTY every field is asked (defaults from that prefill, passwords hidden), without one
  a side that is not complete exits 2 naming the missing flag.

  Preconditions (11 §10.3): the two sides are not the same database (`Ket.Analytics.Migrate.identity/1`); with an
  app DB configured, analytics writes are frozen (`ket analytics freeze`), else a node that heartbeated in the last
  30 s refuses the run and an unknown heartbeat state (no heartbeat table) needs a confirmation (`--yes` without a
  TTY) that every node is stopped; the source schema is current (else `ket schema up` first); the target is
  migrated by the command, and is empty unless it holds a checkpoint (resumed by default; `--restart` empties the
  target's Ket tables after a typed confirmation); a DuckDB target needs free space of 1.5 × the source size. A pair
  that cannot carry the rollups' history (`Ket.Analytics.Migrate.exact_rollups?/2` false) needs
  `--accept-rollup-loss`: rollup keys older than the base tables' retention are not migrated.

  Verification fails (exit 3) on a base table difference and on a rollup whose finalized key count differs, unless
  `--accept-rollup-loss` was given for such a pair. After a clean run the command prints the env switch; the stored
  freeze survives the restart, so `ket analytics unfreeze` then drains the WAL into the new backend.

  Exit codes: 0 done, 1 failed, 2 usage, 3 verification mismatch (nothing is deleted on either side).
  """

  alias Ket.Analytics.{Freeze, Migrate}
  alias Ket.CLI.Prompt

  @heartbeat_window_ms 30_000

  @doc "Runs the analytics `ket migrate`; returns the exit code."
  @spec run(map, keyword) :: non_neg_integer
  def run(%{from: from, to: to, opts: flags}, opts) do
    Ket.CLI.ensure_started([:ch, :myxql, :finch])
    opts = Keyword.put(opts, :json, flags[:json] == true)

    with :ok <- check_tables(flags[:tables], opts),
         :ok <-
           rollup_loss(String.to_existing_atom(from), String.to_existing_atom(to), flags, opts),
         {:ok, src_boot} <- side(:from, String.to_existing_atom(from), flags, opts),
         {:ok, dst_boot} <- side(:to, String.to_existing_atom(to), flags, opts),
         :ok <- distinct(src_boot, dst_boot, opts),
         :ok <- running_check(flags, opts) do
      execute(src_boot, dst_boot, flags, opts)
    end
  end

  defp check_tables(nil, _opts), do: :ok

  defp check_tables(tables, opts) do
    known = Migrate.base_tables() ++ Migrate.rollup_tables()

    case tables -- known do
      [] -> :ok
      unknown -> usage("unknown tables: #{Enum.join(unknown, ", ")}", opts)
    end
  end

  # ---- sides ------------------------------------------------------------------------------------------------------

  defp side(role, kind, flags, opts) do
    url = flags[flag(role, :url)]
    prefill = prefill(kind, opts[:boot] || [])

    with {:ok, boot} <- side_boot(role, kind, url, prefill, opts),
         {:ok, boot} <- password_file(boot, flags[flag(role, :password_file)], opts) do
      connection_test(role, kind, boot, url, prefill, opts)
    end
  end

  defp side_boot(_role, kind, url, _prefill, opts) when is_binary(url) do
    case from_url(kind, url) do
      {:ok, boot} -> {:ok, boot}
      {:error, message} -> usage(message, opts)
    end
  end

  defp side_boot(role, kind, nil, prefill, opts) do
    cond do
      Prompt.tty?(opts) -> ask(role, kind, prefill, opts)
      prefill != nil -> {:ok, prefill}
      true -> usage("no #{role} connection: pass --#{role}-url (no TTY to ask)", opts)
    end
  end

  # the configured backend's settings, when the side is that kind (11 §10.2)
  defp prefill(kind, boot) do
    if (boot[:analytics_db] || :clickhouse) == kind and complete?(kind, boot) do
      boot
      |> Keyword.take(
        ~w(ch_url ch_cluster ch_canon_fn duckdb_path duckdb_memory_limit duckdb_threads doris_url doris_http_url doris_user doris_password doris_replication)a
      )
      |> Keyword.put(:analytics_db, kind)
    end
  end

  defp complete?(:clickhouse, boot), do: boot[:ch_url] != nil
  defp complete?(:duckdb, boot), do: boot[:duckdb_path] != nil
  defp complete?(:doris, boot), do: boot[:doris_url] != nil

  @doc false
  # a side from its URL (`--from-url`, `--to-url`); errors never echo the URL (it may hold a password)
  @spec from_url(atom, String.t()) :: {:ok, keyword} | {:error, String.t()}
  def from_url(:clickhouse, url) do
    case URI.parse(url) do
      %URI{scheme: s, host: h} when s in ["http", "https"] and is_binary(h) and h != "" ->
        {:ok, [analytics_db: :clickhouse, ch_url: url, ch_canon_fn: "ket_canon"]}

      _ ->
        {:error, "a clickhouse URL is http(s)://user:password@host:8123/database"}
    end
  end

  def from_url(:duckdb, url) do
    path = url |> String.replace_prefix("file://", "") |> String.replace_prefix("file:", "")

    if Path.type(path) == :absolute,
      do: {:ok, [analytics_db: :duckdb, duckdb_path: path]},
      else: {:error, "a duckdb side is the absolute path of the database file"}
  end

  def from_url(:doris, url) do
    case URI.parse(url) do
      %URI{scheme: "mysql", host: h} = uri when is_binary(h) and h != "" ->
        q = URI.decode_query(uri.query || "")

        {:ok,
         [
           analytics_db: :doris,
           doris_url: URI.to_string(%{uri | query: nil}),
           doris_http_url: "http://#{h}:#{q["http_port"] || 8030}",
           doris_replication: String.to_integer(q["replication"] || "1")
         ]}

      _ ->
        {:error, "a doris URL is mysql://user:password@fe-host:9030/database?http_port=8030"}
    end
  rescue
    ArgumentError -> {:error, "a doris URL's replication is a number"}
  end

  defp flag(:from, :url), do: :from_url
  defp flag(:to, :url), do: :to_url
  defp flag(:from, :password_file), do: :from_password_file
  defp flag(:to, :password_file), do: :to_password_file

  defp password_file(boot, nil, _opts), do: {:ok, boot}

  # the file is the operator's own --*-password-file flag
  # sobelow_skip ["Traversal.FileModule"]
  defp password_file(boot, file, opts) do
    case File.read(file) do
      {:ok, pw} ->
        {:ok,
         with_password(
           boot,
           pw |> String.replace_suffix("\n", "") |> String.replace_suffix("\r", "")
         )}

      {:error, reason} ->
        fail("#{file}: #{:file.format_error(reason)}", opts)
    end
  end

  @doc false
  # a side with `pw` as its password (`--*-password-file`)
  @spec with_password(keyword, String.t()) :: keyword
  def with_password(boot, pw) do
    case boot[:analytics_db] do
      :clickhouse -> Keyword.update!(boot, :ch_url, &set_password(&1, pw))
      :doris -> Keyword.put(boot, :doris_password, pw)
      :duckdb -> boot
    end
  end

  defp set_password(url, pw) do
    uri = URI.parse(url)
    user = (uri.userinfo || "default") |> String.split(":", parts: 2) |> hd()
    URI.to_string(%{uri | userinfo: user <> ":" <> userinfo_encode(pw)})
  end

  # percent-encoding `Ket.CH.conn_opts/1` decodes with `URI.decode/1` (not `+` for a space)
  defp userinfo_encode(s), do: URI.encode(s, &URI.char_unreserved?/1)

  # the fields of 11 §10.2, defaults from the prefill
  defp ask(role, :clickhouse, prefill, opts) do
    uri = URI.parse((prefill && prefill[:ch_url]) || "http://127.0.0.1:8123/ket")
    [user | pass] = String.split(uri.userinfo || "default", ":", parts: 2)
    IO.puts("#{role}: ClickHouse")

    with {:ok, base} <- ask_text("URL", "#{uri.scheme}://#{uri.host}:#{uri.port}", opts),
         {:ok, user} <- ask_text("User", URI.decode(user), opts),
         {:ok, pw} <- ask_password(pass, opts),
         {:ok, db} <- ask_text("Database", db_of(uri), opts),
         {:ok, cluster} <-
           ask_text("Cluster (empty for none)", (prefill && prefill[:ch_cluster]) || "", opts) do
      b = URI.parse(base)
      userinfo = userinfo_encode(user) <> ":" <> userinfo_encode(pw)

      {:ok,
       [
         analytics_db: :clickhouse,
         ch_url: URI.to_string(%{b | userinfo: userinfo, path: "/" <> db}),
         ch_cluster: if(cluster == "", do: nil, else: cluster),
         ch_canon_fn: (prefill && prefill[:ch_canon_fn]) || "ket_canon"
       ]}
    end
  end

  defp ask(role, :duckdb, prefill, opts) do
    default =
      (prefill && prefill[:duckdb_path]) ||
        Path.join(opts[:boot][:data_dir] || "/var/lib/ket", "analytics.duckdb")

    IO.puts("#{role}: DuckDB (the file must not be open by a running Ket)")

    with {:ok, path} <- ask_text("Database file", default, opts),
         do: from_url(:duckdb, path) |> or_usage(opts)
  end

  defp ask(role, :doris, prefill, opts) do
    p = prefill || []
    uri = URI.parse(p[:doris_url] || "mysql://root@127.0.0.1:9030/ket")
    http = URI.parse(p[:doris_http_url] || "http://#{uri.host}:8030")
    IO.puts("#{role}: Apache Doris")

    with {:ok, host} <- ask_text("FE host", uri.host, opts),
         {:ok, port} <- ask_text("Query port", to_string(uri.port || 9030), opts),
         {:ok, http_port} <- ask_text("HTTP port", to_string(http.port || 8030), opts),
         {:ok, user} <- ask_text("User", p[:doris_user] || userinfo_user(uri, "root"), opts),
         {:ok, pw} <- ask_password(List.wrap(p[:doris_password]), opts),
         {:ok, db} <- ask_text("Database", db_of(uri), opts),
         {:ok, repl} <- ask_text("Replication", to_string(p[:doris_replication] || 1), opts) do
      {:ok,
       [
         analytics_db: :doris,
         doris_url: "mysql://#{host}:#{port}/#{db}",
         doris_http_url: "http://#{host}:#{http_port}",
         doris_user: user,
         doris_password: pw,
         doris_replication: String.to_integer(repl)
       ]}
    end
  rescue
    ArgumentError -> usage("ports and replication are numbers", opts)
  end

  defp userinfo_user(uri, default),
    do: (uri.userinfo || default) |> String.split(":", parts: 2) |> hd() |> URI.decode()

  defp db_of(uri) do
    case String.trim_leading(uri.path || "", "/") do
      "" -> "ket"
      db -> db
    end
  end

  defp ask_text(label, default, opts) do
    case Prompt.text(label, Keyword.put(opts, :default, default)) do
      {:ok, v} -> {:ok, v}
      :eof -> usage("no answer for #{label}", opts)
    end
  end

  # an empty answer keeps the prefilled password, which is never shown
  defp ask_password(prefilled, opts) do
    label =
      if prefilled in [[], [""]],
        do: "Password",
        else: "Password (empty keeps the configured one)"

    case Prompt.password(label, opts) do
      {:ok, ""} -> {:ok, prefilled |> List.first() |> Kernel.||("") |> URI.decode()}
      {:ok, pw} -> {:ok, pw}
      :eof -> usage("no answer for Password", opts)
    end
  end

  defp or_usage({:ok, _} = ok, _opts), do: ok
  defp or_usage({:error, message}, opts), do: usage(message, opts)

  # ping + version + capabilities, ✓/✗; on a TTY a failed side is asked again
  defp connection_test(role, kind, boot, url, prefill, opts) do
    case Migrate.ping(boot) do
      {:ok, %{version: version}} ->
        caps = Migrate.capabilities(boot)

        say(
          :ok,
          "#{role} #{kind} #{version} (rollups #{caps.rollups}, dedup #{caps.insert_dedup})",
          opts
        )

        {:ok, boot}

      {:error, reason} ->
        say(:error, "#{role} #{kind}: cannot connect (#{describe(reason)})", opts)

        if Prompt.tty?(opts) and url == nil,
          do: retry(role, kind, prefill, opts),
          else: 1
    end
  end

  defp retry(role, kind, prefill, opts) do
    case ask(role, kind, prefill, opts) do
      {:ok, boot} -> connection_test(role, kind, boot, nil, prefill, opts)
      code -> code
    end
  end

  # credentials never reach the terminal
  defp describe(reason) when is_binary(reason),
    do: String.replace(reason, ~r{//[^@/\s]+@}, "//***@")

  defp describe(reason), do: describe(inspect(reason))

  defp distinct(a, b, opts) do
    if Migrate.identity(a) == Migrate.identity(b),
      do: usage("the source and the target are the same database", opts),
      else: :ok
  end

  # ---- preconditions ----------------------------------------------------------------------------------------------

  # a running node must have frozen analytics writes (11 §10.3); without an app DB this cannot be checked
  defp running_check(flags, opts) do
    boot = opts[:boot] || []

    cond do
      boot[:app_db_url] == nil ->
        say(:warn, "no app DB configured: cannot check that Ket is stopped or frozen", opts)
        :ok

      Ket.CLI.ensure_repo(boot) != :ok ->
        say(:warn, "the app DB is unreachable: cannot check that Ket is stopped or frozen", opts)
        :ok

      true ->
        running_or_frozen(Ket.Repo.impl(), flags, opts)
    end
  end

  @doc false
  # the stored freeze, else the heartbeats; `repo` is the app DB's repo
  @spec running_or_frozen(module, keyword, keyword) :: :ok | non_neg_integer
  def running_or_frozen(repo, flags, opts) do
    case Freeze.stored(repo) do
      {:ok, %{by: by, since: since}} ->
        say(:ok, "analytics writes frozen by #{by} since #{DateTime.to_iso8601(since)}", opts)
        :ok

      _ ->
        case beating(repo) do
          true ->
            fail(
              "a Ket node is running: run `ket analytics freeze` first, or stop every node",
              opts
            )

          false ->
            :ok

          :unknown ->
            say(
              :warn,
              "cannot tell whether a Ket node is running and analytics are not frozen",
              opts
            )

            confirm_stopped(flags, opts)
        end
    end
  end

  # nothing proves the install is stopped: rows written to the source after its table was copied would be lost
  defp confirm_stopped(flags, opts) do
    cond do
      flags[:yes] ->
        :ok

      not Prompt.tty?(opts) ->
        usage(
          "run `ket analytics freeze` first, or pass --yes once every Ket node is stopped",
          opts
        )

      Prompt.confirm("Is every Ket node stopped?", opts) == {:ok, true} ->
        :ok

      true ->
        fail("run `ket analytics freeze` first, or stop every node", opts)
    end
  end

  # the heartbeat table of #201 (`ket_node_heartbeats`); without it (or on any error) the state is unknown
  defp beating(repo) do
    since = System.system_time(:millisecond) - @heartbeat_window_ms
    p = if Ket.Repo.dialect(repo) == :postgres, do: "$1", else: "?"

    case repo.query("SELECT count(*) FROM ket_node_heartbeats WHERE seen_at > " <> p, [since]) do
      {:ok, %{rows: [[n]]}} -> n > 0
      _ -> :unknown
    end
  rescue
    _ -> :unknown
  end

  # ---- the run ----------------------------------------------------------------------------------------------------

  defp execute(src_boot, dst_boot, flags, opts) do
    with {:ok, from} <- connect(src_boot, :source, opts) do
      try do
        # --verify-only leaves the target's schema as it is
        with :ok <- source_current(from, opts),
             {:ok, _} <-
               if(flags[:verify_only], do: {:ok, []}, else: migrate_target(dst_boot, opts)),
             {:ok, to} <- connect(dst_boot, :target, opts) do
          try do
            with_target(from, to, flags, opts)
          after
            Migrate.close(to)
          end
        end
      after
        Migrate.close(from)
      end
    end
  end

  defp connect(boot, role, opts) do
    case Migrate.connect(boot, role) do
      {:ok, side} -> {:ok, side}
      {:error, message} -> fail("#{role}: #{describe(message)}", opts)
    end
  end

  defp source_current(from, opts) do
    case Migrate.pending(from) do
      {:ok, []} ->
        :ok

      {:ok, vs} ->
        fail("the source schema lacks #{length(vs)} versions: run `ket schema up` first", opts)

      {:error, message} ->
        fail("source schema: #{describe(message)}", opts)
    end
  end

  defp migrate_target(boot, opts) do
    case Migrate.migrate_target(boot) do
      {:ok, applied} ->
        if applied != [],
          do: say(:info, "target schema: applied #{length(applied)} versions", opts)

        {:ok, applied}

      {:error, message} ->
        fail("target schema: #{describe(message)}", opts)
    end
  end

  defp with_target(from, to, flags, opts) do
    if flags[:verify_only] do
      verify(from, to, flags, opts)
    else
      Migrate.ensure_runs(to)

      with {:ok, run, ckpts} <- run_state(to, flags, opts),
           :ok <- disk_check(from, to, opts),
           :ok <- plan_screen(from, to, run, ckpts, flags, opts) do
        copy(from, to, run, ckpts, flags, opts)
      end
    end
  end

  defp run_state(to, flags, opts) do
    tables = Migrate.base_tables() ++ Migrate.rollup_tables()

    case {Migrate.last_run(to), flags[:restart]} do
      {_, true} ->
        with :ok <- confirm_restart(flags, opts) do
          Migrate.restart(to, tables)
          {:ok, Migrate.new_run(), %{}}
        end

      {{run, ckpts}, _} ->
        say(:info, "resuming run #{run}", opts)
        {:ok, run, ckpts}

      {nil, _} ->
        case Migrate.non_empty(to, tables) do
          [] ->
            {:ok, Migrate.new_run(), %{}}

          held ->
            names = Enum.map_join(Enum.take(held, 5), ", ", &elem(&1, 0))
            fail("the target holds Ket rows (#{names}): use --restart to empty it", opts)
        end
    end
  end

  defp confirm_restart(flags, opts) do
    cond do
      not Prompt.tty?(opts) and flags[:yes] != true ->
        usage("--restart empties the target: run it on a TTY to confirm", opts)

      not Prompt.tty?(opts) ->
        :ok

      true ->
        case Prompt.text("Type restart to empty every Ket table of the target", opts) do
          {:ok, "restart"} -> :ok
          _ -> fail("not confirmed", opts)
        end
    end
  end

  # free space >= 1.5 x the source (11 §10.3), where both are known
  defp disk_check(from, %{kind: :duckdb, boot: boot}, opts) do
    with size when is_integer(size) <- Migrate.size_bytes(from),
         free when is_integer(free) <- free_bytes(Path.dirname(boot[:duckdb_path])) do
      if free >= div(size * 3, 2),
        do: :ok,
        else:
          fail(
            "#{gib(free)} free next to the target, the source holds #{gib(size)}: need 1.5×",
            opts
          )
    else
      _ ->
        say(:warn, "free space next to the target not checked", opts)
        :ok
    end
  end

  defp disk_check(_from, _to, _opts), do: :ok

  defp free_bytes(dir) do
    case System.cmd("df", ["-Pk", dir], stderr_to_stdout: true) do
      {out, 0} ->
        out
        |> String.split("\n", trim: true)
        |> List.last()
        |> String.split()
        |> Enum.at(3)
        |> String.to_integer()
        |> Kernel.*(1024)

      _ ->
        nil
    end
  rescue
    _ -> nil
  end

  defp gib(n), do: "#{Float.round(n / 1_073_741_824, 1)} GiB"

  defp plan_screen(from, to, run, ckpts, flags, opts) do
    tables = Migrate.base_tables(flags[:tables])

    if not opts[:json] do
      IO.puts("\nket migrate #{from.kind} → #{to.kind} (run #{run})")

      for t <- tables do
        IO.puts(
          "  #{String.pad_trailing(t, 28)} #{String.pad_leading(fmt(count!(from, t)), 14)} rows  #{table_state(ckpts[t])}"
        )
      end

      size = Migrate.size_bytes(from)

      IO.puts(
        "  rollups rebuilt: #{Enum.join(Migrate.rollup_tables(flags[:tables]), ", ")}" <>
          "\n  batch #{fmt(flags[:batch_rows] || 50_000)} rows" <>
          if(size, do: ", source #{gib(size)}", else: "")
      )
    end

    confirm(flags, opts)
  end

  @doc false
  # a pair that rebuilds the rollups from the copied rows only needs --accept-rollup-loss (checked before the
  # target is touched; --verify-only reports the difference instead)
  @spec rollup_loss(atom, atom, keyword, keyword) :: :ok | non_neg_integer
  def rollup_loss(from, to, flags, opts) do
    cond do
      flags[:verify_only] == true or
          Migrate.exact_rollups?(from || :clickhouse, to || :clickhouse) ->
        :ok

      flags[:accept_rollup_loss] ->
        say(:warn, "rollups are rebuilt from the copied rows only (--accept-rollup-loss)", opts)
        :ok

      true ->
        usage(
          "#{from} → #{to} rebuilds the rollups from the copied rows only: keys older than the " <>
            "base tables' retention (people, long-range trends, AI spend) are not migrated; pass --accept-rollup-loss",
          opts
        )
    end
  end

  defp table_state(nil), do: "new"
  defp table_state(%{done: true}), do: "done"
  defp table_state(%{rows_done: n}), do: "resume at #{n}"

  defp confirm(flags, opts) do
    cond do
      flags[:yes] ->
        :ok

      not Prompt.tty?(opts) ->
        usage("pass --yes to run without a TTY", opts)

      true ->
        if Prompt.confirm("Proceed?", opts) == {:ok, true}, do: :ok, else: fail("cancelled", opts)
    end
  end

  defp copy(from, to, run, ckpts, flags, opts) do
    totals = for t <- Migrate.base_tables(flags[:tables]), into: %{}, do: {t, count!(from, t)}
    started = System.monotonic_time(:millisecond)

    copy_opts =
      [
        tables: flags[:tables],
        batch_rows: flags[:batch_rows] || 50_000,
        progress: &progress(&1, totals, started, opts)
      ] ++ Keyword.take(opts, [:stop_after])

    case Migrate.copy(from, to, run, ckpts, copy_opts) do
      {:ok, summary} ->
        if not opts[:json], do: IO.write("\n")
        reseeded = Enum.reject(summary.reseeded, fn {_, n} -> n == 0 end)

        if reseeded != [],
          do: say(:info, "reseeded rollup keys: #{inspect(Map.new(reseeded))}", opts)

        verify(from, to, flags, opts) |> finish(to, opts)

      {:error, :interrupted, _} ->
        say(:warn, "stopped; run the same command again to resume run #{run}", opts)
        1

      {:error, reason, _} ->
        fail("copy failed: #{describe(reason)}; run the same command again to resume", opts)
    end
  end

  defp count!(side, t) do
    case Migrate.count(side, t) do
      {:ok, n} -> n
      _ -> 0
    end
  end

  # one line per table, redrawn on a TTY; one JSON object per event with --json
  defp progress(%{phase: :copy, table: t} = e, totals, started, opts) do
    total = Map.get(totals, t, 0)
    done = e[:rows_done] || 0
    secs = max(System.monotonic_time(:millisecond) - started, 1) / 1000
    rate = round(done / secs)

    cond do
      opts[:json] ->
        IO.puts(
          JSON.encode!(%{
            phase: "copy",
            table: t,
            rows_done: done,
            rows_total: total,
            done: e[:done] == true
          })
        )

      Prompt.tty?(opts) ->
        IO.write(["\r\e[2K", line(t, done, total, rate)])
        if e[:done], do: IO.write("\n")

      e[:done] ->
        IO.puts(line(t, done, total, rate))

      true ->
        :ok
    end
  end

  defp progress(%{phase: phase, table: t}, _totals, _started, opts) do
    if opts[:json], do: IO.puts(JSON.encode!(%{phase: to_string(phase), table: t}))
  end

  defp line(t, done, total, rate) do
    pct = if total > 0, do: min(div(done * 100, total), 100), else: 100
    eta = if rate > 0 and total > done, do: "  ETA #{duration(div(total - done, rate))}", else: ""

    "#{String.pad_trailing(t, 24)} #{fmt(done)} / #{fmt(total)}  #{pct} %  #{fmt(rate)} rows/s#{eta}"
  end

  defp duration(s) when s >= 60,
    do: "#{div(s, 60)}m#{String.pad_leading(to_string(rem(s, 60)), 2, "0")}s"

  defp duration(s), do: "#{s}s"

  defp fmt(n) when is_integer(n),
    do:
      n
      |> Integer.to_string()
      |> String.reverse()
      |> String.replace(~r/(\d{3})(?=\d)/, "\\1,")
      |> String.reverse()

  defp fmt(n), do: to_string(n)

  defp verify(from, to, flags, opts) do
    result =
      Migrate.verify(from, to,
        tables: flags[:tables],
        checksums: Keyword.get(opts, :checksums, true)
      )

    lossy? = flags[:accept_rollup_loss] == true and not Migrate.exact_rollups?(from.kind, to.kind)

    bad =
      Enum.reject(result.tables, & &1.ok) ++
        if(lossy?, do: [], else: Enum.reject(result.rollups, & &1.ok))

    if opts[:json],
      do:
        IO.puts(JSON.encode!(%{phase: "verify", tables: result.tables, rollups: result.rollups})),
      else: print_verify(result, lossy?, opts)

    if bad == [] do
      0
    else
      say(
        :error,
        "verification failed: #{Enum.map_join(bad, ", ", & &1.table)} (nothing was deleted)",
        opts
      )

      3
    end
  end

  defp print_verify(result, lossy?, opts) do
    for r <- result.tables do
      say(
        if(r.ok, do: :ok, else: :error),
        "#{r.table}: #{fmt(r.source)} → #{fmt(r.target)} rows, checksum #{r.checksum}",
        opts
      )
    end

    for r <- result.rollups, not r.ok do
      say(
        if(lossy?, do: :warn, else: :error),
        "#{r.table}: #{fmt(r.source)} keys in the source, #{fmt(r.target)} in the target",
        opts
      )
    end
  end

  defp finish(0, to, opts) do
    if not opts[:json] do
      IO.puts("\nSwitch the install to the new backend and restart:")
      Enum.each(env_lines(to.boot), &IO.puts("  " <> &1))

      IO.puts(
        "The node comes up still frozen: then run `ket analytics unfreeze` (the WAL drains into the new backend)."
      )

      if File.exists?("bill.toml"),
        do:
          IO.puts(
            "bill.toml is here: rerun ket-setup --bill bill.toml after setting [analytics] kind = \"#{to.kind}\""
          )
    end

    0
  end

  defp finish(code, _to, _opts), do: code

  # the env changes, without passwords
  defp env_lines(boot) do
    case boot[:analytics_db] do
      :clickhouse ->
        ["KET_ANALYTICS_DB=clickhouse", "KET_CH_URL=" <> describe(boot[:ch_url])]

      :duckdb ->
        ["KET_ANALYTICS_DB=duckdb", "KET_DUCKDB_PATH=" <> boot[:duckdb_path]]

      :doris ->
        [
          "KET_ANALYTICS_DB=doris",
          "KET_DORIS_URL=" <> describe(boot[:doris_url]),
          "KET_DORIS_HTTP_URL=" <> boot[:doris_http_url]
        ]
    end
  end

  # ---- output -----------------------------------------------------------------------------------------------------

  defp say(kind, message, opts) do
    if opts[:json],
      do: if(kind == :error, do: IO.puts(:stderr, message), else: :ok),
      else: Prompt.status(kind, message, opts)
  end

  defp fail(message, opts) do
    say(:error, "ket migrate: " <> message, opts)
    1
  end

  defp usage(message, opts) do
    say(:error, "ket migrate: " <> message, opts)
    2
  end
end
