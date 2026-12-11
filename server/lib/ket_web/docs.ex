defmodule KetWeb.Docs do
  @moduledoc """
  Ket's `/docs` routes on the `api` role (30 §13.2, 07 §7, 08 §4.5), called by `KetWeb.PathDispatch` for `/docs`,
  `/docs/*`, `/llms.txt` and `/llms-full.txt`. Unauthenticated: docs hold nothing secret.

  **`KET_DOCS_UPSTREAM` set** (the `ket-docs` container): `GET`/`HEAD` on `/docs` and `/docs/*` and `POST /docs/mcp`
  are streamed to `<upstream><path>?<query>` through Finch without buffering the answer. `Cookie`, `Authorization`,
  the key headers (`x-api-key`, `x-goog-api-key`, `x-ket-key`, `x-ket-csrf`), `Host` and hop-by-hop headers are
  dropped (the site never sees a session), `x-forwarded-for`/`-proto`/`-host` and the `x-request-id` are added;
  `Set-Cookie` and hop-by-hop headers of the answer are dropped. Request bodies are at most 1 MB (`413`), idle
  timeouts 10 s (30 s for `/docs/mcp`), a path with a `.`/`..` segment `404`, any other method `405`. When the
  upstream cannot be reached, times out or answers 5xx before its body starts, a `.md` path (and
  `llms.txt`/`llms-full.txt`) falls back to the bundled file and anything else answers `502 upstream_error` with the
  bundled `.md` twin in `details.markdown` when there is one.

  **Unset** (and always for the root `/llms.txt` and `/llms-full.txt`): the raw markdown of the active local tree
  (`Ket.Docs`): `/docs/<path>.md` as `text/markdown; charset=utf-8`, `/docs/llms.txt`, `/docs/llms-full.txt` and
  `/docs/<section>/llms-full.txt` as `text/plain; charset=utf-8`; `/docs/<path>` (also a folder, `/docs` itself)
  answers `301` to the `.md` file (a folder's `README.md`). Every answer has a strong `ETag` (`304` on
  `If-None-Match`) and `Cache-Control: public, max-age=300`. No HTML rendering.
  """
  import Plug.Conn

  alias Ket.Error
  alias KetWeb.{Problem, RequestId}

  @finch KetWeb.Docs.Finch
  @max_body 1_048_576
  @timeout 10_000
  @mcp_timeout 30_000
  # dropped both ways (RFC 9110 §7.6.1), plus what the site must never see or set
  @hop ~w(connection keep-alive proxy-connection proxy-authenticate proxy-authorization te trailer) ++
         ~w(transfer-encoding upgrade)
  @drop_req @hop ++
              ~w(host cookie authorization content-length forwarded x-request-id) ++
              ~w(x-api-key x-goog-api-key x-ket-key x-ket-csrf) ++
              ~w(x-forwarded-for x-forwarded-proto x-forwarded-host)
  @drop_resp @hop ++ ~w(set-cookie content-length x-request-id)

  @doc "The Finch pool the proxy streams through (one per node, `Ket.Application`)."
  def child_spec(_opts),
    do: Finch.child_spec(name: @finch, pools: %{default: [size: 32, count: 1]})

  @doc "Answers a `/docs`, `/docs/*`, `/llms.txt` or `/llms-full.txt` request."
  @spec call(Plug.Conn.t()) :: Plug.Conn.t()
  def call(%{path_info: [file]} = conn) when file in ["llms.txt", "llms-full.txt"],
    do: local(conn)

  def call(conn) do
    case upstream() do
      nil -> local(conn)
      base -> proxy(conn, base)
    end
  end

  defp upstream do
    case Keyword.get(Application.get_env(:ket, :boot, []), :docs_upstream) do
      url when is_binary(url) and url != "" -> String.trim_trailing(url, "/")
      _ -> nil
    end
  end

  # -- local tree ---------------------------------------------------------------------------------------------------

  defp local(%{method: m} = conn) when m not in ["GET", "HEAD"],
    do: conn |> put_resp_header("allow", "GET, HEAD") |> Problem.send(not_allowed())

  defp local(conn) do
    case resolve(conn.path_info) do
      {:file, body, type} -> send_file_body(conn, body, type)
      {:redirect, to} -> conn |> put_resp_header("location", to) |> send_resp(301, "")
      :not_found -> Problem.send(conn, Error.new(:not_found, "no such docs page"))
    end
  end

  defp resolve(["llms.txt"]), do: text(Ket.Docs.llms_txt("/docs/"))
  defp resolve(["docs", "llms.txt"]), do: text(Ket.Docs.llms_txt("/docs/"))
  defp resolve(["llms-full.txt"]), do: text(Ket.Docs.llms_full_txt())
  defp resolve(["docs", "llms-full.txt"]), do: text(Ket.Docs.llms_full_txt())

  defp resolve(["docs" | rest]) do
    path = Enum.join(rest, "/")
    last = List.last(rest) || ""

    cond do
      Enum.any?(rest, &(&1 in ["", ".", ".."])) ->
        :not_found

      last == "llms-full.txt" and length(rest) == 2 ->
        text(Ket.Docs.llms_full_txt(hd(rest)))

      String.ends_with?(path, [".md", ".txt"]) ->
        case Ket.Docs.read(path) do
          {:ok, body} -> {:file, body, type(path)}
          {:error, :not_found} -> :not_found
        end

      true ->
        redirect(path)
    end
  end

  defp resolve(_), do: :not_found

  # `/docs/x` → `/docs/x.md`; a folder (and `/docs`) → its README
  defp redirect(path) do
    readme = if path == "", do: "README.md", else: path <> "/README.md"

    cond do
      path != "" and Ket.Docs.exists?(path <> ".md") -> {:redirect, "/docs/#{path}.md"}
      Ket.Docs.exists?(readme) -> {:redirect, "/docs/" <> readme}
      true -> :not_found
    end
  end

  defp text({:ok, body}), do: {:file, body, "text/plain"}
  defp text({:error, :not_found}), do: :not_found
  defp text(body) when is_binary(body), do: {:file, body, "text/plain"}

  defp type(path), do: if(String.ends_with?(path, ".md"), do: "text/markdown", else: "text/plain")

  # `type` is text/markdown or text/plain (never HTML) and the answer has nosniff: the body cannot run as a page
  # sobelow_skip ["XSS.ContentType", "XSS.SendResp"]
  defp send_file_body(conn, body, type) do
    etag =
      ~s("#{:sha256 |> :crypto.hash(body) |> binary_part(0, 16) |> Base.url_encode64(padding: false)}")

    conn =
      conn
      |> put_resp_header("etag", etag)
      |> put_resp_header("cache-control", "public, max-age=300")
      |> put_resp_header("x-content-type-options", "nosniff")

    if etag in if_none_match(conn) do
      send_resp(conn, 304, "")
    else
      conn |> put_resp_content_type(type) |> send_resp(200, body)
    end
  end

  defp if_none_match(conn) do
    conn
    |> get_req_header("if-none-match")
    |> Enum.flat_map(&String.split(&1, ","))
    |> Enum.map(&(&1 |> String.trim() |> String.replace_prefix("W/", "")))
  end

  # -- upstream -----------------------------------------------------------------------------------------------------

  defp proxy(conn, base) do
    if dot_segments?(conn.request_path),
      do: Problem.send(conn, Error.new(:not_found, "no such docs page")),
      else: proxy_method(conn, base)
  end

  # only `/docs/*` is forwarded: no `.`/`..` segment, also percent-encoded (the upstream's URL parser resolves them)
  defp dot_segments?(path),
    do: path |> URI.decode() |> String.split(["/", "\\"]) |> Enum.any?(&(&1 in [".", ".."]))

  defp proxy_method(%{method: m} = conn, base) when m in ["GET", "HEAD"],
    do: forward(conn, base, nil, timeout(@timeout))

  defp proxy_method(%{method: "POST", path_info: ["docs", "mcp"]} = conn, base) do
    case body(conn) do
      {:ok, body, conn} -> forward(conn, base, body, timeout(@mcp_timeout))
      {:error, e} -> Problem.send(conn, e)
    end
  end

  defp proxy_method(%{path_info: ["docs", "mcp"]} = conn, _base),
    do: conn |> put_resp_header("allow", "GET, HEAD, POST") |> Problem.send(not_allowed())

  defp proxy_method(conn, _base),
    do: conn |> put_resp_header("allow", "GET, HEAD") |> Problem.send(not_allowed())

  defp body(conn) do
    declared = conn |> get_req_header("content-length") |> List.first("0") |> Integer.parse()

    with {n, ""} when n <= @max_body <- declared,
         {:ok, body, conn} <- read_body(conn, length: @max_body, read_timeout: @timeout) do
      {:ok, body, conn}
    else
      {:more, _, _} -> {:error, too_large()}
      {n, ""} when n > @max_body -> {:error, too_large()}
      {:error, _} -> {:error, Error.new(:invalid_input, "could not read the request body")}
      _ -> {:error, Error.new(:invalid_input, "invalid content-length")}
    end
  end

  # `config :ket, KetWeb.Docs, timeout: ms` overrides both timeouts (tests)
  defp timeout(default), do: Application.get_env(:ket, __MODULE__, [])[:timeout] || default

  defp too_large, do: Error.new(:payload_too_large, "docs request bodies are at most 1 MB")

  defp forward(conn, base, body, timeout) do
    url =
      base <>
        conn.request_path <> if(conn.query_string == "", do: "", else: "?" <> conn.query_string)

    req = Finch.build(conn.method, url, request_headers(conn), body)

    # idle timeout only: a total cap would cut a large page short for a slow reader (chunks are relayed in step)
    opts = [receive_timeout: timeout, pool_timeout: 5_000]

    case Finch.stream_while(req, @finch, {:wait, conn}, &relay/2, opts) do
      {:ok, {:streaming, conn}} ->
        conn

      # shortcut: a failure after the answer started ends the chunked body early; clients see a short stream
      {:error, _e, {:streaming, conn}} ->
        conn

      {:ok, {:buffer, status, headers, conn}} ->
        conn |> put_headers(headers) |> send_resp(status, "")

      # refused, timed out or 5xx before the answer started: nothing was sent yet
      {:ok, acc} ->
        fallback(last(acc))

      {:error, _e, acc} ->
        fallback(last(acc))
    end
  end

  defp last(acc), do: elem(acc, tuple_size(acc) - 1)

  defp request_headers(conn) do
    kept = Enum.reject(conn.req_headers, fn {k, _} -> k in @drop_req end)
    peer = conn.remote_ip |> :inet.ntoa() |> to_string()

    kept ++
      [
        {"x-forwarded-for", peer},
        {"x-forwarded-proto", Atom.to_string(conn.scheme)},
        {"x-forwarded-host", conn.host}
      ] ++ if(rid = RequestId.id(conn), do: [{"x-request-id", rid}], else: [])
  end

  # status → headers → data*: 5xx marks the answer failed (fallback), HEAD/204/304 answer without a body, the rest is
  # sent chunked as it arrives
  defp relay({:status, status}, {:wait, conn}) when status >= 500, do: {:halt, {:failed, conn}}
  defp relay({:status, status}, {:wait, conn}), do: {:cont, {:status, status, conn}}

  defp relay({:headers, headers}, {:status, status, conn}) do
    headers = Enum.reject(headers, fn {k, _} -> String.downcase(k) in @drop_resp end)

    if conn.method == "HEAD" or status in [204, 304] do
      {:cont, {:buffer, status, headers, conn}}
    else
      {:cont, {:streaming, conn |> put_headers(headers) |> send_chunked(status)}}
    end
  end

  defp relay({:data, data}, {:streaming, conn}) do
    case chunk(conn, data) do
      {:ok, conn} -> {:cont, {:streaming, conn}}
      {:error, _closed} -> {:halt, {:streaming, conn}}
    end
  end

  defp relay(_part, acc), do: {:cont, acc}

  defp put_headers(conn, headers),
    do: Enum.reduce(headers, conn, fn {k, v}, c -> put_resp_header(c, String.downcase(k), v) end)

  defp fallback(conn) do
    case conn.method in ["GET", "HEAD"] and resolve(conn.path_info) do
      {:file, body, type} ->
        conn |> put_resp_header("x-ket-docs-fallback", "bundled") |> send_file_body(body, type)

      _ ->
        Problem.send(
          conn,
          Error.new(:upstream_error, "the docs service did not answer", twin(conn))
        )
    end
  end

  # the bundled markdown twin of a page path, when the tree has it
  defp twin(%{path_info: ["docs" | rest]}) do
    path = Enum.join(rest, "/")

    cond do
      String.ends_with?(path, ".md") and Ket.Docs.exists?(path) -> %{markdown: "/docs/" <> path}
      path != "" and Ket.Docs.exists?(path <> ".md") -> %{markdown: "/docs/#{path}.md"}
      true -> %{}
    end
  end

  defp not_allowed, do: Error.new(:method_not_allowed, "the docs answer GET and HEAD")
end
