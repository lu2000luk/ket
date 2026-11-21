defmodule Ket.Scripts.Bridge.NetFetch do
  @moduledoc """
  The `net.fetch` bridge op (03 §5.5): every outbound request of a script, from `utils.fetch` and the webhook
  helpers (`{url_ref, method, headers, body_b64, timeout_ms?}` -> `{status, headers, body_b64}`) and from a plain
  `fetch()` that the host `Egress` entrypoint forwards raw (`Ket.Scripts.Bridge.Router` turns it into the same args).

  In the 03 §5.5 order:
    1. Secret refs (`https://ket-secret.invalid/<name>`) in the URL or a header, and `sign` (Standard Webhooks
       headers from a named secret), need the secrets vault (#53): `unavailable` until it exists.
    2. `https` only; `http` when `config :ket, :boot, scripts_allow_http: true` (`KET_SCRIPTS_ALLOW_HTTP`).
    3. `Ket.Egress` resolves the host and pins the address: loopback, link-local and metadata addresses are always
       refused (`forbidden_capability`, reason `egress_blocked`); private ranges are allowed unless the boot option
       `scripts_block_private_network` is set; `config :ket, #{inspect(__MODULE__)}, allow_hosts: [...]` exempts
       exact hosts (tests).
    4. Timeout `min(timeout_ms, remaining deadline, 10 s)`; at most 8 MiB of response body is read.
    5. Durable invocations add `Idempotency-Key: <idempotency key>:<n>` to non-GET requests unless the script set
       one (`n` counts this invocation's fetches).
    6. Telemetry `[:ket, :scripts, :net_fetch]` (`duration_us`, `bytes`; meta `env_id`, `host`, `method`, `status`).
       URLs, headers and bodies are never logged.

  Methods: GET, HEAD, POST, PUT, PATCH, DELETE, OPTIONS. Request body at most 1 MiB (the bridge body cap).
  """
  alias Ket.Error

  @methods ~w(GET HEAD POST PUT PATCH DELETE OPTIONS)
  @secret_ref "https://ket-secret.invalid/"
  @max_timeout 10_000
  @max_response 8 * 1024 * 1024
  @drop_headers ~w(host content-length connection transfer-encoding)

  def run(call, %{"url_ref" => url} = args) when is_binary(url) do
    method = args |> Map.get("method", "GET") |> to_string() |> String.upcase()
    headers = args["headers"] || %{}

    with :ok <- no_secrets(url, headers, args["sign"]),
         true <-
           method in @methods or invalid("method must be one of #{Enum.join(@methods, ", ")}"),
         {:ok, headers} <- headers(headers),
         {:ok, body} <- body(args["body_b64"]),
         {:ok, uri} <- parse(url) do
      request(
        call,
        method,
        uri,
        url,
        idempotency(call, method, headers),
        body,
        args["timeout_ms"]
      )
    end
  end

  def run(_call, _args), do: invalid("net.fetch needs url_ref")

  defp no_secrets(url, headers, sign) do
    refs? =
      String.contains?(url, @secret_ref) or
        (is_map(headers) and
           Enum.any?(headers, fn {_, v} -> is_binary(v) and String.contains?(v, @secret_ref) end))

    cond do
      refs? ->
        {:error, Error.new(:unavailable, "not available yet: secret refs need secrets (#53)")}

      sign != nil ->
        {:error, Error.new(:unavailable, "not available yet: sign needs secrets (#53)")}

      true ->
        :ok
    end
  end

  defp headers(h) when is_map(h) do
    if map_size(h) <= 100 and Enum.all?(h, fn {k, v} -> is_binary(k) and is_binary(v) end),
      do:
        {:ok,
         for(
           {k, v} <- h,
           k <- [String.downcase(k)],
           k not in @drop_headers,
           not String.contains?(k <> v, ["\r", "\n", <<0>>]),
           do: {k, v}
         )},
      else: invalid("headers must be at most 100 string pairs")
  end

  defp headers(_), do: invalid("headers must be an object")

  defp body(nil), do: {:ok, ""}

  defp body(b64) when is_binary(b64) do
    case Base.decode64(b64) do
      {:ok, bin} -> {:ok, bin}
      :error -> invalid("body_b64 must be base64")
    end
  end

  defp body(_), do: invalid("body_b64 must be base64")

  defp parse(url) do
    http? = Keyword.get(Application.get_env(:ket, :boot, []), :scripts_allow_http, false)

    case Ket.Egress.parse(url) do
      {:ok, %URI{scheme: "https"} = uri} -> {:ok, uri}
      {:ok, %URI{scheme: "http"} = uri} when http? -> {:ok, uri}
      {:ok, _} -> invalid("only https URLs (http needs KET_SCRIPTS_ALLOW_HTTP=true)")
      {:error, _} -> invalid("url_ref must be an http(s) URL")
    end
  end

  # 03 §5.5 step 5: the same key on every retry of a durable invocation, so the receiver can dedupe
  defp idempotency(call, method, headers) do
    key = call[:idempotency_key]

    if ((call.variant == :durable and key) && method != "GET") and
         not List.keymember?(headers, "idempotency-key", 0) do
      n = Ket.Scripts.Bridge.Registry.count(call.inv, :net_fetch, 0)
      [{"idempotency-key", "#{key}:#{n}"} | headers]
    else
      headers
    end
  end

  defp request(call, method, uri, url, headers, body, timeout_ms) do
    remaining = call.deadline_mono_ms - System.monotonic_time(:millisecond)
    timeout = Enum.min([remaining, @max_timeout | List.wrap(int(timeout_ms))])
    boot = Application.get_env(:ket, :boot, [])
    t0 = System.monotonic_time(:microsecond)

    result =
      if timeout <= 0,
        do: {:error, :timeout},
        else:
          Ket.Egress.request(method, url, headers, body,
            timeout: timeout,
            max_body: @max_response,
            allow_private: not Keyword.get(boot, :scripts_block_private_network, false),
            allow_hosts: Keyword.get(Application.get_env(:ket, __MODULE__, []), :allow_hosts, [])
          )

    :telemetry.execute(
      [:ket, :scripts, :net_fetch],
      %{duration_us: System.monotonic_time(:microsecond) - t0, bytes: bytes(result)},
      %{env_id: call.env_id, host: uri.host, method: method, status: status(result)}
    )

    case result do
      {:ok, %{status: status, body: resp} = r} ->
        {:ok,
         %{
           status: status,
           headers: response_headers(Map.get(r, :headers, [])),
           body_b64: Base.encode64(resp)
         }}

      {:error, {:blocked, reason}} ->
        {:error,
         Error.new(:forbidden, "egress blocked: #{reason} address", %{reason: "egress_blocked"})}

      {:error, :timeout} ->
        {:error, Error.new(:deadline_exceeded, "the request timed out")}

      {:error, :nxdomain} ->
        {:error, Error.new(:upstream_unreachable, "the host does not resolve")}

      {:error, _} ->
        {:error, Error.new(:upstream_unreachable, "the request failed")}
    end
  end

  # the body is already de-chunked (and maybe truncated), so the upstream's framing and hop-by-hop headers would lie
  @hop_by_hop ~w(transfer-encoding content-length connection keep-alive te trailer upgrade proxy-connection)

  defp response_headers(hs) do
    for {k, v} <- hs, k = String.downcase(k), k not in @hop_by_hop, reduce: %{} do
      acc -> Map.update(acc, k, v, &(&1 <> ", " <> v))
    end
  end

  defp int(n) when is_integer(n) and n > 0, do: n
  defp int(_), do: nil

  defp bytes({:ok, %{body: b}}), do: byte_size(b)
  defp bytes(_), do: 0

  defp status({:ok, %{status: s}}), do: s
  defp status({:error, {:blocked, _}}), do: :blocked
  defp status({:error, reason}) when is_atom(reason), do: reason
  defp status(_), do: :error

  defp invalid(msg), do: {:error, Error.new(:invalid_input, msg)}
end
