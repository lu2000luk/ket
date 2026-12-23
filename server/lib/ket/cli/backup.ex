defmodule Ket.CLI.Backup do
  @moduledoc """
  `ket backup create|list|inspect|verify|restore|check` (13 §9). `inspect`, `verify` and `list` need no running node or
  app DB; `create` and `restore` run in this process against the configured app DB and analytics database on a
  stopped instance (the dead-instance path), `create` goes through the running node when one heartbeats.

    * `create [--scope instance|org:<id>|project:<id>|env:<id>] [--to <url>] [--compress zstd:3|gzip:6|none]
      [--encrypt keyring|passphrase|keyring+passphrase|none] [--include analytics=skip,objects=false,keyring=true]`:
      a backup into staging, a `file:///dir` or (stopped instance) uploaded to an `s3://`, `r2://` or
      `hf://buckets/` URL.
    * `list [--from <url>]` lists the `.ketbak` files under a URL by reading their headers.
    * `inspect <file>` prints the header (wrapped keys left out); no key.
    * `verify <file> [--deep]` checks the header and `processedHash`; `--deep` decrypts and checks every chunk,
      entry, the manifest and `rawHash`.
    * `restore <file|url> [--mode dry_run|empty|replace] [--scope …] [--resume <rst_id>] [--yes]
      [--accept-unauthenticated] [--skip-preverify] [--skip-pre-restore] [--keyring-out <path>]`
      (`Ket.Backups.Restore`, 13 §8): refused while a node heartbeats (use `restores.create` there).
    * `check [--against <file>] [--checksum-max N] [--json]` (`Ket.Backups.Check`, 13 §8.8): whether this instance is
      ready to serve after a restore (schema, vault keys, readable analytics, script bundles), and with `--against`,
      whether it holds what the `--json` report of another instance says: rows, event checksums, flag evaluations,
      deployments, refused then while a node heartbeats. Exit code 3 when something is wrong.

  Keys: the keyring/KMS of the boot config (`KET_ENCRYPTION_KEYS`, `KET_KMS_URI`), the passphrase from
  `KET_BACKUP_PASSPHRASE` (env or `KET_SECRETS_DIR`) or a hidden prompt. Sources: a path, a `file://` URL or a
  destination URL `s3://`, `r2://`, `hf://buckets/…` (`Ket.Backups.URL`, credentials `KET_BACKUP_ACCESS_KEY_ID` /
  `KET_BACKUP_SECRET_ACCESS_KEY`); `KET_BACKUP_TARGET` is the default `--to`, `--from` and restore source.
  Flags: `--json`, `--allow-dev-format` (reserved-range development files).
  Exit codes: 0 ok, 2 usage or missing input, 3 verification mismatch, 4 key failure, 5 version refused.
  """

  alias Ket.Analytics.Migrate
  alias Ket.Backups.{Check, Destination, Format, Restore, URL}
  alias Ket.CLI.{Prompt, Remote}
  alias Ket.ObjectStore.S3

  @switches [deep: :boolean, json: :boolean, allow_dev_format: :boolean]
  @create [
    scope: :string,
    to: :string,
    compress: :string,
    encrypt: :string,
    include: :string,
    json: :boolean
  ]
  @list [from: :string, json: :boolean]
  @restore [
    scope: :string,
    mode: :string,
    resume: :string,
    yes: :boolean,
    accept_unauthenticated: :boolean,
    skip_preverify: :boolean,
    skip_pre_restore: :boolean,
    keyring_out: :string,
    allow_dev_format: :boolean,
    json: :boolean
  ]

  @check [against: :string, checksum_max: :integer, json: :boolean]

  @doc "The usage line."
  @spec usage() :: String.t()
  def usage,
    do:
      "create [--scope S] [--to URL] [--compress A:L] [--encrypt E] [--include K=V,...] | list [--from URL] | " <>
        "inspect <file|url> [--json] | verify <file|url> [--deep] [--json] [--allow-dev-format] | " <>
        "restore <file|url> [--mode dry_run|empty|replace] [--scope S] [--resume RST] [--yes] | " <>
        "check [--against REPORT] [--checksum-max N] [--json]"

  @doc "Runs a `backup` subcommand with the env (secrets dir applied by the caller); returns the exit code."
  @spec run([String.t()], map, keyword) :: non_neg_integer
  def run([sub | args], env, opts) when sub in ["inspect", "verify"] do
    case OptionParser.parse(args, strict: @switches) do
      {flags, [src], []} ->
        case source(src, env) do
          {:ok, source} -> command(sub, source, flags, env, opts)
          {:error, message} -> usage_error(message, opts)
        end

      _ ->
        usage_error("usage: ket backup " <> usage(), opts)
    end
  end

  def run(["list" | args], env, opts) do
    case OptionParser.parse(args, strict: @list) do
      {flags, [], []} ->
        list(flags[:from] || blank_nil(env["KET_BACKUP_TARGET"]), flags, env, opts)

      _ ->
        usage_error("usage: ket backup list [--from <url>] [--json]", opts)
    end
  end

  def run(["create" | args], env, opts) do
    case OptionParser.parse(args, strict: @create) do
      {flags, [], []} -> create(flags, env, opts)
      _ -> usage_error("usage: ket backup " <> usage(), opts)
    end
  end

  def run(["restore" | args], env, opts) do
    case OptionParser.parse(args, strict: @restore) do
      {flags, srcs, []} when length(srcs) <= 1 ->
        case List.first(srcs) || blank_nil(env["KET_BACKUP_TARGET"]) do
          nil -> usage_error("restore needs a file or URL (or KET_BACKUP_TARGET)", opts)
          src -> restore(src, flags, env, opts)
        end

      _ ->
        usage_error("usage: ket backup " <> usage(), opts)
    end
  end

  def run(["check" | args], _env, opts) do
    case OptionParser.parse(args, strict: @check) do
      {flags, [], []} ->
        check(flags, opts)

      _ ->
        usage_error(
          "usage: ket backup check [--against <file>] [--checksum-max <rows>] [--json]",
          opts
        )
    end
  end

  def run(_args, _env, opts), do: usage_error("usage: ket backup " <> usage(), opts)

  # --- list -------------------------------------------------------------------------------------------------------

  defp list(nil, _flags, _env, opts),
    do: usage_error("list needs --from <url> (or KET_BACKUP_TARGET)", opts)

  defp list(url, flags, env, opts) do
    with {:ok, s3, prefix} <- parse_url(url, env),
         {:ok, %{files: files, skipped: skipped}} <-
           Destination.list_store(s3, String.trim_trailing(prefix, "/") <> "/") do
      if flags[:json] do
        IO.puts(Jason.encode!(%{files: files, skipped: skipped}, pretty: true))
      else
        Enum.each(files, &print_file/1)

        Prompt.status(:ok, "#{length(files)} backups, #{skipped} unreadable", opts)
      end

      0
    else
      {:error, %Ket.Error{} = e} -> failed(e, opts)
      {:error, message} -> usage_error(message, opts)
    end
  end

  defp print_file(%{header: h} = f),
    do:
      IO.puts(
        Enum.join([f.key, f.size, h["backupId"], get_in(h, ["scope", "kind"]), h["cutAt"]], "  ")
      )

  defp parse_url(url, env) do
    if URL.remote?(url),
      do: URL.parse(url, env),
      else: {:error, "#{url}: expected an s3://, r2:// or hf:// URL"}
  end

  # --- create -----------------------------------------------------------------------------------------------------

  defp create(flags, env, opts) do
    to = flags[:to] || blank_nil(env["KET_BACKUP_TARGET"])

    with {:ok, scope} <- parse_scope(flags[:scope] || "instance"),
         {:ok, input} <- create_input(flags, to, env),
         :ok <- repo(opts),
         {:ok, spec} <- Ket.Backups.normalize(input) do
      scope = Restore.complete_scope(Restore.live_conn(), scope)

      if running?(),
        do: create_remote(scope, spec, to, env, opts),
        else: create_here(scope, spec, to, env, opts)
    else
      {:error, %Ket.Error{} = e} -> failed(e, opts)
      {:error, message} -> usage_error(message, opts)
    end
  end

  defp create_input(flags, to, env) do
    with {:ok, comp} <- compression(flags[:compress]),
         {:ok, include} <- include(flags[:include]),
         {:ok, dest} <- destination(to) do
      {:ok,
       %{
         "include" => include,
         "compression" => comp,
         "encryption" => flags[:encrypt],
         "passphrase" => blank_nil(env["KET_BACKUP_PASSPHRASE"]),
         "destination" => dest
       }
       |> Map.reject(fn {_, v} -> v == nil end)}
    end
  end

  defp compression(nil), do: {:ok, nil}
  defp compression("none"), do: {:ok, %{"algo" => "none"}}

  defp compression(text) do
    case String.split(text, ":") do
      [algo] -> {:ok, %{"algo" => algo}}
      [algo, level] -> level(algo, Integer.parse(level))
      _ -> {:error, "--compress: zstd:3, gzip:6 or none"}
    end
  end

  defp level(algo, {n, ""}), do: {:ok, %{"algo" => algo, "level" => n}}
  defp level(_algo, _), do: {:error, "--compress: zstd:3, gzip:6 or none"}

  defp include(nil), do: {:ok, %{}}

  defp include(text) do
    text
    |> String.split(",", trim: true)
    |> Enum.reduce_while({:ok, %{}}, fn pair, {:ok, acc} ->
      case String.split(pair, "=", parts: 2) do
        ["analytics", v] ->
          {:cont, {:ok, Map.put(acc, "analytics", v)}}

        [k, v] when k in ["objects", "keyring", "request_traces"] and v in ["true", "false"] ->
          {:cont, {:ok, Map.put(acc, k, v == "true")}}

        _ ->
          {:halt,
           {:error,
            "--include: analytics=logical|native|skip, objects|keyring|request_traces=true|false"}}
      end
    end)
  end

  defp destination(nil), do: {:ok, %{"kind" => "staging"}}
  defp destination("file://" <> path), do: {:ok, %{"kind" => "local", "path" => URI.decode(path)}}

  defp destination(url) do
    if URL.remote?(url),
      do: {:ok, %{"kind" => "staging"}},
      else: {:error, "--to: file://, s3://, r2:// or hf://buckets/ URLs"}
  end

  # a running node queues the backup itself (its own staging or local directory)
  defp create_remote(scope, spec, to, env, opts) do
    if to && URL.remote?(to) do
      usage_error(
        "a Ket node is running: it uploads to an integration destination (backups.create), not to --to URLs",
        opts
      )
    else
      case Remote.call(env, Ket.Backups, :create, [scope, spec, "cli", [source: "cli"]]) do
        {:ok, {:ok, row}} ->
          Prompt.status(:ok, "backup #{row.id} queued on the running node", opts)
          0

        {:ok, {:error, e}} ->
          failed(e, opts)

        {:error, message} ->
          Remote.unreachable(message, opts)
      end
    end
  end

  # sobelow_skip ["Traversal.FileModule"]
  defp create_here(scope, spec, to, env, opts) do
    side = analytics_side(opts, :source)

    run_opts =
      [source: "cli", wait: true, inline: :file] ++ if(side, do: [analytics: side], else: [])

    try do
      with {:ok, row} <- Ket.Backups.create(scope, spec, "cli", run_opts),
           :ok <-
             if(row.status == "failed",
               do: {:error, Ket.Error.new(:unavailable, row.error)},
               else: :ok
             ),
           {:ok, where} <- deliver(row, to, env) do
        Prompt.status(:ok, "backup #{row.id}: #{where}", opts)

        if row.status == "ok_with_warnings",
          do: Prompt.status(:warn, "finished with warnings", opts)

        0
      else
        {:error, %Ket.Error{} = e} -> failed(e, opts)
        {:error, message} -> usage_error(message, opts)
      end
    after
      if side, do: Migrate.close(side)
    end
  end

  # the staged file uploaded to the --to URL (removed from staging once uploaded)
  # sobelow_skip ["Traversal.FileModule"]
  defp deliver(row, to, env) do
    file = Destination.local_path(row, [])

    if to && URL.remote?(to) do
      with {:ok, s3, key} <- URL.parse(to, env),
           key = file_key(key, row.id),
           {:ok, _} <- S3.upload_file(s3, key, file) do
        File.rm(file)
        {:ok, "uploaded to #{key}"}
      end
    else
      {:ok, file}
    end
  end

  defp file_key(key, id) do
    if String.ends_with?(key, ".ketbak"),
      do: key,
      else: String.trim_trailing(key, "/") <> "/#{id}.ketbak"
  end

  # --- restore ----------------------------------------------------------------------------------------------------

  # sobelow_skip ["Traversal.FileModule"]
  # the operator's own CLI argument, on their own machine; only a temp download is removed
  defp restore(src, flags, env, opts) do
    mode = flags[:mode] || "dry_run"

    with {:ok, scope} <- if(flags[:scope], do: parse_scope(flags[:scope]), else: {:ok, nil}),
         :ok <-
           if(mode in ~w(dry_run empty replace),
             do: :ok,
             else: {:error, "--mode: dry_run, empty or replace"}
           ),
         :ok <- repo(opts),
         :ok <- stopped(mode),
         :ok <- confirmed(mode, src, flags, opts),
         {:ok, path, tmp?} <- local(src, env) do
      try do
        restore_file(path, src, mode, scope, flags, env, opts)
      after
        if tmp?, do: File.rm(path)
      end
    else
      {:error, %Ket.Error{} = e} -> failed(e, opts)
      {:error, message} -> usage_error(message, opts)
    end
  end

  defp restore_file(path, src, mode, scope, flags, env, opts) do
    side = analytics_side(opts, if(mode == "dry_run", do: :source, else: :target))

    params = %{
      mode: mode,
      scope: scope,
      passphrase: blank_nil(env["KET_BACKUP_PASSPHRASE"]),
      accept_unauthenticated: flags[:accept_unauthenticated] == true,
      skip_preverify: flags[:skip_preverify] == true,
      skip_pre_restore: flags[:skip_pre_restore] == true,
      resume: flags[:resume] != nil,
      created_by: "cli"
    }

    run_opts =
      [
        analytics: side,
        maintenance: false,
        keyring_out: flags[:keyring_out],
        allow_dev_format: flags[:allow_dev_format],
        source: %{"kind" => if(URL.remote?(src), do: "url", else: "file")}
      ] ++ if(flags[:resume], do: [id: flags[:resume]], else: [])

    try do
      case execute(path, params, run_opts, opts) do
        {:ok, report} ->
          print_restore(report, flags, opts)
          0

        {:error, %Ket.Error{details: %{report: report}} = e} when is_map(report) ->
          print_restore(report, flags, opts)
          failed(e, opts)

        {:error, e} ->
          failed(e, opts)
      end
    after
      if side, do: Migrate.close(side)
    end
  end

  # a key failure without a passphrase asks for it once
  defp execute(path, params, run_opts, opts) do
    case Restore.execute(path, params, run_opts) do
      {:error, %{code: :backup_key_failed}} = e when params.passphrase == nil ->
        case Prompt.password("Backup passphrase", opts) do
          {:ok, pw} when pw != "" -> Restore.execute(path, %{params | passphrase: pw}, run_opts)
          _ -> e
        end

      result ->
        result
    end
  end

  defp print_restore(report, flags, opts) do
    if flags[:json] do
      IO.puts(Jason.encode!(report, pretty: true))
    else
      c = report["counts"] || %{}
      steps = Enum.map_join(get_in(report, ["schema", "steps"]) || [], ", ", & &1["step"])

      Prompt.status(
        :ok,
        "#{report["mode"]} #{get_in(report, ["scope", "kind"])}: #{c["rows"]} rows in #{c["tables"]} tables, " <>
          "#{c["objects"]} objects; schema #{steps}",
        opts
      )

      for w <- report["warnings"] || [], do: Prompt.status(:warn, w, opts)

      for m <- report["mismatches"] || [],
          do: Prompt.status(:error, "#{m["table"]}: #{m["reason"]}", opts)

      if id = report["pre_restore_backup_id"],
        do: Prompt.status(:info, "pre_restore backup #{id} (the undo)", opts)
    end
  end

  # the dead-instance path: a node that heartbeats owns the app DB
  defp stopped("dry_run"), do: :ok

  defp stopped(_mode) do
    case running_reason() do
      nil -> :ok
      reason -> {:error, reason <> " (or restore through the running node: restores.create)"}
    end
  end

  defp running?, do: running_reason() != nil

  defp running_reason do
    repo = Ket.Repo.impl()
    repo.put_dynamic_repo(repo)
    Ket.Boot.in_use(repo)
  rescue
    _ -> nil
  end

  defp confirmed("dry_run", _src, _flags, _opts), do: :ok

  defp confirmed(mode, src, flags, opts) do
    if flags[:yes], do: :ok, else: ask(mode, src, opts)
  end

  defp ask(mode, src, opts) do
    case Prompt.confirm("Restore #{src} in #{mode} mode? Data of the scope is replaced", opts) do
      {:ok, true} -> :ok
      _ -> {:error, "not confirmed (pass --yes)"}
    end
  end

  # a remote source is downloaded to a temporary file first
  # sobelow_skip ["Traversal.FileModule"]
  defp local(src, env) do
    case source(src, env) do
      {:ok, {:remote, s3, key}} ->
        tmp =
          Path.join(System.tmp_dir!(), "ket-restore-#{System.unique_integer([:positive])}.ketbak")

        case URL.download(s3, key, tmp) do
          {:ok, _} -> {:ok, tmp, true}
          error -> error
        end

      {:ok, path} ->
        {:ok, path, false}

      error ->
        error
    end
  end

  # --- check ------------------------------------------------------------------------------------------------------

  defp check(flags, opts) do
    with {:ok, expected} <- expected(flags[:against]),
         :ok <- repo(opts),
         :ok <- quiet(flags) do
      side = analytics_side(opts, :source)

      try do
        report =
          Check.report(side,
            now: expected && expected["now"],
            checksum_max: flags[:checksum_max]
          )

        closed =
          if side,
            do: [],
            else: [
              "the analytics database did not open, so it was not checked: start it and check KET_CH_URL or " <>
                "KET_DORIS_URL (ket doctor names the reason); DuckDB opens only while Ket is stopped"
            ]

        found =
          closed ++
            Check.problems(report) ++ if(expected, do: Check.compare(expected, report), else: [])

        print_check(report, found, expected, flags, opts)
        if found == [], do: 0, else: 3
      after
        if side, do: Migrate.close(side)
      end
    else
      {:error, %Ket.Error{} = e} -> failed(e, opts)
      {:error, message} -> usage_error(message, opts)
    end
  end

  defp expected(nil), do: {:ok, nil}

  # sobelow_skip ["Traversal.FileModule"]
  # the operator's own CLI argument, read on their own machine
  defp expected(path) do
    with {:ok, text} <- File.read(path),
         {:ok, %{"tables" => %{}, "now" => _} = report} <- Jason.decode(text) do
      {:ok, report}
    else
      {:error, reason} when is_atom(reason) ->
        {:error, "--against #{path}: #{:file.format_error(reason)}"}

      _ ->
        {:error, "--against #{path}: not a report of `ket backup check --json`"}
    end
  end

  # rows a running node writes would show up as differences
  defp quiet(flags) do
    case flags[:against] && running_reason() do
      nil -> :ok
      reason -> {:error, reason <> " (stop Ket before comparing it with a report)"}
    end
  end

  defp print_check(report, found, expected, flags, opts) do
    if flags[:json] do
      IO.puts(Jason.encode!(Map.put(report, "problems", found), pretty: true))
    else
      rows = report["tables"] |> Map.values() |> Enum.sum()

      events =
        for {_, %{"rows" => n}} <- report["analytics"] || %{}, reduce: 0, do: (acc -> acc + n)

      flag_count = for {_, %{"flags" => n}} <- report["flags"], reduce: 0, do: (acc -> acc + n)

      Prompt.status(
        :info,
        "#{rows} rows in the app DB, #{events} in the analytics database, #{flag_count} flags, " <>
          "#{map_size(report["scripts"])} live deployments",
        opts
      )

      warn_counted(report, expected || %{}, opts)

      for m <- found, do: Prompt.status(:error, m, opts)

      ok =
        if path = flags[:against],
          do: "nothing is missing against #{path}",
          else: "ready to serve"

      if found == [], do: Prompt.status(:ok, ok, opts)
    end
  end

  defp warn_counted(report, expected, opts) do
    case Enum.uniq(Check.only_counted(report) ++ Check.only_counted(expected)) do
      [] ->
        :ok

      tables ->
        Prompt.status(
          :warn,
          "only counted, their values were not compared: #{Enum.join(tables, ", ")} " <>
            "(raise --checksum-max above their rows, for the --against report too)",
          opts
        )
    end
  end

  # --- shared -----------------------------------------------------------------------------------------------------

  defp parse_scope("instance"),
    do: {:ok, %{kind: :instance, org_id: nil, project_id: nil, env_id: nil}}

  defp parse_scope(text) do
    with [kind, id] <- String.split(text, ":", parts: 2),
         k when k != nil <- Enum.find([:org, :project, :env], &(to_string(&1) == kind)),
         {:ok, {prefix, _}} <- Ket.ID.decode(id),
         true <- prefix == %{org: "org", project: "prj", env: "env"}[k] do
      own = %{org: :org_id, project: :project_id, env: :env_id}[k]
      {:ok, Map.put(%{kind: k, org_id: nil, project_id: nil, env_id: nil}, own, id)}
    else
      _ -> {:error, "--scope: instance, org:<org_…>, project:<prj_…> or env:<env_…>"}
    end
  end

  defp repo(opts) do
    case Ket.CLI.ensure_repo(opts[:boot] || []) do
      :ok -> :ok
      {:error, message} -> {:error, Ket.Error.new(:unavailable, message)}
    end
  end

  # the configured analytics database, opened by this process (nil without one); opts[:analytics] in tests
  defp analytics_side(opts, role) do
    boot = opts[:boot] || []

    cond do
      Keyword.has_key?(opts, :analytics) ->
        opts[:analytics]

      boot[:analytics_db] == nil ->
        nil

      true ->
        Ket.CLI.ensure_started([:ch])
        if role == :target, do: Migrate.migrate_target(boot)

        case Migrate.connect(boot, role) do
          {:ok, side} -> side
          {:error, _} -> nil
        end
    end
  end

  defp source(src, env) do
    if URL.remote?(src) do
      with {:ok, s3, key} <- URL.parse(src, env), do: {:ok, {:remote, s3, key}}
    else
      path(src)
    end
  end

  defp path("file://" <> rest), do: {:ok, URI.decode(rest)}

  defp path(src) do
    if src =~ ~r/\A[a-z][a-z0-9+.-]*:\/\//,
      do:
        {:error,
         "#{src}: local files, file://, s3://, r2:// and hf://buckets/ URLs can be read here"},
      else: {:ok, src}
  end

  defp command("inspect", {:remote, s3, key}, flags, env, opts) do
    case URL.region(s3, key) do
      {:ok, region} -> command("inspect", {:binary, region}, flags, env, opts)
      {:error, e} -> failed(e, opts)
    end
  end

  # a temp file named by the CLI itself
  # sobelow_skip ["Traversal.FileModule"]
  defp command("verify", {:remote, s3, key}, flags, env, opts) do
    tmp = Path.join(System.tmp_dir!(), "ket-verify-#{System.unique_integer([:positive])}.ketbak")

    try do
      case URL.download(s3, key, tmp) do
        {:ok, _} -> command("verify", tmp, flags, env, opts)
        {:error, e} -> failed(e, opts)
      end
    after
      File.rm(tmp)
    end
  end

  defp command("inspect", path, flags, _env, opts) do
    case Format.read_header(path, allow_dev_format: flags[:allow_dev_format]) do
      {:ok, info} ->
        header = Format.public_header(info.header)

        if flags[:json] do
          IO.puts(Jason.encode!(%{format_version: info.version, header: header}, pretty: true))
        else
          Prompt.status(:ok, "format #{info.version}, auth #{header["auth"]}", opts)
          IO.puts(Jason.encode!(header, pretty: true))
        end

        0

      {:error, e} ->
        failed(e, opts)
    end
  end

  defp command("verify", path, flags, env, opts) do
    verify_opts = [
      deep: flags[:deep] == true,
      allow_dev_format: flags[:allow_dev_format],
      passphrase: blank_nil(env["KET_BACKUP_PASSPHRASE"])
    ]

    case verify(path, verify_opts, opts) do
      {:ok, report} ->
        print_report(report, flags, opts)
        0

      {:error, e} ->
        failed(e, opts)
    end
  end

  # a deep read that has no key but a passphrase recipient asks for the passphrase once
  defp verify(path, verify_opts, opts) do
    case {Format.verify(path, verify_opts), verify_opts[:passphrase]} do
      {{:error, %{code: :backup_key_failed, details: %{reason: "no_key", passphrase: true}}}, nil} ->
        case Prompt.password("Backup passphrase", opts) do
          {:ok, pw} when pw != "" ->
            Format.verify(path, Keyword.put(verify_opts, :passphrase, pw))

          _ ->
            Format.verify(path, verify_opts)
        end

      {result, _} ->
        result
    end
  end

  defp print_report(report, flags, opts) do
    if flags[:json] do
      IO.puts(Jason.encode!(report, pretty: true))
    else
      checked =
        if report.deep,
          do: "processedHash, #{report.entries} entries, the manifest and rawHash match",
          else: "processedHash matches"

      Prompt.status(:ok, "#{report.header["backupId"]}: #{checked}", opts)

      case report.auth do
        :verified -> Prompt.status(:ok, "header authenticated", opts)
        :unverified -> Prompt.status(:warn, "header not verified: #{report.reason}", opts)
        :unauthenticated -> Prompt.status(:warn, "header not authenticated", opts)
      end
    end
  end

  defp failed(%Ket.Error{} = e, opts) do
    Prompt.error(e, opts)
    exit_code(e.code)
  end

  defp exit_code(code)
       when code in [:backup_format_too_new, :backup_format_unknown, :backup_critical_unknown],
       do: 5

  defp exit_code(:backup_schema_too_new), do: 5
  defp exit_code(:backup_key_failed), do: 4
  defp exit_code(code) when code in [:backup_hash_mismatch, :restore_mismatch], do: 3
  defp exit_code(code) when code in [:not_found, :invalid_input], do: 2
  defp exit_code(_), do: 1

  defp usage_error(message, opts) do
    Prompt.status(
      :error,
      message,
      Keyword.put_new(opts, :fix, "`ket help backup` lists the flags")
    )

    2
  end

  defp blank_nil(nil), do: nil
  defp blank_nil(s), do: if(String.trim(s) == "", do: nil, else: s)
end
