defmodule Ket.Git.Client do
  @moduledoc """
  Smart-HTTP protocol v2 client for linked remotes (03 §21.6), through `Ket.Egress` (SSRF guard; private networks
  allowed, OD-29). `ls_refs/3` lists a remote's branches; `fetch/4` fetches commits with `deepen 1` (when the server
  supports `shallow`) and indexes the pack with `Ket.Git.Pack.read/2`, the same reader as pushes.

  Auth is HTTP Basic `<user>:<token>` (`{user, token}`, or nil for a public repository). HTTPS only; `config :ket,
  Ket.Git.Client, allow_http: true, allow_hosts: [..]` lets tests talk to a local server. Redirects are not followed
  (use the clone URL). Errors are `{:error, message}` safe to store and show: never the token or a response body.

  Limits: the fetch response ≤ 50 MiB + 1 MiB (the push limit), 100k objects, 120 s per request.
  """
  alias Ket.Git.{Object, Pack, PktLine}

  @max_pack 50 * 1024 * 1024
  @max_refs_body 8 * 1024 * 1024
  @timeout 120_000
  @agent "git/2.47.0 (ket)"

  @type auth :: {String.t(), String.t()} | nil

  @doc "Whether plain http:// remotes are allowed (tests only)."
  def allow_http?, do: Keyword.get(config(), :allow_http, false) == true

  defp config, do: Application.get_env(:ket, __MODULE__, [])

  @doc "The remote's branches: `{:ok, [{sha, \"refs/heads/<name>\"}]}`."
  @spec ls_refs(String.t(), auth(), keyword()) ::
          {:ok, [{Object.sha(), String.t()}]} | {:error, String.t()}
  def ls_refs(url, auth, opts \\ []) do
    body = [
      PktLine.line("command=ls-refs"),
      PktLine.delim(),
      PktLine.line("peel"),
      PktLine.line("symrefs"),
      PktLine.line("ref-prefix refs/heads/"),
      PktLine.flush()
    ]

    with {:ok, base} <- base(url),
         {:ok, _caps} <- advertise(base, auth, opts),
         {:ok, resp} <- post(base, auth, body, @max_refs_body, opts),
         {:ok, lines, _, _} <- section(resp) do
      refs(lines)
    end
  end

  @doc """
  Fetches the commits `wants` (and their trees and blobs) at depth 1: `{:ok, %{sha => Pack.object()}}`. Opts:
  `tmp_dir` (where objects over 1 MiB deflated spill while indexing; the caller removes it).
  """
  @spec fetch(String.t(), auth(), [Object.sha()], keyword()) ::
          {:ok, %{Object.sha() => Pack.object()}} | {:error, String.t()}
  def fetch(url, auth, wants, opts \\ []) do
    with {:ok, base} <- base(url),
         {:ok, caps} <- advertise(base, auth, opts),
         {:ok, resp} <-
           post(base, auth, fetch_body(wants, shallow?(caps)), @max_pack + 1_048_576, opts),
         {:ok, pack} <- packfile(resp, []),
         {:ok, objects} <- read_pack(pack, opts) do
      {:ok, Map.new(objects, &{&1.sha, &1})}
    end
  end

  defp fetch_body(wants, shallow?) do
    [
      PktLine.line("command=fetch"),
      PktLine.delim(),
      PktLine.line("ofs-delta"),
      PktLine.line("no-progress"),
      Enum.map(Enum.uniq(wants), &PktLine.line("want " <> Object.hex(&1))),
      if(shallow?, do: PktLine.line("deepen 1"), else: []),
      PktLine.line("done"),
      PktLine.flush()
    ]
  end

  defp shallow?(caps),
    do:
      Enum.any?(caps, fn c ->
        String.starts_with?(c, "fetch=") and "shallow" in String.split(c, [" ", "="])
      end)

  defp read_pack(pack, opts) do
    case Pack.read(pack,
           tmp_dir: opts[:tmp_dir],
           deadline: System.monotonic_time(:millisecond) + @timeout
         ) do
      {:ok, objects} -> {:ok, objects}
      {:error, reason} -> {:error, "unreadable pack from the remote: #{reason}"}
    end
  end

  # -- transport ----------------------------------------------------------------------------------------------------

  defp base(url) do
    case URI.new(url) do
      {:ok, %URI{scheme: "https"}} ->
        {:ok, String.trim_trailing(url, "/")}

      {:ok, %URI{scheme: "http"}} ->
        if allow_http?(), do: {:ok, String.trim_trailing(url, "/")}, else: https()

      _ ->
        https()
    end
  end

  defp https, do: {:error, "the remote URL must be https://"}

  # the v2 capability advertisement (an optional `# service=` section first, as smart-HTTP servers send for v0)
  defp advertise(base, auth, opts) do
    with {:ok, resp} <-
           request(
             "GET",
             base <> "/info/refs?service=git-upload-pack",
             auth,
             [],
             "",
             1_048_576,
             opts
           ),
         {:ok, lines, _, rest} <- section(resp) do
      caps = caps(lines, rest)

      if "version 2" in caps,
        do: {:ok, caps},
        else: {:error, "the remote does not speak git protocol v2"}
    end
  end

  defp caps(["# service=" <> _ | _], rest) do
    case section(rest) do
      {:ok, caps, _, _} -> caps
      _ -> []
    end
  end

  defp caps(lines, _rest), do: lines

  defp post(base, auth, body, max, opts) do
    headers = [
      {"content-type", "application/x-git-upload-pack-request"},
      {"accept", "application/x-git-upload-pack-result"}
    ]

    request("POST", base <> "/git-upload-pack", auth, headers, body, max, opts)
  end

  defp request(method, url, auth, headers, body, max, opts) do
    headers =
      [{"git-protocol", "version=2"}, {"user-agent", @agent} | headers] ++ authorization(auth)

    egress =
      [
        timeout: Keyword.get(opts, :timeout, @timeout),
        max_body: max,
        overflow: :error,
        allow_private: Keyword.get(config(), :allow_private, true),
        allow_hosts: Keyword.get(config(), :allow_hosts, [])
      ]

    method |> Ket.Egress.request(url, headers, body, egress) |> response(max)
  end

  defp response({:ok, %{status: 200, body: resp}}, _max), do: {:ok, resp}

  defp response({:ok, %{status: s}}, _max) when s in [401, 403],
    do: {:error, "the remote refused the credentials (HTTP #{s})"}

  defp response({:ok, %{status: 404}}, _max), do: {:error, "repository not found (HTTP 404)"}

  defp response({:ok, %{status: s}}, _max) when s in 300..399,
    do: {:error, "the remote redirected (HTTP #{s}): use its clone URL"}

  defp response({:ok, %{status: s}}, _max), do: {:error, "the remote answered HTTP #{s}"}

  defp response({:error, :too_large}, max),
    do: {:error, "the remote's response is over the #{div(max, 1_048_576)} MiB limit"}

  defp response({:error, {:blocked, why}}, _max),
    do: {:error, "the remote address is blocked (#{why})"}

  defp response({:error, :timeout}, _max), do: {:error, "the remote timed out"}
  defp response({:error, :nxdomain}, _max), do: {:error, "the remote host does not resolve"}
  defp response({:error, _}, _max), do: {:error, "could not reach the remote"}

  defp authorization(nil), do: []

  defp authorization({user, token}),
    do: [{"authorization", "Basic " <> Base.encode64("#{user}:#{token}")}]

  # -- responses ----------------------------------------------------------------------------------------------------

  defp section(bin) do
    case PktLine.read_section(bin) do
      {:ok, ["ERR " <> msg | _], _, _} ->
        {:error, "the remote said: " <> String.slice(msg, 0, 200)}

      {:ok, _, _, _} = ok ->
        ok

      {:error, reason} ->
        {:error, "malformed response from the remote: #{reason}"}
    end
  end

  defp refs(lines) do
    refs =
      for line <- lines,
          [hex, name | _] <- [String.split(line, " ")],
          String.starts_with?(name, "refs/heads/"),
          {:ok, sha} <- [Object.from_hex(hex)],
          do: {sha, name}

    {:ok, refs}
  end

  # sections until `packfile`, then its side-band packets until the flush
  defp packfile(bin, acc) do
    case PktLine.next(bin) do
      {{:data, "packfile\n"}, rest} ->
        bands(rest, acc)

      {{:data, "ERR " <> msg}, _} ->
        {:error, "the remote said: " <> String.slice(String.trim(msg), 0, 200)}

      {{:data, _}, rest} ->
        packfile(rest, acc)

      {sep, rest} when sep in [:delim, :flush] ->
        packfile(rest, acc)

      _ ->
        {:error, "the remote sent no pack"}
    end
  end

  defp bands(bin, acc) do
    case PktLine.next(bin) do
      {{:data, <<1, data::binary>>}, rest} ->
        bands(rest, [acc, data])

      {{:data, <<2, _::binary>>}, rest} ->
        bands(rest, acc)

      {{:data, <<3, msg::binary>>}, _} ->
        {:error, "the remote said: " <> String.slice(String.trim(msg), 0, 200)}

      {:flush, _} ->
        {:ok, IO.iodata_to_binary(acc)}

      {:response_end, _} ->
        {:ok, IO.iodata_to_binary(acc)}

      _ ->
        {:error, "truncated pack from the remote"}
    end
  end
end
