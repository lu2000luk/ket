defmodule Ket.CLI.Standalone do
  @moduledoc """
  The single-file binary (`ket-server`, Burrito, 11 §11, §9.2). Burrito's wrapper unpacks the release and boots it
  with `__BURRITO=1` and the binary's arguments as the VM's plain arguments; there is no `bin/ket` script, so
  `Ket.Application.start/2` asks `mode/1` what to do:

    * no arguments or `start`: the server (`start_distribution/2` first, so `ket-server remote` and
      `ket-server analytics freeze` reach it);
    * a release command (`eval EXPR`, `rpc EXPR`, `remote`, `stop`, `restart`, `pid`): mapped here to what the
      release script does, `rpc`/`remote`/`stop`/`restart`/`pid` through `Ket.CLI.Remote`;
    * any other `ket` command: `Ket.CLI.run/2`.

  `main/1` runs the command synchronously inside `start/2` and halts the VM, because Elixir's `start_cli` would
  otherwise read the arguments as script files once the boot finishes. `remote` keeps the VM in the shell.

  Burrito itself is a build-only dependency: the two runtime facts it would give (`__BURRITO`, the plain
  arguments) are read here directly.
  """

  alias Ket.CLI
  alias Ket.CLI.{Prompt, Remote}

  @server [[], ["start"]]

  @doc "True inside a Burrito binary (the wrapper sets `__BURRITO`)."
  @spec standalone?(map) :: boolean
  def standalone?(env \\ System.get_env()), do: Map.get(env, "__BURRITO") not in [nil, ""]

  @doc "The binary's arguments (the VM's plain arguments, after `-extra`)."
  @spec argv() :: [String.t()]
  def argv, do: Enum.map(:init.get_plain_arguments(), &List.to_string/1)

  @doc "`:server` for no arguments or `start`, else `{:command, argv}`."
  @spec mode([String.t()]) :: :server | {:command, [String.t()]}
  def mode(argv) when argv in @server, do: :server
  def mode(argv), do: {:command, argv}

  @doc "Whether config/runtime.exs should keep a config error for the command instead of halting."
  @spec cli?(map) :: boolean
  def cli?(env \\ System.get_env()), do: standalone?(env) and mode(argv()) != :server

  @doc "Runs `argv` and halts with its exit code; `remote` returns only when its shell ends the VM."
  @spec main([String.t()]) :: no_return
  def main(argv) do
    case run(argv) do
      :shell -> Process.sleep(:infinity)
      code -> System.halt(code)
    end
  end

  @doc """
  Runs one command; the exit code, or `:shell` once a remote shell is attached. Options as `Ket.CLI.run/2`.
  """
  @spec run([String.t()], keyword) :: non_neg_integer | :shell
  def run(argv, opts \\ []) do
    opts =
      opts
      |> Keyword.put_new_lazy(:env, &System.get_env/0)
      |> Keyword.put_new_lazy(:boot, fn -> Application.get_env(:ket, :boot) end)

    # every command (also `analytics freeze`, through Ket.CLI) finds the cookie and the node as the server does
    dispatch(argv, Keyword.put(opts, :env, remote_env(opts[:env], opts[:boot][:data_dir])))
  end

  defp dispatch(["eval", expr], opts), do: eval(expr, opts)
  defp dispatch(["rpc", expr], opts), do: remote_call(Code, :eval_string, [expr], opts)
  defp dispatch(["remote"], opts), do: remote_shell(opts)
  defp dispatch(["stop"], opts), do: remote_call(System, :stop, [], opts)
  defp dispatch(["restart"], opts), do: remote_call(:init, :restart, [], opts)
  defp dispatch(["pid"], opts), do: remote_call(System, :pid, [], opts)

  defp dispatch([cmd | _], opts) when cmd in ["eval", "rpc"] do
    Prompt.status(:error, "usage: ket-server #{cmd} EXPR", opts)
    2
  end

  defp dispatch([cmd | _], opts) when cmd in ["start_iex", "daemon", "daemon_iex"] do
    Prompt.status(
      :error,
      "#{cmd} is not available in the single-file binary: run `ket-server` under systemd or launchd, " <>
        "and `ket-server remote` for a shell",
      opts
    )

    2
  end

  defp dispatch(argv, opts), do: CLI.run(argv, opts)

  # the operator's own expression, as `bin/ket eval`; the result is not printed (same as the release script)
  # sobelow_skip ["RCE.CodeModule"]
  defp eval(expr, opts) do
    Code.eval_string(expr)
    0
  rescue
    e ->
      Prompt.status(:error, Exception.format(:error, e, __STACKTRACE__), opts)
      1
  end

  defp remote_call(mod, fun, args, opts) do
    case Remote.call(opts[:env], mod, fun, args) do
      {:ok, result} ->
        print_result(fun, result)
        0

      {:error, message} ->
        Prompt.status(:error, message, opts)
        1
    end
  end

  defp print_result(:pid, pid), do: IO.puts(pid)
  defp print_result(_fun, _result), do: :ok

  defp remote_shell(opts) do
    case Remote.connect(opts[:env]) do
      {:ok, target} ->
        :ok = :shell.start_interactive({target, {IEx, :start, []}})
        :shell

      {:error, message} ->
        Prompt.status(:error, message, opts)
        1
    end
  end

  @doc """
  `env` with the binary's distribution defaults: `KET_DATA_DIR` = `data_dir` (the parsed config's, where the
  cookie file lives, 11 §11) when unset, and node `ket@127.0.0.1` with long names unless `RELEASE_NODE` names a
  host or `RELEASE_DISTRIBUTION` asks for short names. The loopback name means a hostname that resolves to
  127.0.1.1 or a LAN address still reaches the loopback-only listener.
  """
  @spec remote_env(map, String.t() | nil) :: map
  def remote_env(env, data_dir) do
    env =
      if data_dir && blank?(env["KET_DATA_DIR"]),
        do: Map.put(env, "KET_DATA_DIR", data_dir),
        else: env

    node = String.trim(env["RELEASE_NODE"] || "")
    long? = blank?(env["RELEASE_DISTRIBUTION"]) or env["RELEASE_DISTRIBUTION"] == "name"

    if String.contains?(node, "@") or not long?,
      do: env,
      else:
        Map.merge(env, %{
          "RELEASE_NODE" => if(node == "", do: "ket", else: node) <> "@127.0.0.1",
          "RELEASE_DISTRIBUTION" => "name"
        })
  end

  defp blank?(v), do: v in [nil, ""] or String.trim(v) == ""

  @doc """
  Starts distribution for the server inside the binary (the release script's job elsewhere): node and data dir as
  `remote_env/2` (default `ket@127.0.0.1`), loopback only, the data dir created mode 0700 when missing, cookie from
  `Ket.CLI.Remote.cookie/1` (created in the data dir on first start). Starts `epmd` on loopback when it is not
  running. Skipped when the node is already alive; a failure is returned, the server boots without it.
  """
  @spec start_distribution(map, String.t() | nil) :: :ok | {:error, String.t()}
  def start_distribution(env, data_dir) do
    env = remote_env(env, data_dir)
    private_dir(env["KET_DATA_DIR"])

    if Node.alive?() do
      :ok
    else
      case Remote.cookie(env, create: true) do
        nil -> {:error, "no cookie: set KET_ERLANG_COOKIE or KET_DATA_DIR"}
        cookie -> start_node(env, cookie)
      end
    end
  end

  # app.db, analytics.duckdb and the WAL live here: other local users must not read them
  # the data dir is operator config (KET_DATA_DIR)
  defp private_dir(nil), do: :ok

  # sobelow_skip ["Traversal.FileModule"]
  defp private_dir(dir) do
    if not File.exists?(dir) and File.mkdir_p(dir) == :ok, do: File.chmod(dir, 0o700)
    :ok
  end

  # the node name is operator config (RELEASE_NODE), one atom per boot
  # sobelow_skip ["DOS.StringToAtom"]
  defp start_node(env, cookie) do
    {:ok, host} = :inet.gethostname()
    name = Remote.target(env, List.to_string(host))
    type = if env["RELEASE_DISTRIBUTION"] == "name", do: :longnames, else: :shortnames

    # the distribution listener and epmd answer on loopback only: a remote shell is a local admin's tool
    Application.put_env(:kernel, :inet_dist_use_interface, {127, 0, 0, 1})
    epmd()

    case :net_kernel.start(name, %{name_domain: type}) do
      {:ok, _} ->
        Node.set_cookie(String.to_atom(cookie))
        :ok

      {:error, reason} ->
        {:error, "cannot start distribution as #{name}: #{inspect(reason)}"}
    end
  end

  # bin is the ERTS's own epmd (BINDIR, set by the Burrito wrapper) or the one on PATH, with a fixed argument
  # sobelow_skip ["CI.System"]
  defp epmd do
    bin = Path.join(System.get_env("BINDIR", ""), "epmd")
    bin = if File.exists?(bin), do: bin, else: System.find_executable("epmd")

    if bin,
      do: System.cmd(bin, ["-daemon"], env: [{"ERL_EPMD_ADDRESS", "127.0.0.1"}])

    :ok
  end
end
