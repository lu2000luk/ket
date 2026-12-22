defmodule Ket.Integrations.Imports.Client do
  @moduledoc """
  The HTTP requests of the polling imports (12 §9.6): JSON through `Ket.Egress`, one at a time per run with the
  install's pause between them (`request_interval_ms`), a gateway error or a short `429` waited out once. A vendor's
  answer is untrusted: errors carry its status and at most 200 characters of its message, never the request.
  """

  @max_body 128 * 1_048_576
  @max_wait_s 60

  @type req :: %{
          required(:name) => String.t(),
          required(:mod) => module(),
          required(:config) => map(),
          required(:pause_ms) => non_neg_integer(),
          required(:method) => String.t(),
          required(:url) => String.t(),
          optional(:headers) => [{String.t(), String.t()}],
          optional(:body) => iodata()
        }

  @doc """
  `{:ok, json}`, `{:rate_limited, seconds}` (a 429 that asks for more than a minute, or a second one),
  `{:status, code, message}` or `{:error, message}` (transport, or a body that is not JSON).
  """
  @spec request(req()) ::
          {:ok, term()}
          | {:rate_limited, non_neg_integer()}
          | {:status, pos_integer(), String.t()}
          | {:error, String.t()}
  def request(req), do: request(req, false)

  defp request(req, retried) do
    pause(req)

    headers = [{"accept", "application/json"} | req[:headers] || []]

    opts = [
      timeout: (req.config["timeout_s"] || 60) * 1000,
      max_body: @max_body,
      overflow: :error,
      # trusted admins point imports at their own hosts, private ones included
      allow_private: true,
      allow_hosts: Application.get_env(:ket, req.mod, [])[:allow_hosts] || []
    ]

    req.method
    |> Ket.Egress.request(req.url, headers, req[:body] || "", opts)
    |> answer(req, retried)
  end

  # `request_interval_ms` between two requests of this process (a run is one process)
  defp pause(req) do
    every = req.config["request_interval_ms"] || req.pause_ms
    now = System.monotonic_time(:millisecond)
    wait = Process.get(__MODULE__, now - every) + every - now
    if wait > 0, do: Process.sleep(wait)
    Process.put(__MODULE__, System.monotonic_time(:millisecond))
  end

  defp answer({:ok, %{status: s, body: body}}, req, _retried) when s in 200..299 do
    case Jason.decode(body) do
      {:ok, json} -> {:ok, json}
      _ -> {:error, "#{req.name} answered with a body that is not JSON; check the URL"}
    end
  end

  defp answer({:ok, %{status: 429, headers: headers}}, req, retried) do
    wait = retry_after(headers)

    if retried or wait > @max_wait_s do
      {:rate_limited, wait}
    else
      Process.sleep(wait * 1000)
      request(req, true)
    end
  end

  defp answer({:ok, %{status: s}}, req, false) when s in [502, 503, 504] do
    Process.sleep(1000)
    request(req, true)
  end

  defp answer({:ok, %{status: s, body: body}}, _req, _retried), do: {:status, s, detail(body)}

  defp answer({:error, reason}, req, _retried),
    do: {:error, "#{req.name} is unreachable: #{inspect(reason)}"}

  defp retry_after(headers) do
    with {_, v} <- List.keyfind(headers, "retry-after", 0),
         {n, _} <- Integer.parse(v) do
      n |> max(0) |> min(3600)
    else
      _ -> 15
    end
  end

  defp detail(body) do
    text =
      case Jason.decode(body) do
        {:ok, %{"error" => e}} when is_binary(e) -> e
        {:ok, %{"error" => %{"message" => m}}} when is_binary(m) -> m
        {:ok, %{"message" => m}} when is_binary(m) -> m
        _ -> ""
      end

    String.slice(text, 0, 200)
  end

  @doc "The run error of a failed `request/1` to `name`; 401 and 403 name the credential (`what`)."
  @spec error(tuple(), String.t(), String.t()) :: {:error, String.t()}
  def error({:status, s, _}, name, what) when s in [401, 403],
    do: {:error, "#{name} refused the #{what} (#{s}); check it and what it may read"}

  def error({:status, 404, m}, name, _what),
    do: {:error, "#{name} answered 404#{colon(m)}; check the URL and the site id"}

  def error({:status, s, m}, name, _what), do: {:error, "#{name} answered #{s}#{colon(m)}"}

  def error({:rate_limited, s}, name, _what),
    do: {:error, "#{name} is rate limiting requests; try again in #{s} s"}

  def error({:error, _} = e, _name, _what), do: e

  defp colon(""), do: ""
  defp colon(m), do: ": " <> m
end
