defmodule Ket.CLI.Remote do
  @moduledoc """
  Calls into the running Ket node from a CLI process (`ket analytics freeze`, 11 §9.1, §10.5): this VM starts
  distribution as a hidden node and runs `:erpc.call/5` on the target.

  Target: `RELEASE_NODE` (the release script exports it; a bare name gets this host's name, `sname` unless
  `RELEASE_DISTRIBUTION=name`). Cookie: `KET_ERLANG_COOKIE`, else `RELEASE_COOKIE` (exported by the release
  script from `releases/COOKIE`), else the `COOKIE` file in `KET_DATA_DIR` (the single-file binary's server writes
  it on first start, `Ket.CLI.Standalone`). In Docker the running node is in another container: run the command there,
  `docker exec ket /opt/ket/bin/ket-entry analytics status`.
  """

  alias Ket.CLI.Prompt

  @doc "The target node name for `env` (`RELEASE_NODE`, `RELEASE_DISTRIBUTION`) on `host`."
  @spec target(map, String.t()) :: node
  # sobelow_skip ["DOS.StringToAtom"]
  def target(env, host) do
    node = Map.get(env, "RELEASE_NODE", "") |> String.trim()
    node = if node == "", do: "ket", else: node

    if String.contains?(node, "@"),
      do: String.to_atom(node),
      else: String.to_atom(node <> "@" <> host_part(env, host))
  end

  defp host_part(env, host) do
    if Map.get(env, "RELEASE_DISTRIBUTION") == "name",
      do: host,
      else: host |> String.split(".") |> hd()
  end

  @doc "`apply(mod, fun, args)` on the running node; `{:ok, result}` or `{:error, message}`."
  @spec call(map, module, atom, list) :: {:ok, term} | {:error, String.t()}
  def call(env, mod, fun, args) do
    with {:ok, target} <- connect(env) do
      {:ok, :erpc.call(target, mod, fun, args, 30_000)}
    end
  catch
    :error, {:exception, %UndefinedFunctionError{}, _} ->
      {:error, "the running node has no #{inspect(mod)}.#{fun}/#{length(args)} (older build?)"}

    :error, {:exception, e, _} ->
      {:error, Exception.message(e)}

    :error, {:erpc, reason} ->
      {:error, "rpc to the running node failed: #{inspect(reason)}"}
  end

  @doc "Prints that the running node did not answer, with why and how to fix it; the exit code 1."
  @spec unreachable(String.t(), keyword) :: 1
  def unreachable(message, opts) do
    Prompt.status(
      :error,
      message,
      Keyword.merge(opts,
        why: "this command talks to the running server over Erlang distribution",
        fix:
          "start the server, and run the command where it runs: " <>
            "`docker compose exec ket /opt/ket/bin/ket-entry <command>`. A binary needs the server's user and " <>
            "KET_DATA_DIR, or the same KET_ERLANG_COOKIE"
      )
    )

    1
  end

  @doc "Starts this VM's distribution (hidden) and connects to the running node: `{:ok, node}` or `{:error, message}`."
  @spec connect(map) :: {:ok, node} | {:error, String.t()}
  def connect(env) do
    {:ok, host} = :inet.gethostname()
    target = target(env, List.to_string(host))

    with :ok <- start_dist(env, target) do
      if Node.connect(target) == true,
        do: {:ok, target},
        else:
          {:error, "cannot reach the running node #{target} (is it up, with the same cookie?)"}
    end
  end

  @doc """
  The distribution cookie for `env`: `KET_ERLANG_COOKIE`, `RELEASE_COOKIE`, else `<KET_DATA_DIR>/COOKIE`. With
  `create: true` (the server) a missing or blank file is created (32 random bytes, base32, mode 0600) and an
  existing one readable by group or others is made 0600. Nil when there is none.
  """
  @spec cookie(map, keyword) :: String.t() | nil
  def cookie(env, opts \\ []) do
    Enum.find_value(["KET_ERLANG_COOKIE", "RELEASE_COOKIE"], &non_blank(env[&1])) ||
      cookie_file(non_blank(env["KET_DATA_DIR"]), opts[:create] == true)
  end

  defp cookie_file(nil, _create?), do: nil

  # the data dir is operator config (KET_DATA_DIR); the file name is fixed
  # sobelow_skip ["Traversal.FileModule"]
  defp cookie_file(dir, create?) do
    path = Path.join(dir, "COOKIE")

    case File.read(path) do
      {:ok, text} -> existing_cookie(non_blank(text), dir, path, create?)
      {:error, :enoent} when create? -> write_cookie(dir, path)
      {:error, _} -> nil
    end
  end

  # the server (create?) replaces a blank file and makes a group/other-readable one 0600
  # sobelow_skip ["Traversal.FileModule"]
  defp existing_cookie(nil, dir, path, true), do: write_cookie(dir, path)
  defp existing_cookie(nil, _dir, _path, false), do: nil

  # sobelow_skip ["Traversal.FileModule"]
  defp existing_cookie(cookie, _dir, path, true) do
    with {:ok, %File.Stat{mode: mode}} <- File.stat(path),
         true <- Bitwise.band(mode, 0o077) != 0,
         do: File.chmod(path, 0o600)

    cookie
  end

  defp existing_cookie(cookie, _dir, _path, false), do: cookie

  # sobelow_skip ["Traversal.FileModule"]
  defp write_cookie(dir, path) do
    cookie = Base.encode32(:crypto.strong_rand_bytes(32), padding: false)
    tmp = Path.join(dir, ".COOKIE.tmp")

    with :ok <- File.mkdir_p(dir),
         :ok <- File.write(tmp, ""),
         :ok <- File.chmod(tmp, 0o600),
         :ok <- File.write(tmp, cookie),
         :ok <- File.rename(tmp, path) do
      cookie
    else
      _ -> nil
    end
  end

  # the node name and cookie are operator config (env), one atom each per CLI run
  # sobelow_skip ["DOS.StringToAtom"]
  defp start_dist(env, target) do
    cookie = cookie(env)
    type = if env["RELEASE_DISTRIBUTION"] == "name", do: :longnames, else: :shortnames

    cond do
      cookie == nil ->
        {:error,
         "no cookie: set KET_ERLANG_COOKIE (or run through bin/ket, which sets RELEASE_COOKIE)"}

      Node.alive?() ->
        Node.set_cookie(String.to_atom(cookie))
        :ok

      true ->
        name = String.to_atom(cli_name(type, target))

        case :net_kernel.start(name, %{name_domain: type, hidden: true}) do
          {:ok, _} ->
            Node.set_cookie(String.to_atom(cookie))
            :ok

          {:error, reason} ->
            {:error, "cannot start distribution (#{inspect(reason)}); is epmd running?"}
        end
    end
  end

  # long names take the target's host (`ket@127.0.0.1` in the binary): a bare name would need this host's FQDN
  defp cli_name(type, target) do
    base = "ket-cli-#{System.unique_integer([:positive])}"

    case {type, String.split(Atom.to_string(target), "@", parts: 2)} do
      {:longnames, [_, host]} -> base <> "@" <> host
      _ -> base
    end
  end

  defp non_blank(nil), do: nil
  defp non_blank(v), do: if(String.trim(v) == "", do: nil, else: String.trim(v))
end
