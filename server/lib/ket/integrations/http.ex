defmodule Ket.Integrations.Http do
  @moduledoc false
  # A bounded JSON call to a customer's own server (Cap, Uptime Kuma): private addresses are allowed, errors never
  # carry the URL, which may hold a token. `config :ket, Ket.Integrations.Http, allow_hosts: [...]` lets tests reach
  # a loopback fake.

  @max_body 2_097_152

  @doc "`{:ok, status, decoded JSON or text}` for any HTTP answer, `{:error, message}` for a transport failure."
  @spec json(String.t(), String.t(), [{String.t(), String.t()}], iodata(), pos_integer()) ::
          {:ok, pos_integer(), term()} | {:error, String.t()}
  def json(method, url, headers, body, timeout) do
    opts = [
      timeout: timeout,
      max_body: @max_body,
      overflow: :error,
      allow_private: true,
      allow_hosts: Keyword.get(Application.get_env(:ket, __MODULE__, []), :allow_hosts, [])
    ]

    case Ket.Egress.request(method, url, [{"accept", "application/json"} | headers], body, opts) do
      {:ok, %{status: s, body: b}} -> {:ok, s, decode(b)}
      {:error, {:blocked, r}} -> {:error, "blocked target (#{r})"}
      {:error, :too_large} -> {:error, "the reply is over 2 MiB"}
      {:error, r} when is_atom(r) -> {:error, "no answer (#{r})"}
      {:error, _} -> {:error, "no answer (request failed)"}
    end
  end

  defp decode(b) do
    case Jason.decode(b) do
      {:ok, v} -> v
      _ -> b
    end
  end
end
