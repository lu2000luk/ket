defmodule Ket.CLI.Backup do
  @moduledoc """
  `ket backup inspect|verify` on `.ketbak` files (13 §9), no running node or app DB needed.

    * `inspect <file>` prints the header (wrapped keys left out); no key.
    * `verify <file> [--deep]` checks the header and `processedHash`; `--deep` decrypts and checks every chunk,
      entry, the manifest and `rawHash`. Keys: the keyring/KMS of the boot config (`KET_ENCRYPTION_KEYS`,
      `KET_KMS_URI`), the passphrase from `KET_BACKUP_PASSPHRASE` (env or `KET_SECRETS_DIR`) or a hidden prompt.

  Sources: a path, a `file://` URL or (#252) a destination URL `s3://`, `r2://`, `hf://buckets/…`
  (`Ket.Backups.URL`, credentials `KET_BACKUP_ACCESS_KEY_ID` / `KET_BACKUP_SECRET_ACCESS_KEY`): `inspect` reads the
  header region with one ranged GET, `verify` streams the file to a temporary copy first.
  Flags: `--json`, `--allow-dev-format` (reserved-range development files).
  Exit codes: 0 ok, 2 usage or missing input, 3 verification mismatch, 4 key failure, 5 version refused.
  """

  alias Ket.Backups.{Format, URL}
  alias Ket.CLI.Prompt

  @switches [deep: :boolean, json: :boolean, allow_dev_format: :boolean]

  @doc "The usage line."
  @spec usage() :: String.t()
  def usage,
    do: "inspect <file|url> [--json] | verify <file|url> [--deep] [--json] [--allow-dev-format]"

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

  def run(_args, _env, opts), do: usage_error("usage: ket backup " <> usage(), opts)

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

  defp failed(%{code: code, message: message}, opts) do
    Prompt.status(:error, message, opts)
    exit_code(code)
  end

  defp exit_code(code)
       when code in [:backup_format_too_new, :backup_format_unknown, :backup_critical_unknown],
       do: 5

  defp exit_code(:backup_key_failed), do: 4
  defp exit_code(:backup_hash_mismatch), do: 3
  defp exit_code(code) when code in [:not_found, :invalid_input], do: 2
  defp exit_code(_), do: 1

  defp usage_error(message, opts) do
    Prompt.status(:error, message, opts)
    2
  end

  defp blank_nil(nil), do: nil
  defp blank_nil(s), do: if(String.trim(s) == "", do: nil, else: s)
end
