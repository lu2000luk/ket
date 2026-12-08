defmodule Ket.Messaging.Email.ApiClient do
  @moduledoc """
  The `Swoosh.ApiClient` of every HTTP email adapter (`config :swoosh, api_client: …`): one POST through
  `Ket.Egress` (SSRF guard, bounded time) with `Ket.Messaging.egress_opts/0`. Header names go out lowercase, so a
  `Host` an adapter signs (SES) is the one sent.
  """
  @behaviour Swoosh.ApiClient

  @impl true
  def post(url, headers, body, _email) do
    headers = for {k, v} <- headers, do: {String.downcase(to_string(k)), to_string(v)}

    case Ket.Egress.request(
           "POST",
           IO.iodata_to_binary(url),
           headers,
           IO.iodata_to_binary(body),
           Ket.Messaging.egress_opts()
         ) do
      {:ok, %{status: status, headers: hs, body: b}} -> {:ok, status, hs, b}
      {:error, reason} -> {:error, reason}
    end
  end
end
