defmodule Ket.Integrations.ScriptSource do
  @moduledoc """
  The `script_source` side of the kinds that run hooks outside Ket (12 §5.4, roadmap #233): `n8n`, `node_red`,
  `activepieces`, `windmill` and `workflow` (any HTTPS endpoint). A version of a script with runtime `external` names
  an install and where to call it (`route`: `path` or `url`, for Windmill also `target`); `endpoint/3` turns both into
  the request's URL and auth headers, `signature/4` signs it (Standard Webhooks). `Ket.Scripts.External` builds the
  payload, sends it and reads the answer.

  | kind | URL | auth |
  |---|---|---|
  | `n8n` | `<base_url>/webhook/<path>` (`/webhook-test/<path>` with `test_url`) | header or Basic, optional |
  | `node_red` | `<base_url><http_node_root>/<path>` | Basic, optional |
  | `activepieces` | the Catch Webhook URL (`url`), `/sync` appended in reply mode | header, optional |
  | `windmill` | `<base_url>/api/w/<workspace>/jobs/run[_wait_result]/<p\\|f>/<path>` or `<base_url>/api/r/<path>` | Bearer |
  | `workflow` | `url` (default: the install's own `url`) | header or Basic, optional |

  A `url` must be on the install's own origin: a version cannot send the install's credentials to another host.
  """

  alias Ket.Alerts.Channels

  @kinds ~w(n8n node_red activepieces windmill workflow)
  @targets ~w(script flow route)
  # what a path segment may hold (RFC 3986 pchar, no query or fragment)
  @path ~r/\A[A-Za-z0-9\-._~%!$&'()*+,;=:@\/]{1,512}\z/

  @doc "The kinds a script can name."
  @spec kinds() :: [String.t()]
  def kinds, do: @kinds

  @doc "The Windmill targets."
  def targets, do: @targets

  @doc """
  `{:ok, %{url, headers}}` for one call of `install` at `route` (`%{"path" | "url", "target"}`). Opts: `mode:`
  (`"async"` | `"reply"`), `test_url: true` (n8n's test webhook). `{:error, message}` says what to fix.
  """
  @spec endpoint(map(), map(), keyword()) ::
          {:ok, %{url: String.t(), headers: [{String.t(), String.t()}]}} | {:error, String.t()}
  def endpoint(install, route, opts \\ []) do
    with {:ok, url} <- url(install.kind, install.config, route, opts),
         :ok <- reachable(url) do
      {:ok, %{url: url, headers: auth(install)}}
    end
  end

  defp url("n8n", c, route, opts) do
    with {:ok, p} <- path(route),
         do: {:ok, base(c) <> if(opts[:test_url], do: "/webhook-test/", else: "/webhook/") <> p}
  end

  defp url("node_red", c, route, _opts) do
    with {:ok, p} <- path(route),
         do: {:ok, base(c) <> String.trim_trailing(slash(c["http_node_root"]), "/") <> "/" <> p}
  end

  defp url("activepieces", c, route, opts) do
    with {:ok, url} <- own_url(route["url"], base(c), "the Catch Webhook URL"),
         do: {:ok, if(opts[:mode] == "reply", do: sync(url), else: url)}
  end

  defp url("windmill", c, route, opts) do
    with {:ok, p} <- path(route), do: {:ok, base(c) <> windmill(c, route["target"], p, opts)}
  end

  defp url("workflow", c, route, _opts),
    do: own_url(route["url"] || c["url"], base(c), "the workflow URL")

  defp url(kind, _c, _route, _opts), do: {:error, "a #{kind} integration cannot run scripts"}

  # `raw=true` gives the script the exact signed text, `include_header` the three signature headers
  @windmill_query "?raw=true&include_header=webhook-id,webhook-timestamp,webhook-signature"
  defp windmill(_c, "route", p, _opts), do: "/api/r/" <> p

  defp windmill(c, target, p, opts) do
    run = if opts[:mode] == "reply", do: "run_wait_result", else: "run"
    type = if target == "flow", do: "f", else: "p"

    "/api/w/#{URI.encode(c["workspace"] || "", &URI.char_unreserved?/1)}/jobs/#{run}/#{type}/#{p}" <>
      @windmill_query
  end

  # on the path: the URL may have a query
  defp sync(url) do
    [path | query] = String.split(url, "?", parts: 2)
    path = if String.ends_with?(path, "/sync"), do: path, else: path <> "/sync"
    Enum.join([path | query], "?")
  end

  defp base(c), do: String.trim_trailing(c["base_url"] || c["url"] || "", "/")

  defp slash(root) when root in [nil, "", "/"], do: ""
  defp slash("/" <> _ = root), do: root
  defp slash(root), do: "/" <> root

  defp path(%{"path" => p}) when is_binary(p) do
    p = String.trim_leading(p, "/")

    if Regex.match?(@path, p) and ".." not in String.split(p, "/"),
      do: {:ok, p},
      else: {:error, "external.path must be a URL path without .., query or fragment"}
  end

  defp path(_route), do: {:error, "external.path is required for this integration"}

  defp own_url(url, base, what) when is_binary(url) do
    with {:ok, u} <- Ket.Egress.parse(url), {:ok, b} <- Ket.Egress.parse(base) do
      cond do
        {u.scheme, String.downcase(u.host), u.port} != {b.scheme, String.downcase(b.host), b.port} ->
          {:error,
           "external.url must be on #{b.scheme}://#{b.host}, the integration's own origin"}

        u.userinfo || u.fragment ->
          {:error, "external.url must have no user info and no fragment"}

        true ->
          {:ok, url}
      end
    else
      _ -> {:error, "external.url must be #{what}, an http(s) URL"}
    end
  end

  defp own_url(_url, _base, what), do: {:error, "external.url is required: #{what}"}

  defp reachable(url) do
    case Ket.Egress.parse(url) do
      {:ok, _} -> :ok
      _ -> {:error, "the integration's base URL is not a valid http(s) URL"}
    end
  end

  defp auth(%{kind: "windmill", credentials: c}), do: [{"authorization", "Bearer #{c["token"]}"}]

  defp auth(%{config: c, credentials: s}) do
    header =
      if filled?(c["header_name"]) and filled?(s["header_value"]),
        do: [{String.downcase(c["header_name"]), s["header_value"]}],
        else: []

    basic =
      if filled?(c["username"]),
        do: [{"authorization", "Basic " <> Base.encode64("#{c["username"]}:#{s["password"]}")}],
        else: []

    header ++ basic
  end

  defp filled?(v), do: is_binary(v) and v != ""

  @doc """
  The `webhook-signature` value of `body`: one `v1,<base64>` per secret of the install, the previous one too while
  it is set, so a receiver can change secrets without a gap.
  """
  @spec signature(map(), String.t(), String.t(), iodata()) :: String.t()
  def signature(credentials, id, ts, body) do
    [credentials["signing_secret"], credentials["previous_signing_secret"]]
    |> Enum.filter(&filled?/1)
    |> Enum.map_join(" ", &Channels.sign(&1, id, ts, body))
  end

  @doc """
  A signed JSON POST to `url`, bounded by `timeout:` (DNS included). Private addresses are allowed (the admin named
  the host); loopback, link-local and metadata ones are not.
  """
  @spec post(String.t(), [{String.t(), String.t()}], binary(), keyword()) ::
          {:ok, map()} | {:error, term()}
  def post(url, headers, body, opts) do
    timeout = Keyword.fetch!(opts, :timeout)

    egress = [
      timeout: timeout,
      max_body: Keyword.get(opts, :max_body, 65_536),
      allow_private: true,
      allow_hosts: Keyword.get(Application.get_env(:ket, __MODULE__, []), :allow_hosts, [])
    ]

    task =
      Task.async(fn ->
        try do
          Ket.Egress.request("POST", url, headers, body, egress)
        rescue
          e -> {:error, Exception.message(e)}
        end
      end)

    case Task.yield(task, timeout + 250) || Task.shutdown(task, :brutal_kill) do
      {:ok, result} -> result
      _ -> {:error, :timeout}
    end
  end
end
