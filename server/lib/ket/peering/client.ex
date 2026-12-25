defmodule Ket.Peering.Client do
  @moduledoc """
  HTTP to another Ket instance's `/api/v1` (21 §8.4), through `Ket.Egress` (private addresses allowed: peers may sit
  on one network; loopback and metadata addresses stay blocked). Every request names the protocol
  (`ket-peering-protocol`) and this instance (`ket-peer-instance`).

  A problem answer becomes a `Ket.Error`: the codes a caller acts on pass through (`@pass`), the rest is
  `upstream_error` with the remote's status, code, message and details, so a remote 401 never looks like ours.
  """
  alias Ket.{Egress, Error}
  alias Ket.Peering.Instance

  @pass %{
    "peer_upgrade_required" => :peer_upgrade_required,
    "peer_identity_changed" => :peer_identity_changed,
    "peer_schema_changed" => :peer_schema_changed,
    "invalid_input" => :invalid_input,
    "rate_limited" => :rate_limited
  }

  @doc """
  Checks and trims a peer's base URL: a host, no credentials, query or fragment, and https unless the host is on
  the private network (by its address or name) or `KET_PEERING_ALLOW_HTTP` is on: the share key is in every request.
  """
  @spec base_url(term()) :: {:ok, String.t()} | {:error, String.t()}
  def base_url(url) do
    case Egress.parse(url) do
      {:ok, %URI{userinfo: nil, query: nil, fragment: nil} = uri} ->
        if uri.scheme == "https" or private?(uri.host) or Instance.setting(:peering_allow_http),
          do: {:ok, uri |> URI.to_string() |> String.trim_trailing("/")},
          else:
            {:error,
             "uses http, so anybody on the way could read the share key: use https://, or set KET_PEERING_ALLOW_HTTP=true when the connection is private (a VPN)"}

      _ ->
        {:error, "must be the other instance's address, e.g. https://ket.example.com"}
    end
  end

  # RFC 1918 and the like, a name without a dot (a container), or a suffix that is never public (RFC 6762, RFC 8375)
  defp private?(host) do
    case :inet.parse_address(to_charlist(host)) do
      {:ok, ip} ->
        Egress.blocked(ip, false) in [:private, :loopback]

      _ ->
        not String.contains?(host, ".") or
          host =~ ~r/\.(localhost|local|internal|lan|home\.arpa)\.?\z/i
    end
  end

  @doc """
  One JSON request to `path` under `base`. Opts: `:key` (the share key), `:query`, `:body` (a map), `:headers`,
  `:op_schema` (the cached hash of the called Op), `:max` (`{bytes, setting}`: the largest answer and what raises
  it; default `max_answer/0`), `:timeout` (ms, default `KET_PEERING_TIMEOUT_MS`). `{:ok, map}` or an error.
  """
  @spec request(atom(), String.t(), String.t(), keyword()) :: {:ok, map()} | {:error, Error.t()}
  def request(method, base, path, opts \\ []) do
    with {:ok, json, _bytes} <- sized(method, base, path, opts), do: {:ok, json}
  end

  @doc "`KET_PEERING_MAX_ANSWER_MB` as a `:max` option."
  def max_answer,
    do: {Instance.setting(:peering_max_answer_mb) * 1_048_576, "KET_PEERING_MAX_ANSWER_MB"}

  @doc "`KET_PEERING_MAX_HELLO_KB` as a `:max` option."
  def max_hello, do: {Instance.setting(:peering_max_hello_kb) * 1024, "KET_PEERING_MAX_HELLO_KB"}

  @doc "`request/4` with the size of the answer: `{:ok, map, bytes}`."
  @spec sized(atom(), String.t(), String.t(), keyword()) ::
          {:ok, map(), non_neg_integer()} | {:error, Error.t()}
  def sized(method, base, path, opts) do
    {max, setting} = opts[:max] || max_answer()
    query = Map.reject(Map.new(opts[:query] || %{}), fn {_, v} -> v == nil end)
    url = base <> path <> if(query == %{}, do: "", else: "?" <> URI.encode_query(query))
    body = if opts[:body], do: Jason.encode!(opts[:body]), else: ""

    egress = [
      timeout: opts[:timeout] || Instance.setting(:peering_timeout_ms),
      max_body: max,
      overflow: :error,
      allow_private: true,
      allow_hosts: Keyword.get(Application.get_env(:ket, Ket.Peering, []), :allow_hosts, [])
    ]

    method = method |> Atom.to_string() |> String.upcase()

    case Egress.request(method, url, headers(opts), body, egress) do
      {:ok, res} ->
        with {:ok, json} <- answer(res.status, Jason.decode(res.body), res.headers),
             do: {:ok, json, byte_size(res.body)}

      {:error, :too_large} ->
        {:error,
         Error.new(
           :upstream_error,
           "the other Ket instance answered more than this one reads; if you trust it, raise #{setting}",
           %{reason: "too_large"}
         )}

      {:error, reason} ->
        {:error, unreachable(reason)}
    end
  end

  defp headers(opts) do
    {_, protocol} = Instance.protocols()

    [
      {"accept", "application/json"},
      {"ket-peering-protocol", to_string(protocol)},
      {"ket-peer-instance", Instance.id()}
    ] ++
      if(opts[:body], do: [{"content-type", "application/json"}], else: []) ++
      if(opts[:key], do: [{"authorization", "Bearer " <> opts[:key]}], else: []) ++
      if(opts[:op_schema], do: [{"ket-op-schema", opts[:op_schema]}], else: []) ++
      (opts[:headers] || [])
  end

  defp answer(status, {:ok, %{} = json}, _headers) when status in 200..299, do: {:ok, json}

  # `KetWeb.Problem`: the message in `title`, `retry_after` only as the header
  defp answer(status, {:ok, %{"code" => code} = problem}, headers) when is_binary(code) do
    message = text(problem["title"] || code)
    details = if is_map(problem["details"]), do: problem["details"], else: %{}

    {:error,
     case @pass[code] do
       nil ->
         Error.new(:upstream_error, "the other Ket instance answered #{code}: #{message}", %{
           remote_status: status,
           remote_code: code,
           remote_details: details
         })

       code ->
         details = Map.new(details, fn {k, v} -> {known(k), v} end)
         Error.new(code, message, Map.merge(details, retry_after(headers)))
     end}
  end

  defp answer(status, _body, _headers) do
    {:error,
     Error.new(
       :upstream_error,
       "the address did not answer like a Ket instance (HTTP #{status}); check the URL",
       %{remote_status: status}
     )}
  end

  defp text(v) when is_binary(v), do: String.slice(v, 0, 500)
  defp text(v), do: inspect(v)

  defp retry_after(headers) do
    with {_, v} <- List.keyfind(headers, "retry-after", 0), {secs, ""} <- Integer.parse(v) do
      %{retry_after: secs}
    else
      _ -> %{}
    end
  end

  # the detail keys our own callers read; the remote's other keys stay strings
  defp known("reason"), do: :reason
  defp known("errors"), do: :errors
  defp known(k), do: k

  defp unreachable({:blocked, _}),
    do:
      Error.new(:upstream_error, "the peer's address is a blocked one (loopback or metadata)", %{
        reason: "blocked"
      })

  defp unreachable(reason) do
    code = if is_atom(reason), do: to_string(reason), else: "connection_failed"

    Error.new(
      :upstream_error,
      "the other Ket instance could not be reached (#{code}); check its URL and that this server can connect to it",
      %{reason: code}
    )
  end
end
