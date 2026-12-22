defmodule Ket.CLI.Secrets do
  @moduledoc """
  `ket secrets put|list|rm` (11 §9.1): one file per secret var in `KET_SECRETS_DIR`, read by
  `Ket.Config.with_secrets_dir/1` at boot when the var itself is unset. The value comes from stdin (a masked prompt
  on a TTY), never from argv; files are written atomically with mode 0600; `list` prints names only. `rm` asks first
  (the value is gone for good); `--yes` answers it, and is required without a terminal.
  """

  alias Ket.CLI.Prompt

  @doc "Runs a `secrets` subcommand; returns the exit code."
  @spec run([String.t()], map, keyword) :: non_neg_integer
  def run(args, env, opts) do
    case {args, dir(env)} do
      {_, nil} ->
        Prompt.status(
          :error,
          "KET_SECRETS_DIR is not set (an absolute directory, e.g. a mounted volume)",
          opts
        )

        1

      {["put", name], dir} ->
        with_name(name, opts, fn -> put(dir, name, opts) end)

      {["rm", name], dir} ->
        with_name(name, opts, fn -> confirm_rm(dir, name, opts) end)

      {["rm", name, "--yes"], dir} ->
        with_name(name, opts, fn -> rm(dir, name, opts) end)

      {["list"], dir} ->
        list(dir, env, opts)

      _ ->
        Prompt.status(:error, "usage: ket secrets put <NAME> | list | rm <NAME> [--yes]", opts)
        2
    end
  end

  defp dir(env) do
    case env |> Map.get("KET_SECRETS_DIR", "") |> String.trim() do
      "/" <> _ = dir -> dir
      _ -> nil
    end
  end

  defp with_name(name, opts, fun) do
    if Ket.Config.secret_name?(name) do
      fun.()
    else
      Prompt.status(
        :error,
        "secret names are KET_ vars: KET_ plus A-Z, 0-9 and _ (got #{inspect(name)})",
        opts
      )

      2
    end
  end

  defp put(dir, name, opts) do
    with {:ok, value} <- read_value(name, opts),
         :ok <- write(dir, name, value) do
      Prompt.status(:ok, "#{name} written to #{dir}", opts)
      0
    else
      :empty ->
        Prompt.status(
          :error,
          "no value on stdin: nothing written",
          Keyword.put(
            opts,
            :fix,
            "pipe the value in: `printf %s \"$VALUE\" | ket secrets put #{name}`"
          )
        )

        1

      {:error, reason} ->
        Prompt.status(
          :error,
          "#{name}: cannot write #{dir} (#{:file.format_error(reason)})",
          Keyword.put(opts, :fix, writable(dir))
        )

        1
    end
  end

  # a TTY gets a masked prompt; piped stdin is read to its end (one trailing newline dropped, as at boot)
  defp read_value(name, opts) do
    result =
      if Prompt.tty?(opts),
        do: Prompt.password(name, opts),
        else: {:ok, IO.read(:eof)}

    case result do
      {:ok, v} when is_binary(v) ->
        v = v |> String.replace_suffix("\n", "") |> String.replace_suffix("\r", "")
        if v == "", do: :empty, else: {:ok, v}

      _ ->
        :empty
    end
  end

  # dir is operator config (KET_SECRETS_DIR), name passed Ket.Config.secret_name?/1
  # sobelow_skip ["Traversal.FileModule"]
  defp write(dir, name, value) do
    tmp = Path.join(dir, ".#{name}.tmp")
    path = Path.join(dir, name)

    with :ok <- File.mkdir_p(dir),
         :ok <- File.write(tmp, ""),
         :ok <- File.chmod(tmp, 0o600),
         :ok <- File.write(tmp, value),
         :ok <- File.rename(tmp, path) do
      :ok
    else
      err ->
        # a failed write must not leave a partial value on the secrets volume
        _ = File.rm(tmp)
        err
    end
  end

  defp confirm_rm(dir, name, opts) do
    label = "Delete #{name} from #{dir}? Its value cannot be read back"

    if Prompt.tty?(opts) and Prompt.confirm(label, opts) == {:ok, true} do
      rm(dir, name, opts)
    else
      Prompt.status(
        :error,
        "#{name} was not deleted: not confirmed",
        Keyword.put(opts, :fix, "answer y, or run `ket secrets rm #{name} --yes`")
      )

      1
    end
  end

  # sobelow_skip ["Traversal.FileModule"]
  defp rm(dir, name, opts) do
    case File.rm(Path.join(dir, name)) do
      :ok ->
        Prompt.status(:ok, "#{name} removed", opts)
        0

      {:error, :enoent} ->
        Prompt.status(
          :error,
          "#{name} is not in #{dir}",
          Keyword.put(opts, :fix, "`ket secrets list` prints the names")
        )

        1

      {:error, reason} ->
        Prompt.status(
          :error,
          "#{name}: #{:file.format_error(reason)}",
          Keyword.put(opts, :fix, writable(dir))
        )

        1
    end
  end

  defp writable(dir),
    do:
      "make #{dir} (KET_SECRETS_DIR) readable and writable for this user, and check that its volume is mounted"

  defp note(env, name) do
    if String.trim(Map.get(env, name, "")) != "", do: "  (overridden by the env var)", else: ""
  end

  defp list(dir, env, opts) do
    case File.ls(dir) do
      {:ok, names} ->
        names
        |> Enum.filter(&Ket.Config.secret_name?/1)
        |> Enum.sort()
        |> Enum.each(&IO.puts(&1 <> note(env, &1)))

        0

      {:error, :enoent} ->
        0

      {:error, reason} ->
        Prompt.status(
          :error,
          "#{dir}: #{:file.format_error(reason)}",
          Keyword.put(opts, :fix, writable(dir))
        )

        1
    end
  end
end
