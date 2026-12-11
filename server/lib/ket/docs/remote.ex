defmodule Ket.Docs.Remote do
  @moduledoc """
  The agent's remote docs source (30 §14.1): a small MCP client for a docs MCP, the instance's docs container
  (`KET_DOCS_MCP=instance`: `<KET_DOCS_UPSTREAM>/docs/mcp`), the public site (`public`: `<KET_DOCS_PUBLIC_URL>/mcp`)
  or any URL (another Ket's `/mcp?profile=docs` with public docs on answers the same tools).

  Streamable HTTP, stateless, protocol 2026-07-28: `server/discover` (cached 10 min per URL) then `tools/call`, one
  `POST` each through `Ket.Egress` (5 s, answers over 256 KB refused; private addresses allowed: the URL is an
  instance admin's choice, OD-29). Three failures in a row open a 60 s breaker for that URL; `auto` callers read the
  local tree meanwhile. A tool's own error (`isError`, e.g. `not_found`) is an answer, not a failure.

  State (discover cache, breaker, the last check for `docs.status`) is an ETS table owned by `Ket.Docs.Store`; with
  no table (a node without the store) nothing is cached.
  """
  alias Ket.Error

  @table __MODULE__
  @pv "2026-07-28"
  @pv_key "io.modelcontextprotocol/protocolVersion"
  @info_key "io.modelcontextprotocol/serverInfo"
  @discover_ttl 600_000
  @timeout 5_000
  @max_answer 256 * 1024
  @failures 3
  @open_ms 60_000

  @type answer :: {:ok, map(), String.t() | nil} | {:tool_error, Error.t()} | {:error, Error.t()}

  @doc false
  # called by Ket.Docs.Store's init: the table lives as long as the store
  def init_table, do: :ets.new(@table, [:named_table, :public, :set, read_concurrency: true])

  @doc "The configured docs MCP URL (`KET_DOCS_MCP` resolved), or nil when none or its base is unset."
  @spec url() :: String.t() | nil
  def url do
    boot = Application.get_env(:ket, :boot, [])
    url_for(boot[:docs_mcp], boot)
  end

  @doc "A `KET_DOCS_MCP` value (`instance`, `public` or a URL) as a URL, against the boot settings `boot`."
  @spec url_for(String.t() | nil, keyword()) :: String.t() | nil
  def url_for(setting, boot) do
    case setting do
      m when m in [nil, ""] -> nil
      "instance" -> join(boot[:docs_upstream], "/docs/mcp")
      "public" -> join(boot[:docs_public_url], "/mcp")
      url -> url
    end
  end

  defp join(base, _path) when base in [nil, ""], do: nil
  defp join(base, path), do: String.trim_trailing(base, "/") <> path

  @doc "Whether `auto` reads the remote: a URL is configured and its breaker is closed."
  @spec available?() :: boolean()
  def available? do
    case url() do
      nil -> false
      u -> not open?(u)
    end
  end

  @doc """
  Calls docs tool `tool` (`docs_search`, `docs_read`, `docs_sections`, `docs_script_api`) with `args` on the
  configured MCP: `{:ok, structuredContent, server version}`, `{:tool_error, error}` (the tool's answer) or
  `{:error, error}` (no URL, breaker open, transport or protocol failure).
  """
  @spec call(String.t(), map()) :: answer()
  def call(tool, args) do
    case url() do
      nil ->
        {:error, Error.new(:invalid_input, "no docs MCP is configured (KET_DOCS_MCP)")}

      u ->
        if open?(u),
          do: {:error, Error.new(:unavailable, "the docs MCP failed 3 times: retried in 60 s")},
          else: tracked(u, tool, args)
    end
  end

  defp tracked(url, tool, args) do
    t0 = System.monotonic_time(:millisecond)

    result =
      with {:ok, info} <- discover(url, true),
           {:ok, data} <- tool_call(url, tool, args),
           do: {:ok, data, info.version}

    record(url, result, System.monotonic_time(:millisecond) - t0)
    result
  end

  @doc """
  `docs.mcp_test`: `server/discover`, `tools/list` and one `docs_search` against `url` (no cache, no breaker):
  `%{ok, protocol_version, server, version, tools, latency_ms, error}`.
  """
  @spec test(String.t()) :: map()
  def test(url) do
    t0 = System.monotonic_time(:millisecond)

    result =
      with {:ok, info} <- discover(url, false),
           {:ok, %{"tools" => tools}} when is_list(tools) <- rpc(url, "tools/list", %{}, nil),
           names = for(%{"name" => n} <- tools, is_binary(n), do: n),
           {:ok, _} <-
             tool_call(url, "docs_search", %{"query" => "install", "limit" => 1})
             |> tool_ok() do
        {:ok, info, Enum.sort(names)}
      else
        {:ok, _} -> {:error, upstream("tools/list answered no tool list")}
        {:error, %Error{}} = e -> e
      end

    ms = System.monotonic_time(:millisecond) - t0

    case result do
      {:ok, info, names} ->
        %{
          ok: true,
          protocol_version: @pv,
          server: info.server,
          version: info.version,
          tools: names,
          latency_ms: ms,
          error: nil
        }

      {:error, e} ->
        %{
          ok: false,
          protocol_version: nil,
          server: nil,
          version: nil,
          tools: [],
          latency_ms: ms,
          error: e.message
        }
    end
  end

  @doc "The docs container's health: `GET <upstream>/docs/llms.txt` within 2 s: `%{healthy, latency_ms, error?}`."
  @spec probe(String.t()) :: map()
  def probe(upstream) do
    t0 = System.monotonic_time(:millisecond)
    url = String.trim_trailing(upstream, "/") <> "/docs/llms.txt"
    opts = Keyword.merge(egress(), timeout: 2_000, max_body: 1024, overflow: :truncate)
    result = Ket.Egress.request("GET", url, [], "", opts)
    ms = System.monotonic_time(:millisecond) - t0

    case result do
      {:ok, %{status: s}} when s in 200..399 -> %{healthy: true, latency_ms: ms}
      {:ok, %{status: s}} -> %{healthy: false, latency_ms: ms, error: "HTTP #{s}"}
      {:error, :timeout} -> %{healthy: false, latency_ms: ms, error: "timed out"}
      {:error, {:blocked, why}} -> %{healthy: false, latency_ms: ms, error: "blocked (#{why})"}
      {:error, _} -> %{healthy: false, latency_ms: ms, error: "unreachable"}
    end
  end

  defp tool_ok({:ok, data}), do: {:ok, data}
  defp tool_ok({:tool_error, %Error{code: :not_found}}), do: {:ok, %{}}
  defp tool_ok({:tool_error, e}), do: {:error, e}
  defp tool_ok(other), do: other

  @doc """
  The remote's state for `docs.status`: `%{url, configured, last_check_at, latency_ms, version, tools, error,
  breaker}` (`breaker` `closed` or `open`); nil fields until the first call.
  """
  @spec status() :: map()
  def status do
    u = url()
    last = (u && lookup({:status, u})) || %{}

    %{
      url: u,
      configured: u != nil,
      last_check_at: last[:at],
      latency_ms: last[:latency_ms],
      version: last[:version],
      error: last[:error],
      breaker: if(u && open?(u), do: "open", else: "closed")
    }
  end

  @doc false
  # tests: forget the cache, breakers and checks
  def reset do
    if table?(), do: :ets.delete_all_objects(@table)
    :ok
  end

  # -- protocol -----------------------------------------------------------------------------------------------------

  defp discover(url, cache?) do
    now = System.monotonic_time(:millisecond)

    case cache? && lookup({:discover, url}) do
      {at, info} when now - at < @discover_ttl ->
        {:ok, info}

      _ ->
        fetch_info(url, cache?, now)
    end
  end

  defp fetch_info(url, cache?, now) do
    with {:ok, result} <- rpc(url, "server/discover", %{}, nil) do
      info = server_info(result)
      if cache?, do: insert({{:discover, url}, {now, info}})
      {:ok, info}
    end
  end

  defp server_info(result) do
    si = result["serverInfo"] || get_in(result, ["_meta", @info_key]) || %{}
    %{server: text(si["name"]), version: text(si["version"])}
  end

  defp text(v) when is_binary(v), do: String.slice(v, 0, 100)
  defp text(_v), do: nil

  defp tool_call(url, tool, args) do
    case rpc(url, "tools/call", %{"name" => tool, "arguments" => args}, tool) do
      {:ok, %{"isError" => true} = r} -> {:tool_error, tool_error(r)}
      {:ok, %{"structuredContent" => data}} when is_map(data) -> {:ok, data}
      {:ok, r} -> text_content(r)
      error -> error
    end
  end

  # a server that answers only text content: its JSON text
  defp text_content(%{"content" => [%{"type" => "text", "text" => t} | _]}) do
    case Jason.decode(t) do
      {:ok, data} when is_map(data) -> {:ok, data}
      _ -> {:error, upstream("the docs MCP answered no structured result")}
    end
  end

  defp text_content(_r), do: {:error, upstream("the docs MCP answered no structured result")}

  # never an atom from the remote: known codes keep theirs, the rest are upstream errors
  defp tool_error(r) do
    data = if is_map(r["structuredContent"]), do: r["structuredContent"], else: %{}
    message = text(data["message"]) || "the docs MCP refused the call"

    case data["code"] do
      "not_found" -> Error.new(:not_found, message)
      "invalid_input" -> Error.new(:invalid_input, message)
      _ -> Error.new(:upstream_error, message)
    end
  end

  defp rpc(url, method, params, name) do
    body =
      Jason.encode!(%{
        "jsonrpc" => "2.0",
        "id" => 1,
        "method" => method,
        "params" => Map.put(params, "_meta", %{@pv_key => @pv})
      })

    headers =
      [
        {"content-type", "application/json"},
        {"accept", "application/json, text/event-stream"},
        {"mcp-protocol-version", @pv},
        {"mcp-method", method},
        {"user-agent", "ket-docs-client"}
      ] ++ if(name, do: [{"mcp-name", name}], else: [])

    "POST"
    |> Ket.Egress.request(url, headers, body, egress())
    |> answer()
  end

  @doc false
  # `config :ket, Ket.Docs, allow_hosts: [...], remote_timeout_ms: n` (tests: loopback fakes, short timeouts)
  def egress do
    cfg = Application.get_env(:ket, Ket.Docs, [])

    [
      timeout: Keyword.get(cfg, :remote_timeout_ms, @timeout),
      max_body: @max_answer,
      overflow: :error,
      allow_private: true,
      allow_hosts: Keyword.get(cfg, :allow_hosts, [])
    ]
  end

  defp answer({:ok, %{status: 200, body: body}}) do
    case decode(body) do
      {:ok, %{"result" => result}} when is_map(result) ->
        {:ok, result}

      {:ok, %{"error" => %{"message" => m}}} when is_binary(m) ->
        {:error, upstream("the docs MCP refused: #{String.slice(m, 0, 200)}")}

      _ ->
        {:error, upstream("the docs MCP sent no JSON-RPC result")}
    end
  end

  defp answer({:ok, %{status: s}}), do: {:error, upstream("the docs MCP answered HTTP #{s}")}
  defp answer({:error, :too_large}), do: {:error, upstream("the docs MCP answer is over 256 KB")}
  defp answer({:error, :timeout}), do: {:error, upstream("the docs MCP did not answer in time")}

  defp answer({:error, {:blocked, why}}),
    do: {:error, upstream("the docs MCP address is blocked (#{why})")}

  defp answer({:error, :invalid_url}), do: {:error, upstream("the docs MCP URL is invalid")}
  defp answer({:error, _}), do: {:error, upstream("the docs MCP is unreachable")}

  # JSON, or an SSE stream whose last `data:` line is the answer
  defp decode(body) do
    case Jason.decode(body) do
      {:ok, _} = ok ->
        ok

      {:error, _} ->
        body
        |> String.split(~r/\r?\n/)
        |> Enum.filter(&String.starts_with?(&1, "data:"))
        |> List.last("")
        |> String.replace_prefix("data:", "")
        |> Jason.decode()
    end
  end

  defp upstream(message), do: Error.new(:upstream_error, message)

  # -- breaker and checks -------------------------------------------------------------------------------------------

  defp open?(url) do
    case lookup({:breaker, url}) do
      {n, at} when n >= @failures -> System.monotonic_time(:millisecond) - at < @open_ms
      _ -> false
    end
  end

  defp record(url, result, ms) do
    at = DateTime.utc_now()

    case result do
      {:error, e} ->
        {n, _} = lookup({:breaker, url}) || {0, 0}
        insert({{:breaker, url}, {n + 1, System.monotonic_time(:millisecond)}})
        insert({{:status, url}, %{at: at, latency_ms: ms, error: e.message, version: nil}})

      {:ok, _, version} ->
        insert({{:breaker, url}, {0, 0}})
        insert({{:status, url}, %{at: at, latency_ms: ms, error: nil, version: version}})

      {:tool_error, _} ->
        insert({{:breaker, url}, {0, 0}})
        insert({{:status, url}, %{at: at, latency_ms: ms, error: nil, version: nil}})
    end
  end

  defp table?, do: :ets.whereis(@table) != :undefined

  defp lookup(key) do
    if table?() do
      case :ets.lookup(@table, key) do
        [{_, v}] -> v
        [] -> nil
      end
    end
  end

  defp insert(row) do
    if table?(), do: :ets.insert(@table, row)
    :ok
  end
end
