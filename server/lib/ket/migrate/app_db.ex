defmodule Ket.Migrate.AppDB do
  @moduledoc """
  `ket migrate <turso|sqlite|postgres> <turso|sqlite|postgres>` (11 §10): asks or takes both sides' connection,
  tests each, checks the preconditions (no node heartbeat or migrate lock on either side, the source at this build's
  schema version, the target empty or holding a checkpoint of the run), migrates the target's schema, shows the plan,
  copies with per-table progress (`Ket.Migrate.AppDB.Copy`), verifies and prints the env change to switch. Never
  writes to or deletes the source.

  Options (tests): the `Ket.CLI.Prompt` ones, `:boot` and `:env` (prefill), `:on_batch` (called after each committed
  batch with `{table, rows_done}`; raising there interrupts the run like a crash).
  """

  alias Ket.CLI.Prompt
  alias Ket.Migrate.AppDB.{Conn, Copy}

  @default_batch 2_000
  # the app DB path inside a ket-setup install (KET_DATA_DIR default, app.db)
  @setup_sqlite "/var/lib/ket/app.db"

  @doc "Runs the plan; returns the exit code."
  @spec run(map, keyword) :: non_neg_integer
  def run(%{from: from, to: to, opts: flags}, opts) do
    Ket.CLI.ensure_started([:ecto_sql, :postgrex, :ecto_libsql])
    device = if flags[:json], do: :stderr, else: :stdio

    opts =
      Keyword.merge(opts,
        interactive: Prompt.tty?(opts),
        yes_bill: flags[:yes] == true,
        device: device
      )

    prefill = prefill(from, to, opts)

    # --verify-only never creates the target
    to_opts = Keyword.put(opts, :create, flags[:verify_only] != true)

    result =
      with {:ok, src} <- side(:from, from, flags, prefill[:from], opts) do
        try do
          with {:ok, dst} <- side(:to, to, flags, prefill[:to], to_opts) do
            try do
              migrate(src, dst, flags, opts)
            after
              Conn.close(dst)
            end
          end
        after
          Conn.close(src)
        end
      end

    exit_code(result, opts)
  rescue
    e -> exit_code({:error, 1, "failed: " <> Exception.message(e)}, opts)
  end

  defp exit_code(code, _opts) when is_integer(code), do: code

  defp exit_code({:error, code, message}, opts) do
    Prompt.status(:error, "ket migrate: " <> message, opts)
    code
  end

  # --- sides ----------------------------------------------------------------------------------------------------------

  # the configured KET_APP_DB_URL fills the first side of its kind
  defp prefill(from, to, opts) do
    url = opts[:boot][:app_db_url] || Map.get(opts[:env] || %{}, "KET_APP_DB_URL")

    cond do
      url == nil -> %{}
      kind_of(url) == from -> %{from: url}
      kind_of(url) == to -> %{to: url}
      true -> %{}
    end
  end

  @doc false
  @spec kind_of(String.t()) :: String.t() | nil
  def kind_of(url) do
    case URI.parse(url).scheme do
      "file" -> "sqlite"
      s when s in ["libsql", "libsql+replica"] -> "turso"
      s when s in ["postgres", "postgresql"] -> "postgres"
      _ -> nil
    end
  end

  defp side(which, kind, flags, prefill, opts) do
    with {:ok, url} <- url(which, kind, flags, prefill, opts),
         {:ok, url} <- with_password(url, kind, flag(flags, which, :password_file)) do
      if kind_of(url) == kind,
        do: connect(which, kind, url, flags, prefill, opts),
        else: {:error, 2, "the #{which} URL is not a #{kind} URL"}
    end
  end

  defp url(which, kind, flags, prefill, opts) do
    cond do
      flag(flags, which, :url) -> {:ok, flag(flags, which, :url)}
      opts[:interactive] -> ask(which, kind, prefill, opts)
      prefill -> {:ok, prefill}
      true -> {:error, 2, "--#{which}-url is required without a terminal to ask"}
    end
  end

  defp connect(which, kind, url, flags, prefill, opts) do
    case Conn.open(kind, url, create: opts[:create]) do
      {:ok, conn} ->
        Prompt.status(:ok, "#{which} #{kind}: connected (#{conn.version}) #{redact(url)}", opts)
        {:ok, conn}

      {:error, message} ->
        Prompt.status(:error, "#{which} #{kind}: #{message}", opts)

        if opts[:interactive] and flag(flags, which, :url) == nil,
          do: side(which, kind, flags, prefill, opts),
          else: {:error, 1, "cannot connect to the #{which} side"}
    end
  end

  defp flag(flags, :from, :url), do: flags[:from_url]
  defp flag(flags, :to, :url), do: flags[:to_url]
  defp flag(flags, :from, :password_file), do: flags[:from_password_file]
  defp flag(flags, :to, :password_file), do: flags[:to_password_file]

  defp with_password(url, _kind, nil), do: {:ok, url}

  # the operator names the file on their own command line
  # sobelow_skip ["Traversal.FileModule"]
  defp with_password(url, kind, file) do
    case File.read(file) do
      {:ok, text} -> {:ok, put_secret(url, kind, String.trim_trailing(text, "\n"))}
      {:error, reason} -> {:error, 2, "cannot read #{file}: #{:file.format_error(reason)}"}
    end
  end

  defp put_secret(url, "postgres", secret) do
    uri = URI.parse(url)
    user = (uri.userinfo || "") |> String.split(":", parts: 2) |> hd()
    URI.to_string(%{uri | userinfo: "#{user}:#{URI.encode_www_form(secret)}"})
  end

  defp put_secret(url, "turso", secret) do
    uri = URI.parse(url)
    query = uri.query |> Kernel.||("") |> URI.decode_query() |> Map.put("authToken", secret)
    URI.to_string(%{uri | query: URI.encode_query(query)})
  end

  defp put_secret(url, _kind, _secret), do: url

  @doc "`url` with its password, bare-token userinfo and secret query params masked (`Ket.Config`'s rules)."
  @spec redact(String.t()) :: String.t()
  defdelegate redact(url), to: Ket.Config, as: :redact_url

  # --- interactive fields (11 §10.2) --------------------------------------------------------------------------------

  defp ask(which, kind, prefill, opts) do
    IO.puts(Prompt.paint("#{which}: #{kind}", :cyan, opts))
    fields(kind, prefill && URI.parse(prefill), opts)
  end

  defp fields("sqlite", uri, opts) do
    default = (uri && uri.path) || Path.join(opts[:boot][:data_dir] || "/var/lib/ket", "app.db")

    with {:ok, path} <- answer(Prompt.text("file path", [default: default] ++ opts)),
         do: {:ok, "file:" <> path}
  end

  defp fields("turso", uri, opts) do
    query = URI.decode_query((uri && uri.query) || "")
    host = uri && URI.to_string(%{uri | scheme: "libsql", query: nil})

    with {:ok, url} <-
           answer(Prompt.text("URL (libsql://…)", [default: host, validate: &libsql/1] ++ opts)),
         {:ok, token} <- secret("auth token", query["authToken"], opts),
         {:ok, path} <-
           answer(
             Prompt.text(
               "embedded replica path (empty: none)",
               [default: query["path"] || ""] ++ opts
             )
           ) do
      base = URI.parse(url)

      {:ok,
       if(path == "",
         do: URI.to_string(%{base | query: URI.encode_query(%{"authToken" => token})}),
         else:
           URI.to_string(%{
             base
             | scheme: "libsql+replica",
               query: URI.encode_query(%{"authToken" => token, "path" => path})
           })
       )}
    end
  end

  defp fields("postgres", uri, opts) do
    with {:ok, host} <-
           answer(Prompt.text("URL or host", [default: (uri && uri.host) || "127.0.0.1"] ++ opts)) do
      if String.contains?(host, "://"), do: {:ok, host}, else: pg_fields(host, uri, opts)
    end
  end

  defp pg_fields(host, uri, opts) do
    [user, pass] = ((uri && uri.userinfo) || "ket:") |> String.split(":", parts: 2) |> pad()
    insecure? = Map.get(opts[:env] || %{}, "KET_ALLOW_INSECURE_DB") in ["1", "true"]
    modes = if insecure?, do: ["require", "disable"], else: ["require"]

    with {:ok, port} <-
           answer(Prompt.text("port", [default: to_string((uri && uri.port) || 5432)] ++ opts)),
         {:ok, db} <- answer(Prompt.text("database", [default: pg_db(uri)] ++ opts)),
         {:ok, user} <- answer(Prompt.text("user", [default: URI.decode_www_form(user)] ++ opts)),
         {:ok, pass} <- secret("password", pass != "" && URI.decode_www_form(pass), opts),
         {:ok, mode} <- answer(Prompt.select("sslmode", modes, opts)) do
      ssl = if mode == "require", do: "?ssl=true", else: ""
      userinfo = URI.encode_www_form(user) <> ":" <> URI.encode_www_form(pass)
      {:ok, "postgres://#{userinfo}@#{host}:#{port}/#{db}#{ssl}"}
    end
  end

  defp pad([user]), do: [user, ""]
  defp pad(pair), do: pair

  defp pg_db(%URI{path: "/" <> db}) when db != "", do: db
  defp pg_db(_uri), do: "ket"

  defp libsql(url) do
    if String.starts_with?(url, "libsql://"), do: :ok, else: {:error, "starts with libsql://"}
  end

  # a prefilled secret is kept on an empty answer and never shown
  defp secret(label, current, opts) when is_binary(current) and current != "" do
    with {:ok, value} <- answer(Prompt.password(label <> " (empty keeps the current one)", opts)),
         do: {:ok, if(value == "", do: current, else: value)}
  end

  defp secret(label, _current, opts), do: answer(Prompt.password(label, opts))

  defp answer({:ok, value}), do: {:ok, value}
  defp answer(:eof), do: {:error, 2, "input ended"}

  # --- the run --------------------------------------------------------------------------------------------------------

  defp migrate(src, dst, flags, opts) do
    with :ok <- distinct(src, dst),
         :ok <- idle(src, "source"),
         :ok <- idle(dst, "target"),
         :ok <- source_current(src),
         :ok <- if(flags[:verify_only], do: :ok, else: Conn.migrate(dst)),
         {:ok, specs} <- specs(src, dst, flags) do
      batch = flags[:batch_rows] || @default_batch

      if flags[:verify_only] do
        verify(src, dst, specs, batch, opts)
      else
        Copy.ensure_runs(dst)
        copy(src, dst, specs, batch, flags, opts)
      end
    end
  end

  # by identity, not URL text: `--restart` on two spellings of one database would empty the source
  defp distinct(src, dst) do
    if Conn.identity(src) == Conn.identity(dst),
      do: {:error, 2, "source and target are the same database"},
      else: :ok
  end

  defp idle(conn, label) do
    Conn.use_repo(conn)

    case Ket.Boot.in_use(conn.repo) do
      nil -> :ok
      why -> {:error, 1, "the #{label} is in use: #{why}"}
    end
  end

  defp source_current(src) do
    case Conn.pending(src) do
      {:ok, []} -> :ok
      {:ok, _} -> {:error, 1, "the source schema is behind this build: run `ket schema up` first"}
      {:error, message} -> {:error, 1, message}
    end
  end

  defp specs(src, dst, flags) do
    case Copy.plan(Conn.tables(src), Conn.tables(dst), flags[:tables]) do
      {:ok, specs} -> {:ok, specs}
      {:error, message} -> {:error, 1, message}
    end
  end

  defp copy(src, dst, specs, batch, flags, opts) do
    state = Copy.run_state(dst)
    counts = Map.new(specs, &{&1.name, Copy.count(src, &1.name, &1.filter)})

    with {:ok, run, state} <- target_state(dst, specs, state, flags, opts),
         :ok <- unchanged(state, counts),
         :ok <- disk(src, dst),
         :ok <- plan_screen(src, dst, specs, counts, batch, state, flags, opts) do
      Copy.fingerprint(dst, run, counts)
      Copy.copy(src, dst, specs, run, state, batch, progress(counts, flags, opts))

      # a node started on the source mid-copy would leave a torn copy that sampled verify can miss
      with :ok <- idle(src, "source"),
           do: verify(src, dst, specs, batch, opts) |> finish(dst, flags, opts)
    end
  end

  # a resumed run copies after its cursors: a source that changed in between would lose rows below them
  defp unchanged(state, counts) do
    case state[Copy.source_key()] do
      %{last_key: before} when is_map(before) ->
        changed = for {t, n} <- before, Map.has_key?(counts, t), counts[t] != n, do: t

        if changed == [],
          do: :ok,
          else:
            {:error, 1,
             "the source changed since the run started (row counts differ in: " <>
               Enum.join(Enum.sort(changed), ", ") <> "): pass --restart"}

      _ ->
        :ok
    end
  end

  defp target_state(dst, specs, state, flags, opts) do
    cond do
      flags[:restart] ->
        with :ok <- confirm_restart(dst, flags, opts) do
          Copy.truncate(dst, specs)
          {:ok, new_run(), %{}}
        end

      state != nil ->
        {run, tables} = state

        Prompt.status(
          :info,
          "resuming run #{run} (#{tables_done(tables)} tables done)",
          opts
        )

        {:ok, run, tables}

      Copy.target_rows(dst, specs) > 0 ->
        {:error, 1, "the target holds Ket rows and no checkpoint: empty it or pass --restart"}

      true ->
        {:ok, new_run(), %{}}
    end
  end

  # the checkpoint's own rows (#fixups, #source) are not tables
  defp tables_done(tables),
    do: Enum.count(tables, fn {t, s} -> s.done and not String.starts_with?(t, "#") end)

  defp new_run, do: Base.encode16(:crypto.strong_rand_bytes(6), case: :lower)

  defp confirm_restart(dst, flags, opts) do
    cond do
      flags[:yes] ->
        :ok

      not opts[:interactive] ->
        {:error, 2, "--restart without a terminal needs --yes"}

      true ->
        label = "Type #{dst.kind} to empty the target's Ket tables and start over"

        case Prompt.text(label, opts) do
          {:ok, answer} when answer == dst.kind -> :ok
          _ -> {:error, 1, "restart not confirmed"}
        end
    end
  end

  # SQLite targets need free space for the copy: 1.5 × the source size (11 §10.3)
  defp disk(src, %{dialect: :sqlite, url: "file:" <> path}) do
    need = div(Conn.size(src) * 3, 2)

    case free_bytes(Path.dirname(path)) do
      free when is_integer(free) and free < need ->
        {:error, 1, "#{fmt(free)} bytes free next to #{path}, the copy needs about #{fmt(need)}"}

      _ ->
        :ok
    end
  end

  defp disk(_src, _dst), do: :ok

  defp free_bytes(dir) do
    case System.cmd("df", ["-Pk", dir], stderr_to_stdout: true) do
      {out, 0} ->
        with [_, line | _] <- String.split(out, "\n", trim: true),
             [_, _, _, avail | _] <- String.split(line),
             {kb, ""} <- Integer.parse(avail),
             do: kb * 1024,
             else: (_ -> nil)

      _ ->
        nil
    end
  rescue
    ErlangError -> nil
  end

  defp plan_screen(src, dst, specs, counts, batch, state, flags, opts) do
    say(
      flags,
      "\nPlan: #{src.kind} → #{dst.kind}, #{length(specs)} tables, batches of #{fmt(batch)} rows"
    )

    say(flags, "source size about #{fmt(Conn.size(src))} bytes")

    for s <- specs do
      done = if state[s.name][:done], do: "  done", else: ""

      say(
        flags,
        "  #{String.pad_trailing(s.name, 32)} #{String.pad_leading(fmt(counts[s.name]), 14)}#{done}"
      )
    end

    say(flags, "target: " <> if(state == %{}, do: "empty", else: "resuming"))

    cond do
      flags[:yes] -> :ok
      not opts[:interactive] -> {:error, 2, "without a terminal pass --yes to proceed"}
      Prompt.confirm("Proceed?", opts) == {:ok, true} -> :ok
      true -> {:error, 1, "cancelled"}
    end
  end

  # with --json stdout carries only the JSON lines
  defp say(flags, text), do: IO.puts(if(flags[:json], do: :stderr, else: :stdio), text)

  # one line per table, redrawn on a terminal; `--json`: one object per second and per finished table
  defp progress(counts, flags, opts) do
    json? = flags[:json] == true

    # redraws only when stdout itself is a terminal (`ket migrate … > log` from a shell writes plain lines)
    stdout? = Keyword.get_lazy(opts, :tty, fn -> Keyword.get(:io.getopts(), :stdout, false) end)
    tty? = opts[:interactive] and stdout? and not json?

    fn
      {:table, name, done} ->
        Process.put({__MODULE__, name}, {System.monotonic_time(:millisecond), done, 0})

      {:batch, name, done} ->
        if opts[:on_batch], do: opts[:on_batch].({name, done})
        report(name, done, counts[name], false, tty?, json?)

      {:done, name, done} ->
        report(name, done, counts[name], true, tty?, json?)
    end
  end

  defp report(name, done, total, final?, tty?, json?) do
    {start, from, last} = Process.get({__MODULE__, name})
    now = System.monotonic_time(:millisecond)
    rate = (done - from) * 1000 / max(now - start, 1)

    cond do
      json? and (final? or now - last >= 1000) ->
        Process.put({__MODULE__, name}, {start, from, now})

        IO.puts(
          Jason.encode!(%{
            table: name,
            rows: done,
            total: total,
            rows_per_s: round(rate),
            done: final?
          })
        )

      tty? ->
        IO.write(["\r\e[2K", line(name, done, total, rate)] ++ if(final?, do: ["\n"], else: []))

      final? and not json? ->
        IO.puts(line(name, done, total, rate))

      true ->
        :ok
    end
  end

  defp line(name, done, total, rate) do
    pct = if total > 0, do: div(done * 100, total), else: 100
    eta = if rate > 0, do: round((total - done) / rate), else: 0

    "#{String.pad_trailing(name, 28)} #{fmt(done)} / #{fmt(total)}  #{pct} %  #{fmt(round(rate))} rows/s  ETA #{eta}s"
  end

  defp verify(src, dst, specs, batch, opts) do
    case Copy.verify(src, dst, specs, batch) do
      [] ->
        Prompt.status(:ok, "verified #{length(specs)} tables (row counts and sampled rows)", opts)
        0

      bad ->
        for {t, why} <- bad, do: Prompt.status(:error, "verify #{t}: #{why}", opts)

        {:error, 3,
         "the target does not match the source in #{length(bad)} tables; nothing was deleted"}
    end
  end

  defp finish(0, dst, flags, opts) do
    say(flags, "\nSwitch the server to the new app DB and restart it:\n  " <> switch(dst))
    bill(dst, opts)
    0
  end

  defp finish(error, _dst, _flags, _opts), do: error

  # a file URL holds no secret; a masked password pasted into an env file would be wrong
  defp switch(%{kind: "sqlite", url: url}), do: "KET_APP_DB_URL=" <> url

  defp switch(dst) do
    "set KET_APP_DB_URL to the target URL (#{redact(dst.url)}, secret not shown); " <>
      "store it with `ket secrets put KET_APP_DB_URL`"
  end

  # the setup CLI's bill.toml (11 §12.4) in the working directory: its [app_db] table follows the target
  # bill.toml of the working directory, never a path from input
  # sobelow_skip ["Traversal.FileModule"]
  defp bill(dst, opts) do
    path = Path.join(opts[:cwd] || File.cwd!(), "bill.toml")

    with true <- File.exists?(path),
         true <- opts[:interactive] || opts[:yes_bill] == true,
         {:ok, true} <-
           if(opts[:yes_bill], do: {:ok, true}, else: Prompt.confirm("Update #{path}?", opts)) do
      # temp file + rename: an interrupted write never leaves a truncated bill.toml
      tmp = path <> ".tmp"
      File.write!(tmp, bill_update(File.read!(path), dst))
      File.rename!(tmp, path)
      Prompt.status(:ok, "bill.toml updated", opts)

      bill_hint(dst, opts)
    end

    :ok
  end

  @doc false
  # replaces the body of the [app_db] table (or appends one); secrets stay out of the file
  @spec bill_update(String.t(), Conn.t() | map) :: String.t()
  def bill_update(text, dst) do
    body =
      case dst do
        # ket-setup's SQLite is always app.db in its data volume: the table takes no other key
        %{kind: "sqlite"} ->
          ~s(kind = "sqlite")

        %{kind: kind} ->
          ~s(kind = "#{kind}"\nmanaged = false\nurl = { secret = "KET_APP_DB_URL", source = "pasted" })
      end

    lines = String.split(text, "\n")

    case Enum.find_index(lines, &Regex.match?(~r/^\s*\[\s*app_db\s*\]\s*(#.*)?$/, &1)) do
      nil ->
        String.trim_trailing(text) <> "\n\n[app_db]\n" <> body <> "\n"

      i ->
        rest = Enum.drop(lines, i + 1)
        next = Enum.find_index(rest, &String.starts_with?(String.trim(&1), "[")) || length(rest)
        tail = Enum.drop(rest, next)
        sep = if tail == [], do: [], else: [""]
        Enum.join(Enum.take(lines, i + 1) ++ [body] ++ sep ++ tail, "\n")
    end
  end

  defp bill_hint(%{kind: "sqlite", url: url}, opts) do
    if url |> String.trim_leading("file:") |> String.split("?") |> hd() != @setup_sqlite,
      do:
        Prompt.status(
          :warn,
          "ket-setup runs SQLite at #{@setup_sqlite}: move the migrated file there",
          opts
        )

    :ok
  end

  defp bill_hint(_dst, opts),
    do:
      Prompt.status(
        :info,
        "store the URL in the secrets volume: ket secrets put KET_APP_DB_URL",
        opts
      )

  defp fmt(n) when is_integer(n) do
    n
    |> Integer.to_string()
    |> String.reverse()
    |> String.replace(~r/(\d{3})(?=\d)/, "\\1,")
    |> String.reverse()
  end

  defp fmt(n), do: to_string(n)
end
