defmodule Ket.Git.Client do
  @moduledoc """
  Smart-HTTP client for linked remotes (03 §21.6) and forge-primary repositories (14 §7), through `Ket.Egress` (SSRF
  guard; private networks allowed, OD-29). Reads speak protocol v2: `ls_refs/3` lists a remote's branches,
  `remote_refs/3` its branches, tags and default branch; `fetch/4` fetches commits with `deepen 1` (when the server
  supports `shallow`) and indexes the pack with `Ket.Git.Pack.read/2`, the same reader as pushes; `fetch_pack/5`
  fetches the full history the haves lack. `push/5` updates refs over receive-pack (v0, push has no v2) as a
  compare-and-swap: it never forces, a moved ref answers `{:stale, sha}`.

  Auth is HTTP Basic `<user>:<token>` (`{user, token}`, or nil for a public repository). HTTPS only; `config :ket,
  Ket.Git.Client, allow_http: true, allow_hosts: [..]` lets tests talk to a local server. Redirects are not followed
  (use the clone URL). Errors are `{:error, message}` safe to store and show: never the token or a response body.

  Limits: the fetch response ≤ 50 MiB + 1 MiB (the push limit; `max_pack` of `fetch_pack/5`), 100k objects, 120 s per
  request.
  """
  alias Ket.Git.{Object, Pack, PktLine}

  @max_pack 50 * 1024 * 1024
  @max_refs_body 8 * 1024 * 1024
  @timeout 120_000
  @agent "git/2.47.0 (ket)"
  @push_agent "ket/1"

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
  Every branch and tag of the remote and its default branch: `{:ok, %{heads: %{name => sha}, tags: %{name => sha},
  default: name | nil}}` (names without `refs/heads/` and `refs/tags/`; an empty repository has none).
  """
  @spec remote_refs(String.t(), auth(), keyword()) ::
          {:ok,
           %{
             heads: %{String.t() => Object.sha()},
             tags: %{String.t() => Object.sha()},
             default: String.t() | nil
           }}
          | {:error, String.t()}
  def remote_refs(url, auth, opts \\ []) do
    body = [
      PktLine.line("command=ls-refs"),
      PktLine.delim(),
      PktLine.line("symrefs"),
      for(p <- ["HEAD", "refs/heads/", "refs/tags/"], do: PktLine.line("ref-prefix " <> p)),
      PktLine.flush()
    ]

    with {:ok, base} <- base(url),
         {:ok, _caps} <- advertise(base, auth, opts),
         {:ok, resp} <- post(base, auth, body, @max_refs_body, opts),
         {:ok, lines, _, _} <- section(resp) do
      {:ok, Enum.reduce(lines, %{heads: %{}, tags: %{}, default: nil}, &ref_line/2)}
    end
  end

  defp ref_line(line, acc) do
    with [hex, name | attrs] <- String.split(line, " "),
         {:ok, sha} <- Object.from_hex(hex) do
      case name do
        "refs/heads/" <> b ->
          put_in(acc, [:heads, b], sha)

        "refs/tags/" <> t ->
          put_in(acc, [:tags, t], sha)

        "HEAD" ->
          %{acc | default: Enum.find_value(attrs, &symref/1)}

        _ ->
          acc
      end
    else
      _ -> acc
    end
  end

  defp symref("symref-target:refs/heads/" <> b), do: b
  defp symref(_), do: nil

  @max_haves 256

  @doc """
  Fetches the whole history of `wants` the `haves` (at most 256 are sent) do not reach: `{:ok, pack}`, to be stored
  with `Ket.Git.ReceivePack.ingest/3`. Opts: `max_pack` (bytes, default 50 MiB), `timeout`.
  """
  @spec fetch_pack(String.t(), auth(), [Object.sha()], [Object.sha()], keyword()) ::
          {:ok, binary()} | {:error, String.t()}
  def fetch_pack(url, auth, wants, haves, opts \\ []) do
    body = [
      PktLine.line("command=fetch"),
      PktLine.delim(),
      PktLine.line("ofs-delta"),
      PktLine.line("no-progress"),
      for(w <- Enum.uniq(wants), do: PktLine.line("want " <> Object.hex(w))),
      for(
        h <- haves |> Enum.uniq() |> Enum.take(@max_haves),
        do: PktLine.line("have " <> Object.hex(h))
      ),
      PktLine.line("done"),
      PktLine.flush()
    ]

    with {:ok, base} <- base(url),
         {:ok, _caps} <- advertise(base, auth, opts),
         {:ok, resp} <-
           post(base, auth, body, Keyword.get(opts, :max_pack, @max_pack) + 1_048_576, opts),
         do: packfile(resp, [])
  end

  # -- push ---------------------------------------------------------------------------------------------------------

  @type command :: %{name: String.t(), old: Object.sha() | nil, new: Object.sha() | nil}

  @doc """
  Pushes `commands` (`old: nil` creates, `new: nil` deletes) with `pack` (iodata; ignored when every command deletes)
  as one atomic push. `{:ok, messages}` when the remote updated every ref; `{:stale, sha | nil}` when a ref is not at
  its `old` value there (nothing was sent); `{:rejected, reason, messages}` when it refused (`reason` is the `ng` or
  `unpack` reason, `messages` its `remote:` lines); `{:error, message}` on a transport failure, after which the
  caller must read the ref again: the remote may have applied the push.
  """
  @spec push(String.t(), auth(), [command()], iodata(), keyword()) ::
          {:ok, String.t()}
          | {:stale, Object.sha() | nil}
          | {:rejected, String.t(), String.t()}
          | {:error, String.t()}
  def push(url, auth, commands, pack, opts \\ []) do
    with {:ok, base} <- base(url),
         {:ok, refs, caps} <- push_refs(base, auth, opts),
         :ok <- expected(commands, refs),
         {:ok, send} <- push_caps(caps, commands),
         body = [
           push_lines(commands, send),
           PktLine.flush(),
           if(Enum.all?(commands, &is_nil(&1.new)), do: [], else: pack)
         ],
         {:ok, resp} <-
           post(base, auth, body, 1_048_576, Keyword.put(opts, :service, "git-receive-pack")) do
      report(resp, "side-band-64k" in send)
    end
  end

  # the v0 advertisement of receive-pack: every ref, the capabilities after a NUL on the first
  defp push_refs(base, auth, opts) do
    url = base <> "/info/refs?service=git-receive-pack"

    with {:ok, resp} <- request("GET", url, auth, [], "", @max_refs_body, opts),
         {:ok, lines, _, rest} <- section(resp),
         {:ok, lines} <- after_service(lines, rest) do
      caps =
        case lines do
          [first | _] ->
            first |> :binary.split(<<0>>) |> Enum.at(1, "") |> String.split(" ", trim: true)

          [] ->
            []
        end

      refs =
        for line <- lines,
            [hex, name] <- [line |> :binary.split(<<0>>) |> hd() |> String.split(" ", parts: 2)],
            {:ok, sha} <- [Object.from_hex(hex)],
            into: %{},
            do: {name, sha}

      {:ok, refs, caps}
    end
  end

  defp after_service(["# service=" <> _ | _], rest) do
    with {:ok, lines, _, _} <- section(rest), do: {:ok, lines}
  end

  defp after_service(lines, _rest), do: {:ok, lines}

  defp expected(commands, refs) do
    Enum.find_value(commands, :ok, fn c ->
      at = Map.get(refs, c.name)
      if at != c.old, do: {:stale, at}
    end)
  end

  defp push_caps(caps, commands) do
    deletes? = Enum.any?(commands, &is_nil(&1.new))

    cond do
      "report-status" not in caps ->
        {:error, "the remote's push endpoint sends no report-status"}

      deletes? and "delete-refs" not in caps ->
        {:error, "the remote does not allow deleting branches over git"}

      length(commands) > 1 and "atomic" not in caps ->
        {:error, "the remote does not support atomic pushes"}

      true ->
        wanted =
          ["report-status", "side-band-64k"] ++ if(length(commands) > 1, do: ["atomic"], else: [])

        {:ok, Enum.filter(wanted, &(&1 in caps))}
    end
  end

  defp push_lines([first | rest], caps) do
    [
      PktLine.line([command(first), 0, " ", Enum.join(caps ++ ["agent=" <> @push_agent], " ")])
      | Enum.map(rest, &PktLine.line(command(&1)))
    ]
  end

  defp command(c), do: [hex(c.old), " ", hex(c.new), " ", c.name]

  defp hex(nil), do: Object.hex(Object.zero())
  defp hex(sha), do: Object.hex(sha)

  defp report(resp, side_band?) do
    with {:ok, data, messages} <- if(side_band?, do: demux(resp, [], []), else: {:ok, resp, ""}),
         {:ok, lines, _, _} <- section(data) do
      reason =
        Enum.find_value(lines, fn
          "unpack ok" -> nil
          "unpack " <> why -> "unpack failed: " <> why
          "ng " <> ng -> ng |> String.split(" ", parts: 2) |> Enum.at(1, "refused")
          _ -> nil
        end)

      cond do
        reason -> {:rejected, reason, messages}
        "unpack ok" in lines -> {:ok, messages}
        true -> {:error, "the remote sent no push report"}
      end
    end
  end

  # band 1 is the report, band 2 the `remote:` lines, band 3 a fatal error
  defp demux(bin, data, msgs) do
    case PktLine.next(bin) do
      {{:data, <<1, d::binary>>}, rest} -> demux(rest, [data, d], msgs)
      {{:data, <<2, m::binary>>}, rest} -> demux(rest, data, [msgs, m])
      {{:data, <<3, m::binary>>}, _} -> {:rejected, clean(m), clean(IO.iodata_to_binary(msgs))}
      {sep, _} when sep in [:flush, :response_end] -> demuxed(data, msgs)
      :more when data != [] -> demuxed(data, msgs)
      _ -> {:error, "truncated answer to the push"}
    end
  end

  defp demuxed(data, msgs),
    do: {:ok, IO.iodata_to_binary(data), msgs |> IO.iodata_to_binary() |> clean()}

  defp clean(text), do: text |> String.replace_invalid() |> String.trim() |> String.slice(0, 2000)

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
    service = Keyword.get(opts, :service, "git-upload-pack")

    headers = [
      {"content-type", "application/x-#{service}-request"},
      {"accept", "application/x-#{service}-result"}
    ]

    request("POST", base <> "/" <> service, auth, headers, body, max, opts)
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
