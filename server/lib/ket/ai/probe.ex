defmodule Ket.AI.Probe do
  @moduledoc """
  The provider test call (04 §4.2 `health_probe/1`, §11 `ai_providers.test`): one GET of
  `base_url <> Ket.AI.Provider.probe_path/1` with the provider's auth headers, through `Ket.Egress`. Private-network
  hosts are allowed (providers are created by trusted admins, OD-29); loopback, link-local and metadata addresses
  stay blocked unless listed in `config :ket, Ket.AI, allow_hosts: [...]`. Only the status and latency come back.
  """
  alias Ket.AI.Provider

  @doc "Runs the probe: `%{ok, status, latency_ms, error}` (`error` a short code or nil)."
  @spec run(Provider.t(), pos_integer()) :: map()
  def run(%Provider{} = p, timeout_ms) do
    t0 = System.monotonic_time(:millisecond)

    result =
      Ket.Egress.request(
        "GET",
        p.base_url <> Provider.probe_path(p),
        [{"accept", "application/json"} | Provider.headers(p)],
        "",
        timeout: timeout_ms,
        max_body: 4096,
        allow_private: true,
        allow_hosts: Keyword.get(Application.get_env(:ket, Ket.AI, []), :allow_hosts, [])
      )

    ms = System.monotonic_time(:millisecond) - t0

    case result do
      {:ok, %{status: s}} when s in 200..299 -> %{ok: true, status: s, latency_ms: ms, error: nil}
      {:ok, %{status: s}} -> fail(s, ms, status_code(s))
      {:error, e} -> fail(nil, ms, error_code(e))
    end
  end

  defp status_code(s) when s in [401, 403], do: "provider_auth_failed"
  defp status_code(_s), do: "upstream_status"

  defp error_code(:timeout), do: "upstream_timeout"
  defp error_code({:blocked, reason}), do: "blocked:#{reason}"
  defp error_code(:nxdomain), do: "nxdomain"
  defp error_code(:invalid_url), do: "invalid_url"
  defp error_code({:invalid_header_value, _}), do: "invalid_header"
  defp error_code(_), do: "unreachable"

  defp fail(status, ms, code), do: %{ok: false, status: status, latency_ms: ms, error: code}
end
