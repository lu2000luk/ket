defmodule Ket.CLI do
  @moduledoc """
  The `ket` command surface (11 §9): `bin/ket-entry` (the image's entrypoint) runs the release's built-in commands
  (`start`, `eval`, `remote`, `rpc`, ...) itself and every other command as
  `bin/ket eval 'Ket.CLI.main(System.argv())' <args>`, so `docker run <image> doctor` works like `ket doctor`.

  Commands: `migrate` (`Ket.CLI.Migrate`), `schema up|status`, `doctor` (`Ket.CLI.Doctor`), `secrets put|list|rm`
  (`Ket.CLI.Secrets`), `backup create|list|inspect|verify|restore|check` (`Ket.CLI.Backup`), `admin create <email>`, `analytics freeze|unfreeze|status` (through the running node,
  `Ket.CLI.Remote`), `railway node-name` (`Ket.CLI.Railway`), `setup`, `version`, `help [command]`.

  A command starts only what it needs (the app DB repo, the analytics client), never the `:ket` application, its
  listeners or roles. A config error (kept by config/runtime.exs under `bin/ket eval`) stops the commands that need
  the config with that message; `help`, `version`, `setup` and `secrets` work without it.

  Exit codes: 0 ok, 1 failed, 2 usage error.
  """
  use Boundary,
    deps: [
      Ket.Accounts,
      Ket.Analytics,
      Ket.Backups,
      Ket.Boot,
      Ket.Cluster,
      Ket.Config,
      Ket.Error,
      Ket.ID,
      Ket.ObjectStore,
      Ket.Repo
    ],
    exports: [Prompt, Standalone]

  alias Ket.CLI.{Backup, Doctor, Migrate, Prompt, Railway, Remote, Secrets}

  @commands [
    {"migrate", "<from> <to> [flags]",
     "copy an install between app-DB or analytics kinds (`ket help migrate`)"},
    {"schema", "up | status",
     "apply the app DB and analytics schema migrations / list pending versions"},
    {"doctor", "[--offline] [--json]", "check the host, the config and the databases"},
    {"secrets", "put <NAME> | list | rm <NAME> [--yes]",
     "manage the files of KET_SECRETS_DIR (values from stdin)"},
    {"admin",
     "create <email> [--org SLUG] [--project SLUG] [--name NAME] [--password-file F] [--reset]",
     "create an org owner (password prompted, or read from a file)"},
    {"analytics", "freeze | unfreeze | status", "the analytics write freeze of the running node"},
    {"backup",
     "create [--scope S] [--to URL] | list [--from URL] | inspect <file> | verify <file> [--deep] | " <>
       "restore <file|url> [--mode dry_run|empty|replace] [--scope S] [--resume RST] [--yes] | " <>
       "check [--against REPORT]",
     "back up (stopped instance or through the node), list a destination, read or check a .ketbak file, restore it, compare the restored instance"},
    {"railway", "node-name [--client]",
     "this Railway replica's node name, distribution flags and cookie (bin/ket-entry runs it)"},
    {"setup", "", "where the setup CLI is and how to run it"},
    {"version", "", "print the Ket version"},
    {"help", "[command]", "this help"}
  ]

  @builtins ~w(start start_iex daemon daemon_iex eval rpc remote stop restart pid)

  @doc "Entry point of `bin/ket-entry`: runs `argv` and halts the VM with the exit code."
  @spec main([String.t()]) :: no_return
  def main(argv) do
    code = run(argv)
    System.halt(code)
  end

  @doc """
  Runs one command and returns its exit code. Options (tests): `:boot` (default the `:ket, :boot` config),
  `:config_error`, `:env` (default `System.get_env/0`), plus the `Ket.CLI.Prompt` options.
  """
  @spec run([String.t()], keyword) :: non_neg_integer
  def run(argv, opts \\ []) do
    opts =
      opts
      |> Keyword.put_new_lazy(:boot, fn -> Application.get_env(:ket, :boot) end)
      |> Keyword.put_new_lazy(:config_error, fn -> Application.get_env(:ket, :config_error) end)
      |> Keyword.put_new_lazy(:env, &System.get_env/0)

    dispatch(argv, opts)
  end

  defp dispatch([], opts), do: help([], opts)
  defp dispatch([h | rest], opts) when h in ["help", "--help", "-h"], do: help(rest, opts)
  defp dispatch([v], _opts) when v in ["version", "--version"], do: version()
  defp dispatch(["setup" | _], _opts), do: setup()
  defp dispatch(["secrets" | rest], opts), do: Secrets.run(rest, secrets_env(opts), opts)
  defp dispatch(["doctor" | rest], opts), do: Doctor.run(rest, opts)
  defp dispatch(["migrate" | rest], opts), do: Migrate.run(rest, opts)
  defp dispatch(["backup" | rest], opts), do: backup(rest, opts)
  defp dispatch(["railway" | rest], opts), do: Railway.run(rest, opts)

  defp dispatch([cmd | _], opts) when cmd in @builtins do
    Prompt.status(
      :error,
      "#{cmd} is a release command: run it as `ket #{cmd}` through bin/ket-entry or bin/ket",
      opts
    )

    2
  end

  defp dispatch([cmd | rest], opts) when cmd in ["schema", "admin", "analytics"] do
    case opts[:config_error] do
      nil -> configured(cmd, rest, opts)
      message -> config_failed(message, opts)
    end
  end

  defp dispatch([cmd | _], opts) do
    Prompt.status(
      :error,
      "unknown command #{inspect(cmd)}",
      Keyword.put(opts, :fix, "run `ket help` for the list of commands")
    )

    2
  end

  # KET_SECRETS_DIR as parsed (normalized) when the config loaded, else straight from the env
  defp secrets_env(opts) do
    case opts[:boot][:secrets_dir] do
      nil -> opts[:env]
      dir -> Map.put(opts[:env], "KET_SECRETS_DIR", dir)
    end
  end

  # KET_BACKUP_PASSPHRASE may come from KET_SECRETS_DIR (13 §9)
  defp backup(args, opts) do
    case Ket.Config.with_secrets_dir(secrets_env(opts)) do
      {:ok, env} -> Backup.run(args, env, opts)
      {:error, message} -> config_failed(message, opts)
    end
  end

  defp config_failed(message, opts) do
    Prompt.status(
      :error,
      "invalid configuration: " <> message,
      Keyword.merge(opts,
        why:
          "commands read the same variables as the server, from the environment or KET_SECRETS_DIR",
        fix:
          "correct the variable named above. With compose, run commands as " <>
            "`docker compose run --rm --no-deps ket <command>` so they get the server's variables"
      )
    )

    1
  end

  defp configured("schema", ["up"], opts) do
    with :ok <- repo_if_set(opts) do
      ensure_started([:ch])
      Ket.Boot.migrate_now(opts[:boot])
      Prompt.status(:ok, "schema migrations applied", opts)
      0
    end
  end

  defp configured("schema", ["status"], opts) do
    with :ok <- repo_if_set(opts) do
      ensure_started([:ch])
      results = Ket.Boot.pending(opts[:boot])
      Enum.each(results, &print_pending(&1, opts))
      if Enum.any?(results, &match?({_, {:error, _}}, &1)), do: 1, else: 0
    end
  end

  defp configured("admin", ["create", email | flags], opts), do: admin_create(email, flags, opts)

  defp configured("analytics", [sub], opts) when sub in ["freeze", "unfreeze", "status"],
    do: analytics(sub, opts)

  defp configured(cmd, _args, opts) do
    {_, usage, _} = List.keyfind(@commands, cmd, 0)
    Prompt.status(:error, "usage: ket #{cmd} #{usage}", opts)
    2
  end

  defp print_pending({store, {:ok, []}}, opts),
    do: Prompt.status(:ok, "#{store}: up to date", opts)

  defp print_pending({store, {:ok, versions}}, opts),
    do:
      Prompt.status(
        :warn,
        "#{store}: #{length(versions)} pending: #{Enum.join(versions, ", ")}",
        opts
      )

  defp print_pending({store, {:error, reason}}, opts),
    do:
      Prompt.status(
        :error,
        "#{store}: unreachable (#{inspect(reason)})",
        Keyword.put(
          opts,
          :fix,
          "check that the database runs and that its URL and password are right: `ket doctor`"
        )
      )

  defp repo_if_set(opts) do
    if opts[:boot][:app_db_url] do
      case ensure_repo(opts[:boot], opts) do
        :ok -> :ok
        {:error, message} -> config_failed(message, opts)
      end
    else
      :ok
    end
  end

  # --- admin ------------------------------------------------------------------------------------------------------

  @admin_switches [
    org: :string,
    project: :string,
    name: :string,
    password_file: :string,
    reset: :boolean
  ]

  defp admin_create(email, flags, opts) do
    case OptionParser.parse(flags, strict: @admin_switches) do
      {parsed, [], []} ->
        with :ok <- ensure_repo(opts[:boot], opts) |> or_fail(opts),
             {:ok, password} <- admin_password(parsed, opts) do
          create_admin(email, password, parsed, opts)
        end

      _ ->
        configured("admin", [], opts)
    end
  end

  defp create_admin(email, password, parsed, opts) do
    case Ket.Accounts.create_admin(
           email,
           password,
           Keyword.take(parsed, [:org, :project, :name, :reset])
         ) do
      {:ok, %{member: m, org: org, project: project, created: created?}} ->
        verb = if created?, do: "created", else: "updated"
        in_project = if project, do: ", project #{project.slug}", else: ""
        Prompt.status(:ok, "#{m.email} #{verb}, owner of org #{org.slug}#{in_project}", opts)
        0

      {:error, e} ->
        Prompt.error(e, opts)
        1
    end
  end

  # sobelow_skip ["Traversal.FileModule"]
  defp admin_password(parsed, opts) do
    case parsed[:password_file] do
      nil ->
        prompt_password(opts)

      file ->
        case File.read(file) do
          {:ok, pw} ->
            {:ok, pw |> String.replace_suffix("\n", "") |> String.replace_suffix("\r", "")}

          {:error, reason} ->
            fail(
              "cannot read #{file} (#{:file.format_error(reason)})",
              Keyword.put(
                opts,
                :fix,
                "pass a file this user can read, or leave out --password-file to be asked"
              )
            )
        end
    end
  end

  defp prompt_password(opts) do
    with {:ok, pw} <- Prompt.password("Password (12+ characters)", opts),
         {:ok, again} <- confirm_password(opts) do
      if again in [pw, :piped],
        do: {:ok, pw},
        else: fail("the passwords differ", Keyword.put(opts, :fix, "run the command again"))
    else
      :eof ->
        fail(
          "no password given",
          Keyword.put(
            opts,
            :fix,
            "run it in a terminal (`docker exec -it`), pipe the password in, or pass --password-file"
          )
        )
    end
  end

  # piped stdin carries the password once
  defp confirm_password(opts) do
    if Prompt.tty?(opts), do: Prompt.password("Repeat it", opts), else: {:ok, :piped}
  end

  # --- analytics freeze -------------------------------------------------------------------------------------------

  # the write freeze lives in the running node (11 §10.5, #200): `Ket.Analytics.Freeze.freeze/1`, `unfreeze/1`
  # (argument: who asked) and `status/0`
  @freeze Ket.Analytics.Freeze

  defp analytics(sub, opts) do
    {fun, args} =
      case sub do
        "status" -> {:status, []}
        "freeze" -> {:freeze, ["cli"]}
        "unfreeze" -> {:unfreeze, ["cli"]}
      end

    case Remote.call(opts[:env], @freeze, fun, args) do
      {:ok, result} when result in [:ok, true] ->
        Prompt.status(:ok, "analytics #{sub}: done", opts)
        0

      {:ok, {:error, reason}} ->
        fail("analytics #{sub}: #{inspect(reason)}", opts)

      {:ok, result} ->
        IO.puts(inspect(result, pretty: true))
        0

      {:error, message} ->
        Remote.unreachable("analytics #{sub}: #{message}", opts)
    end
  end

  # --- help, version, setup ---------------------------------------------------------------------------------------

  defp help(["migrate" | _], _opts) do
    IO.write(Migrate.usage())
    0
  end

  defp help([cmd | _], opts) do
    case List.keyfind(@commands, cmd, 0) do
      {_, usage, text} ->
        IO.puts("ket #{cmd} #{usage}\n  #{text}")
        0

      nil ->
        dispatch([cmd], opts)
    end
  end

  defp help([], _opts) do
    lines =
      Enum.map(@commands, fn {cmd, usage, text} ->
        ["  ", String.pad_trailing("#{cmd} #{usage}", 44), "  ", text, "\n"]
      end)

    IO.write([
      "usage: ket <command> [args]\n\nKet commands:\n",
      lines,
      "\nRelease commands: start, start_iex, daemon, daemon_iex, eval EXPR, rpc EXPR, remote, stop, restart, pid,\n",
      "version (bin/ket). In Docker: docker run --rm -it <image> <command>; for the running container\n",
      "docker exec -it ket /opt/ket/bin/ket-entry <command>.\n"
    ])

    0
  end

  defp version do
    IO.puts("ket #{Application.spec(:ket, :vsn)}")
    0
  end

  defp setup do
    IO.puts("""
    ket-setup installs and upgrades Ket on a Docker host; it needs the host's Docker, so it cannot run inside this
    container. Download the ket-setup binary for your OS from the release artifacts (packages/setup-cli,
    docs/plan/11-analytics-backends-and-install.md §12) and run it on the host:

      ./ket-setup            interactive install
      ./ket-setup --bill bill.toml   unattended install or upgrade from a saved bill.toml
    """)

    0
  end

  # --- starting what a command needs ------------------------------------------------------------------------------

  @doc false
  # The app DB repo for a CLI command, unless one already runs (tests, `ket` inside a booted node).
  @spec ensure_repo(keyword, keyword) :: :ok | {:error, String.t()}
  def ensure_repo(boot, _opts \\ []) do
    cond do
      repo_running?() ->
        :ok

      boot[:app_db_url] == nil ->
        {:error, "KET_APP_DB_URL is not set"}

      true ->
        start_repo(boot[:app_db_url])
    end
  end

  defp repo_running? do
    Process.whereis(Ket.Repo.impl()) != nil
  rescue
    ArgumentError -> false
  end

  defp start_repo(url) do
    ensure_started([:ecto_sql, :postgrex, :ecto_libsql])

    case Ket.Repo.start_link(url: url, pool_size: 2) do
      {:ok, _} -> :ok
      {:error, {:already_started, _}} -> :ok
      {:error, reason} -> {:error, "cannot start the app DB repo: #{inspect(reason)}"}
    end
  rescue
    e in ArgumentError -> {:error, Exception.message(e)}
  end

  @doc false
  @spec ensure_started([atom]) :: :ok
  def ensure_started(apps) do
    Enum.each(apps, &Application.ensure_all_started/1)
  end

  defp or_fail(:ok, _opts), do: :ok
  defp or_fail({:error, message}, opts), do: config_failed(message, opts)

  defp fail(message, opts) do
    Prompt.status(:error, message, opts)
    1
  end
end
