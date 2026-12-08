defmodule Ket.Messaging.Sync.HTTP do
  @moduledoc """
  The adapters' HTTP client: JSON requests through `Ket.Egress` (SSRF guard; `config :ket, Ket.Messaging.Sync,
  allow_private:, allow_hosts:` for admin-configured private targets), paced to the destination's `rate_per_s`
  (05 §14.3 step 3) and retrying a 429 or 503 up to 3 times after its `Retry-After` (at most `max_retry_after_s`,
  default 30 s). Errors are short texts without headers, credentials or request bodies.
  """

  @retries 3

  @doc """
  Sends `method url` with a JSON `body` (nil: none) and `headers` (`ctx.headers` first). `{:ok, status, decoded}`
  for any HTTP answer (the body decoded as JSON when it is, else the raw text) or `{:error, message}`.
  """
  @spec request(map(), String.t(), String.t(), term(), [{String.t(), String.t()}]) ::
          {:ok, pos_integer(), term()} | {:error, String.t()}
  def request(ctx, method, url, body \\ nil, headers \\ []) do
    {payload, type} = encode(body)
    headers = ctx.headers ++ type ++ [{"accept", "application/json"} | headers]
    attempt(ctx, method, url, headers, payload, @retries)
  end

  defp encode(nil), do: {"", []}

  defp encode({:form, fields}),
    do: {URI.encode_query(fields), [{"content-type", "application/x-www-form-urlencoded"}]}

  defp encode({:raw, bin}), do: {bin, [{"content-type", "application/json"}]}
  defp encode(body), do: {Jason.encode!(body), [{"content-type", "application/json"}]}

  defp attempt(ctx, method, url, headers, payload, left) do
    pace(ctx)

    case Ket.Egress.request(method, url, headers, payload, egress_opts()) do
      {:ok, %{status: status} = r} when status in [429, 503] and left > 0 ->
        Process.sleep(retry_after(r.headers) * 1000)
        attempt(ctx, method, url, headers, payload, left - 1)

      {:ok, %{status: status, body: b}} ->
        {:ok, status, decode(b)}

      {:error, {:blocked, reason}} ->
        {:error, "egress blocked: #{reason} address"}

      {:error, reason} when is_atom(reason) ->
        {:error, Atom.to_string(reason)}

      {:error, reason} ->
        {:error, inspect(reason, limit: 5, printable_limit: 100)}
    end
  end

  defp decode(""), do: nil

  defp decode(b) do
    case Jason.decode(b) do
      {:ok, v} -> v
      _ -> b
    end
  end

  defp retry_after(headers) do
    cap = Keyword.get(cfg(), :max_retry_after_s, 30)

    case List.keyfind(headers, "retry-after", 0) do
      {_, v} ->
        case Integer.parse(String.trim(v)) do
          {n, _} when n >= 0 -> min(n, cap)
          _ -> min(1, cap)
        end

      nil ->
        min(1, cap)
    end
  end

  # one process runs one sync: the last request time per destination lives in its dictionary
  defp pace(%{id: id, rate: rate}) when is_number(rate) and rate > 0 do
    gap = round(1000 / rate)
    now = System.monotonic_time(:millisecond)
    last = Process.get({__MODULE__, id}, now - gap)
    wait = last + gap - now
    if wait > 0, do: Process.sleep(wait)
    Process.put({__MODULE__, id}, max(now, last + gap))
  end

  defp pace(_ctx), do: :ok

  defp egress_opts do
    c = cfg()

    [
      timeout: Keyword.get(c, :timeout, 30_000),
      max_body: 4_000_000,
      allow_private: Keyword.get(c, :allow_private, true),
      allow_hosts: Keyword.get(c, :allow_hosts, [])
    ]
  end

  defp cfg, do: Application.get_env(:ket, Ket.Messaging.Sync, [])

  @doc "A short error text of a non-2xx answer: the status and the provider's message when it has one."
  @spec status_error(pos_integer(), term()) :: String.t()
  def status_error(status, body) do
    msg =
      case body do
        %{"message" => m} when is_binary(m) -> m
        %{"error" => m} when is_binary(m) -> m
        %{"errors" => [%{"message" => m} | _]} when is_binary(m) -> m
        [%{"message" => m} | _] when is_binary(m) -> m
        _ -> nil
      end

    if msg, do: "http #{status}: #{String.slice(msg, 0, 200)}", else: "http #{status}"
  end
end
